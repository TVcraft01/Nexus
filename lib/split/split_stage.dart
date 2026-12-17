// The PC-side stage state machine for the Model split lab.
//
// It owns the remaining layers, the output projection and sampling. It accepts
// one session at a time, checks permission before split.prepare and again
// before every prefill/step (a revoked permission stops the session), and
// refuses duplicate, late, reordered or oversized requests. It returns one
// sampled token per request — logits never leave the stage.
library;

import 'dart:async';
import 'dart:typed_data';

import 'reference_model.dart';
import 'split_messenger.dart';
import 'split_metrics.dart';
import 'split_protocol.dart';

class SplitStage {
  SplitStage({
    required this.messenger,
    required this.suffix,
    required this.modelHash,
    required this.tokenizerHash,
    required this.layerCut,
    required this.totalLayers,
    required this.canServe,
    this.deadlines = const SplitDeadlines(),
    this.hiddenDim = kRefDim,
    this.vocabSize = kRefVocabSize,
    this.onRejected,
  }) {
    _sub = messenger.incoming.listen(
      _onMessage,
      onError: (Object _) => _onDisconnected(),
      onDone: _onDisconnected,
      cancelOnError: false,
    );
  }

  final SplitMessenger messenger;
  final ReferenceSuffix suffix;
  final String modelHash;
  final String tokenizerHash;
  final int layerCut;
  final int totalLayers;

  /// Serving-side guard: true only when the lab is on and the paired peer
  /// holds "Help run split AI models". Checked before prepare and on every
  /// prefill/step, so a revoke stops a running session.
  final bool Function() canServe;
  final SplitDeadlines deadlines;
  final int hiddenDim;
  final int vocabSize;
  final void Function(String code)? onRejected;

  StreamSubscription<SplitMessage>? _sub;
  String? _sessionId;
  int _lastCoordSeq = -1;
  int _stageSeq = 0;
  int _expectedNextPos = 0;
  int _maxTokens = 0;
  bool _gotPrefill = false;
  bool _done = false;
  Timer? _idleTimer;
  bool _closed = false;

  bool get hasActiveSession => _sessionId != null;

  String? get sessionId => _sessionId;

  void _onDisconnected() {
    _resetSession();
    _closed = true;
  }

  void _onMessage(SplitMessage msg) {
    if (_closed) return;
    if (msg.type == SplitMessageType.health) {
      // Liveness only: no permission, no session state, no payload echo.
      unawaited(
        messenger
            .send(
              SplitMessage.health(
                sessionId: msg.sessionId,
                seq: 0,
                nonce: msg.nonce ?? '',
                reply: true,
              ),
            )
            .catchError((Object _) {}),
      );
      return;
    }
    if (msg.type == SplitMessageType.prepare) {
      _handlePrepare(msg);
      return;
    }
    final String? session = _sessionId;
    if (session == null) {
      _reject(msg.sessionId, SplitErrorCode.unknownSession, seq: 0);
      return;
    }
    if (msg.sessionId != session) {
      _reject(msg.sessionId, SplitErrorCode.unknownSession, seq: 0);
      return;
    }
    if (msg.type == SplitMessageType.abort) {
      _resetSession();
      return;
    }
    if (msg.type == SplitMessageType.error) {
      _resetSession();
      return;
    }
    // Strict coordinator sequence and phase order.
    if (msg.seq != _lastCoordSeq + 1) {
      _rejectActive(
        msg.seq <= _lastCoordSeq
            ? SplitErrorCode.duplicateFrame
            : SplitErrorCode.reorderedFrame,
      );
      return;
    }
    if (!canServe()) {
      _rejectActive(SplitErrorCode.permissionRevoked);
      return;
    }
    switch (msg.type) {
      case SplitMessageType.prefill:
        if (_gotPrefill) {
          _rejectActive(SplitErrorCode.duplicateFrame);
          return;
        }
        final SplitTensor? tensor = msg.tensor;
        if (tensor == null ||
            tensor.shape.length != 2 ||
            tensor.shape[1] != hiddenDim ||
            tensor.shape[0] < 1 ||
            tensor.shape[0] > kSplitMaxPromptTokens) {
          _rejectActive(SplitErrorCode.tensorMismatch);
          return;
        }
        final List<Float32List> rows = <Float32List>[];
        final Float32List values = tensor.values;
        for (int r = 0; r < tensor.shape[0]; r++) {
          rows.add(
            Float32List.fromList(
              values.sublist(r * hiddenDim, (r + 1) * hiddenDim),
            ),
          );
        }
        final int token = suffix.samplePrefill(rows);
        final bool done = token == kRefEosToken || 1 >= _maxTokens;
        _gotPrefill = true;
        _lastCoordSeq = msg.seq;
        _expectedNextPos = 1;
        _done = done;
        _sendToken(token, 0, done);
        _resetIdleTimer();
        return;
      case SplitMessageType.step:
        if (!_gotPrefill || _done) {
          _rejectActive(SplitErrorCode.reorderedFrame);
          return;
        }
        final int? pos = msg.pos;
        final SplitTensor? tensor = msg.tensor;
        if (pos == null || tensor == null) {
          _rejectActive(SplitErrorCode.badMessage);
          return;
        }
        if (pos < _expectedNextPos) {
          _rejectActive(SplitErrorCode.duplicateFrame);
          return;
        }
        if (pos > _expectedNextPos) {
          _rejectActive(SplitErrorCode.reorderedFrame);
          return;
        }
        if (tensor.shape.length != 1 || tensor.shape[0] != hiddenDim) {
          _rejectActive(SplitErrorCode.tensorMismatch);
          return;
        }
        final int token = suffix.sample(
          Float32List.fromList(tensor.values),
        );
        final bool done = token == kRefEosToken || pos + 1 >= _maxTokens;
        _lastCoordSeq = msg.seq;
        _expectedNextPos = pos + 1;
        _done = done;
        _sendToken(token, pos, done);
        _resetIdleTimer();
        return;
      default:
        _rejectActive(SplitErrorCode.badMessage);
        return;
    }
  }

