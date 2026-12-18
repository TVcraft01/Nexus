// The PC-side stage state machine for the Model split lab.
//
// It owns the remaining layers, the output projection and sampling. It accepts
// one session at a time, checks permission before split.prepare and again
// before every prefill/step (a revoked permission stops the session), and
// refuses duplicate, late, reordered or oversized requests. It returns one
// sampled token per request — logits never leave the stage. The compute lives
// behind [SplitSuffixCompute] so one machine drives the tiny reference model
// and the real GGUF model.
library;

import 'dart:async';
import 'dart:typed_data';

import 'reference_model.dart';
import 'split_messenger.dart';
import 'split_metrics.dart';
import 'split_models.dart';
import 'split_protocol.dart';

typedef SplitStageModelLoader =
    Future<SplitSuffixCompute?> Function(String modelHash);

class SplitStage {
  SplitStage({
    required SplitMessenger messenger,
    required ReferenceSuffix suffix,
    required String modelHash,
    required String tokenizerHash,
    required int layerCut,
    required int totalLayers,
    required bool Function() canServe,
    SplitDeadlines deadlines = const SplitDeadlines(),
    int hiddenDim = kRefDim,
    int vocabSize = kRefVocabSize,
    void Function(String code)? onRejected,
  }) : this.lab(
         messenger: messenger,
         loader: (String hash) async => hash == modelHash
             ? ReferenceSuffixCompute(
                 suffix,
                 modelHash: modelHash,
                 tokenizerHash: tokenizerHash,
               )
             : null,
         canServe: canServe,
         deadlines: deadlines,
         onRejected: onRejected,
       );

  SplitStage.lab({
    required this.messenger,
    required SplitStageModelLoader loader,
    required this.canServe,
    this.deadlines = const SplitDeadlines(),
    this.onRejected,
  }) : _loader = loader {
    _sub = messenger.incoming.listen(
      _onMessage,
      onError: (Object _) => _onDisconnected(),
      onDone: _onDisconnected,
      cancelOnError: false,
    );
  }

  final SplitMessenger messenger;
  final SplitStageModelLoader _loader;

  /// Serving-side guard: true only when the lab is on and the paired peer
  /// holds "Help run split AI models". Checked before prepare and on every
  /// prefill/step, so a revoke stops a running session.
  final bool Function() canServe;
  final SplitDeadlines deadlines;
  final void Function(String code)? onRejected;

  StreamSubscription<SplitMessage>? _sub;
  SplitSuffixCompute? _model;
  String? _sessionId;
  String? _loadingSessionId;
  bool _loadingPrepare = false;
  bool _cancelPrepare = false;
  bool _processing = false;
  int _lastCoordSeq = -1;
  int _stageSeq = 0;
  int _expectedNextPos = 0;
  int _maxTokens = 0;
  int _generated = 0;
  bool _gotPrefill = false;
  bool _done = false;
  Timer? _idleTimer;
  bool _closed = false;

  bool get hasActiveSession => _sessionId != null;

  String? get sessionId => _sessionId;