  void _handlePrepare(SplitMessage msg) {
    final String? active = _sessionId;
    if (active != null) {
      _reject(
        msg.sessionId,
        msg.sessionId == active
            ? SplitErrorCode.duplicateFrame
            : SplitErrorCode.sessionBusy,
        seq: _nextSeq(),
        reset: true,
      );
      return;
    }
    // The serving device checks the permission before split.prepare.
    if (!canServe()) {
      _reject(msg.sessionId, SplitErrorCode.permissionRequired, seq: 0);
      return;
    }
    if (msg.seq != 0) {
      _reject(msg.sessionId, SplitErrorCode.reorderedFrame, seq: 0);
      return;
    }
    if (msg.modelHash != modelHash) {
      _reject(msg.sessionId, SplitErrorCode.modelMismatch, seq: 0);
      return;
    }
    if (msg.tokenizerHash != tokenizerHash) {
      _reject(msg.sessionId, SplitErrorCode.tokenizerMismatch, seq: 0);
      return;
    }
    if (msg.layerCut != layerCut) {
      _reject(msg.sessionId, SplitErrorCode.layerCutMismatch, seq: 0);
      return;
    }
    final SplitTensor? spec = msg.tensor;
    if (spec == null || spec.shape.length != 1 || spec.shape[0] != hiddenDim) {
      _reject(msg.sessionId, SplitErrorCode.tensorMismatch, seq: 0);
      return;
    }
    final int? maxTokens = msg.maxTokens;
    if (maxTokens == null || maxTokens < 1 || maxTokens > kSplitMaxTokens) {
      _reject(msg.sessionId, SplitErrorCode.badMessage, seq: 0);
      return;
    }
    _sessionId = msg.sessionId;
    _lastCoordSeq = msg.seq;
    _stageSeq = 0;
    _expectedNextPos = 0;
    _maxTokens = maxTokens;
    _gotPrefill = false;
    _done = false;
    unawaited(
      messenger
          .send(
            SplitMessage.ready(
              sessionId: msg.sessionId,
              seq: _nextSeq(),
              modelHash: modelHash,
              tokenizerHash: tokenizerHash,
              layerCut: layerCut,
              totalLayers: totalLayers,
              tensor: SplitTensor(<int>[hiddenDim], Float32List(hiddenDim)),
            ),
          )
          .catchError((Object _) => _resetSession()),
    );
    _resetIdleTimer();
  }

  void _sendToken(int token, int pos, bool done) {
    final String? session = _sessionId;
    if (session == null) return;
    unawaited(
      messenger
          .send(
            SplitMessage.token(
              sessionId: session,
              seq: _nextSeq(),
              token: token,
              pos: pos,
              done: done,
            ),
          )
          .catchError((Object _) => _resetSession()),
    );
  }

  int _nextSeq() => _stageSeq++;

  void _rejectActive(String code) {
    final String? session = _sessionId;
    if (session == null) return;
    _reject(session, code, seq: _nextSeq(), reset: true);
  }

  void _reject(
    String session,
    String code, {
    required int seq,
    bool reset = false,
  }) {
    onRejected?.call(code);
    if (reset) _resetSession();
    unawaited(
      messenger
          .send(
            SplitMessage.error(
              sessionId: session,
              seq: seq,
              code: code,
            ),
          )
          .catchError((Object _) {}),
    );
  }

  void _resetIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = Timer(deadlines.idle, () {
      final String? session = _sessionId;
      if (session == null) return;
      _reject(session, SplitErrorCode.timeout, seq: _nextSeq(), reset: true);
    });
  }

  void _resetSession() {
    _idleTimer?.cancel();
    _idleTimer = null;
    _sessionId = null;
    _lastCoordSeq = -1;
    _stageSeq = 0;
    _expectedNextPos = 0;
    _maxTokens = 0;
    _gotPrefill = false;
    _done = false;
  }

  Future<void> close() async {
    _closed = true;
    _resetSession();
    final StreamSubscription<SplitMessage>? sub = _sub;
    _sub = null;
    await sub?.cancel();
    await messenger.close();
  }
}