  void _onDisconnected() {
    _resetSession();
    _cancelPrepare = true;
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
      _onPrepare(msg);
      return;
    }
    if (_loadingPrepare) {
      if (msg.type == SplitMessageType.abort ||
          msg.type == SplitMessageType.error) {
        if (msg.sessionId == _loadingSessionId) _cancelPrepare = true;
      }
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
    if (_processing) {
      _rejectActive(SplitErrorCode.reorderedFrame);
      return;
    }
    final SplitSuffixCompute? model = _model;
    if (model == null) {
      _rejectActive(SplitErrorCode.unknownSession);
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
            tensor.shape[1] != model.hiddenDim ||
            tensor.shape[0] < 1 ||
            tensor.shape[0] > kSplitMaxPromptTokens) {
          _rejectActive(SplitErrorCode.tensorMismatch);
          return;
        }
        final List<Float32List> rows = <Float32List>[];
        final Float32List values = tensor.values;
        final int dim = model.hiddenDim;
        for (int r = 0; r < tensor.shape[0]; r++) {
          rows.add(
            Float32List.fromList(values.sublist(r * dim, (r + 1) * dim)),
          );
        }
        _processing = true;
        unawaited(_runPrefill(model, msg, session, rows));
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
        if (tensor.shape.length != 1 || tensor.shape[0] != model.hiddenDim) {
          _rejectActive(SplitErrorCode.tensorMismatch);
          return;
        }
        _processing = true;
        unawaited(
          _runStep(
            model,
            msg,
            session,
            pos,
            Float32List.fromList(tensor.values),
          ),
        );
        return;
      default:
        _rejectActive(SplitErrorCode.badMessage);
        return;
    }
  }

  void _onPrepare(SplitMessage msg) {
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
    if (_loadingPrepare) {
      _reject(msg.sessionId, SplitErrorCode.sessionBusy, seq: 0);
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
    _loadingPrepare = true;
    _cancelPrepare = false;
    _loadingSessionId = msg.sessionId;
    unawaited(_loadAndPrepare(msg));
  }

  Future<void> _loadAndPrepare(SplitMessage msg) async {
    try {
      SplitSuffixCompute? model;
      try {
        model = await _loader(msg.modelHash ?? '');
      } on SplitProtocolException catch (error) {
        if (!_closed && !_cancelPrepare) {
          _reject(msg.sessionId, error.code, seq: 0);
        }
        return;
      } on SplitModelException catch (error) {
        if (!_closed && !_cancelPrepare) {
          _reject(msg.sessionId, error.code, seq: 0);
        }
        return;
      } catch (_) {
        model = null;
      }
      if (_closed || _cancelPrepare) return;
      if (model == null) {
        _reject(msg.sessionId, SplitErrorCode.modelMismatch, seq: 0);
        return;
      }
      if (!canServe()) {
        _reject(msg.sessionId, SplitErrorCode.permissionRevoked, seq: 0);
        return;
      }
      if (msg.tokenizerHash != model.tokenizerHash) {
        _reject(msg.sessionId, SplitErrorCode.tokenizerMismatch, seq: 0);
        return;
      }
      if (msg.layerCut != model.layerCut) {
        _reject(msg.sessionId, SplitErrorCode.layerCutMismatch, seq: 0);
        return;
      }
      final SplitTensor? spec = msg.tensor;
      if (spec == null ||
          spec.shape.length != 1 ||
          spec.shape[0] != model.hiddenDim) {
        _reject(msg.sessionId, SplitErrorCode.tensorMismatch, seq: 0);
        return;
      }
      final int? maxTokens = msg.maxTokens;
      if (maxTokens == null || maxTokens < 1 || maxTokens > kSplitMaxTokens) {
        _reject(msg.sessionId, SplitErrorCode.badMessage, seq: 0);
        return;
      }
      try {
        await model.reset();
      } catch (_) {
        _reject(msg.sessionId, SplitErrorCode.modelLoadFailed, seq: 0);
        return;
      }
      if (_closed || _cancelPrepare) return;
      _model = model;
      _sessionId = msg.sessionId;
      _lastCoordSeq = msg.seq;
      _stageSeq = 0;
      _expectedNextPos = 0;
      _maxTokens = maxTokens;
      _generated = 0;
      _gotPrefill = false;
      _done = false;
      _processing = false;
      unawaited(
        messenger
            .send(
              SplitMessage.ready(
                sessionId: msg.sessionId,
                seq: _nextSeq(),
                modelHash: model.modelHash,
                tokenizerHash: model.tokenizerHash,
                layerCut: model.layerCut,
                totalLayers: model.totalLayers,
                tensor: SplitTensor(
                  <int>[model.hiddenDim],
                  Float32List(model.hiddenDim),
                ),
              ),
            )
            .catchError((Object _) => _resetSession()),
      );
      _resetIdleTimer();
    } finally {
      _loadingPrepare = false;
      _cancelPrepare = false;
      _loadingSessionId = null;
    }
  }

  Future<void> _runPrefill(
    SplitSuffixCompute model,
    SplitMessage msg,
    String session,
    List<Float32List> rows,
  ) async {
    int token = 0;
    try {
      token = await model.samplePrefill(rows);
    } catch (_) {
      _processing = false;
      if (!_closed && _sessionId == session) {
        _rejectActive(SplitErrorCode.stageError);
      }
      return;
    }
    if (_closed || _sessionId != session) return;
    _processing = false;
    _generated = 1;
    final bool done = token == model.eosToken || _generated >= _maxTokens;
    _gotPrefill = true;
    _lastCoordSeq = msg.seq;
    _expectedNextPos = rows.length;
    _done = done;
    _sendToken(token, 0, done);
    _resetIdleTimer();
  }

  Future<void> _runStep(
    SplitSuffixCompute model,
    SplitMessage msg,
    String session,
    int pos,
    Float32List hidden,
  ) async {
    int token = 0;
    try {
      token = await model.sampleStep(hidden, pos);
    } catch (_) {
      _processing = false;
      if (!_closed && _sessionId == session) {
        _rejectActive(SplitErrorCode.stageError);
      }
      return;
    }
    if (_closed || _sessionId != session) return;
    _processing = false;
    _generated++;
    final bool done = token == model.eosToken || _generated >= _maxTokens;
    _lastCoordSeq = msg.seq;
    _expectedNextPos = pos + 1;
    _done = done;
    _sendToken(token, pos, done);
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
    _model = null;
    _processing = false;
    _lastCoordSeq = -1;
    _stageSeq = 0;
    _expectedNextPos = 0;
    _maxTokens = 0;
    _generated = 0;
    _gotPrefill = false;
    _done = false;
  }

  Future<void> close() async {
    _closed = true;
    _cancelPrepare = true;
    _resetSession();
    final StreamSubscription<SplitMessage>? sub = _sub;
    _sub = null;
    await sub?.cancel();
    await messenger.close();
  }
}
