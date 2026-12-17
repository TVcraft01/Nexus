// The phone-side coordinator state machine for the Model split lab.
//
// One request in flight, a hard deadline on each reply, strict session and
// sequence checks, and no automatic retry: a timeout or a bad frame aborts the
// session. Before the first token the failure can fall back to Phase A; after
// the first token it stops and offers "Try on the PC" (see split_metrics.dart).
//
// Prompt text stays here. Only hidden-state tensors and one sampled token at a
// time cross the messenger.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'reference_model.dart';
import 'split_messenger.dart';
import 'split_metrics.dart';
import 'split_protocol.dart';

class SplitCoordinator {
  SplitCoordinator({
    required this.messenger,
    required this.prefix,
    required this.modelHash,
    required this.tokenizerHash,
    required this.maxTokens,
    this.deadlines = const SplitDeadlines(),
    SplitMetrics? metrics,
    Random? random,
  }) : metrics = metrics ?? SplitMetrics(),
       _random = random ?? Random.secure();

  final SplitMessenger messenger;
  final ReferencePrefix prefix;
  final String modelHash;
  final String tokenizerHash;
  final int maxTokens;
  final SplitDeadlines deadlines;
  final SplitMetrics metrics;
  final Random _random;
  final Stopwatch _clock = Stopwatch()..start();

  StreamSubscription<SplitMessage>? _sub;
  String? _sessionId;
  int _outSeq = 0;
  int _lastStageSeq = -1;
  SplitMessageType? _expectedType;
  int? _expectedPos;
  String? _healthNonce;
  Completer<SplitMessage>? _pending;
  Completer<SplitRunResult>? _runCompleter;
  Completer<bool>? _healthCompleter;
  Timer? _timer;
  final List<int> _tokens = <int>[];
  List<int> _promptTokens = const <int>[];
  bool _finished = true;
  bool _inFlight = false;
  bool _healthOnly = false;

  bool get isBusy => !_finished || _inFlight;

  int _nowUs() => _clock.elapsedMicroseconds;

  int _nextSeq() => _outSeq++;

  /// Runs one health probe. Allowed only when idle; one request in flight.
  Future<bool> checkHealth() async {
    if (!_finished || _inFlight) return false;
    _healthOnly = true;
    _startSession();
    _healthCompleter = Completer<bool>();
    final String nonce = _randomNonce();
    _healthNonce = nonce;
    final int started = _nowUs();
    try {
      final SplitMessage reply = await _request(
        SplitMessage.health(
          sessionId: _sessionId!,
          seq: _nextSeq(),
          nonce: nonce,
        ),
        SplitMessageType.health,
        deadlines.health,
      );
      if (_finished) return false;
      if (reply.nonce != nonce || reply.reply != true) {
        _fail(SplitErrorCode.badMessage, message: 'bad health reply');
        return false;
      }
      metrics.healthRttMs = ((_nowUs() - started) / 1000).round();
      _finishHealth(true);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Runs the reference prompt through the split and returns the outcome.
  /// [prompt] is tokenized locally and never logged or sent as text.
  Future<SplitRunResult> run({String prompt = kRefDefaultPrompt}) async {
    if (!_finished || _inFlight) {
      return SplitRunResult(
        ok: false,
        sessionId: '',
        tokens: const <int>[],
        metrics: metrics,
        errorCode: SplitErrorCode.sessionBusy,
        failureAction: SplitFailureAction.fallbackToPhaseA,
      );
    }
    _healthOnly = false;
    _promptTokens = prefix.tokenize(prompt);
    final String session = _startSession();
    _runCompleter = Completer<SplitRunResult>();
    // Fire the flow; every path completes [_runCompleter] through _succeed/_fail.
    unawaited(_runFlow(session).catchError((Object _) {}));
    return _runCompleter!.future;
  }

  String _startSession() {
    _sessionId = newSplitSessionId(_random);
    _outSeq = 0;
    _lastStageSeq = -1;
    _expectedType = null;
    _expectedPos = null;
    _pending = null;
    _tokens.clear();
    _finished = false;
    _inFlight = false;
    _sub?.cancel();
    _sub = messenger.incoming.listen(
      _onMessage,
      onError: (Object error) {
        _fail(
          error is SplitProtocolException
              ? error.code
              : SplitErrorCode.disconnected,
        );
      },
      onDone: () => _fail(SplitErrorCode.disconnected),
      cancelOnError: false,
    );
    return _sessionId!;
  }

  Future<void> _runFlow(String session) async {
    // 1. prepare -> ready
    final int prepareStarted = _nowUs();
    final SplitMessage ready = await _request(
      SplitMessage.prepare(
        sessionId: session,
        seq: _nextSeq(),
        modelHash: modelHash,
        tokenizerHash: tokenizerHash,
        layerCut: kRefLayerCut,
        tensor: ReferenceModel.specTensor(),
        maxTokens: maxTokens,
      ),
      SplitMessageType.ready,
      deadlines.prepare,
    );
    if (_finished) return;
    if (ready.modelHash != modelHash) {
      _fail(SplitErrorCode.modelMismatch);
      return;
    }
    if (ready.tokenizerHash != tokenizerHash) {
      _fail(SplitErrorCode.tokenizerMismatch);
      return;
    }
    if (ready.layerCut != kRefLayerCut ||
        ready.totalLayers != kRefTotalLayers) {
      _fail(SplitErrorCode.layerCutMismatch);
      return;
    }
    final SplitTensor? readySpec = ready.tensor;
    if (readySpec == null ||
        readySpec.shape.length != 1 ||
        readySpec.shape[0] != kRefDim) {
      _fail(SplitErrorCode.tensorMismatch);
      return;
    }
    metrics.prepareMs = ((_nowUs() - prepareStarted) / 1000).round();

    // 2. prefill -> first token at position 0
    final List<Float32List> hiddenRows = prefix.hiddenForPrompt(_promptTokens);
    final Float32List flat = Float32List(hiddenRows.length * kRefDim);
    for (int r = 0; r < hiddenRows.length; r++) {
      flat.setRange(r * kRefDim, (r + 1) * kRefDim, hiddenRows[r]);
    }
    final int prefillStarted = _nowUs();
    final SplitMessage first = await _request(
      SplitMessage.prefill(
        sessionId: session,
        seq: _nextSeq(),
        tensor: SplitTensor(<int>[hiddenRows.length, kRefDim], flat),
      ),
      SplitMessageType.token,
      deadlines.prefill,
      pos: 0,
    );
    if (_finished) return;
    final int firstAt = _nowUs();
    metrics.prefillMs = ((firstAt - prefillStarted) / 1000).round();
    metrics.rttMs.add(metrics.prefillMs);
    _tokens.add(first.token!);
    int lastTokenAt = firstAt;
    if (first.done == true || first.token == kRefEosToken) {
      _succeed(session);
      return;
    }

    // 3. one step per token, strictly in position order
    while (_tokens.length < maxTokens) {
      final int pos = _tokens.length;
      final Float32List hidden = prefix.hiddenForToken(_tokens.last);
      final int stepStarted = _nowUs();
      final SplitMessage tok = await _request(
        SplitMessage.step(
          sessionId: session,
          seq: _nextSeq(),
          pos: pos,
          tensor: SplitTensor(<int>[kRefDim], hidden),
        ),
        SplitMessageType.token,
        deadlines.step,
        pos: pos,
      );
      if (_finished) return;
      final int at = _nowUs();
      metrics.tokenIntervalsMs.add(((at - lastTokenAt) / 1000).round());
      metrics.rttMs.add(((at - stepStarted) / 1000).round());
      lastTokenAt = at;
      _tokens.add(tok.token!);
      if (tok.done == true || tok.token == kRefEosToken) break;
    }
    _succeed(session);
  }

  Future<SplitMessage> _request(
    SplitMessage message,
    SplitMessageType expected,
    Duration deadline, {
    int? pos,
  }) {
    _inFlight = true;
    _expectedType = expected;
    _expectedPos = pos;
    final Completer<SplitMessage> completer = Completer<SplitMessage>();
    _pending = completer;
    _timer?.cancel();
    _timer = Timer(deadline, () => _fail(SplitErrorCode.timeout));
    messenger.send(message).catchError((Object _) {
      _fail(SplitErrorCode.disconnected);
    });
    return completer.future;
  }

  void _onMessage(SplitMessage msg) {
    if (_finished) return;
    final String? session = _sessionId;
    if (session == null || msg.sessionId != session) {
      _fail(SplitErrorCode.unknownSession);
      return;
    }
    if (msg.type == SplitMessageType.error) {
      _fail(msg.code ?? SplitErrorCode.stageError, message: msg.message ?? '');
      return;
    }
    if (msg.type == SplitMessageType.abort) {
      _fail(msg.reason ?? SplitErrorCode.stageError);
      return;
    }
    // Strict stage sequence: duplicates and gaps are refused, never buffered.
    if (msg.seq != _lastStageSeq + 1) {
      _fail(
        msg.seq <= _lastStageSeq
            ? SplitErrorCode.duplicateFrame
            : SplitErrorCode.reorderedFrame,
      );
      return;
    }
    // Late frame after a phase ended: the expected reply is no longer this.
    if (msg.type != _expectedType) {
      _fail(SplitErrorCode.reorderedFrame, message: 'unexpected ${msg.type.wireName}');
      return;
    }
    if (msg.type == SplitMessageType.token) {
      final int? pos = msg.pos;
      final int? expected = _expectedPos;
      final int? token = msg.token;
      if (pos == null || expected == null || token == null) {
        _fail(SplitErrorCode.badMessage, message: 'token fields');
        return;
      }
      if (pos < expected) {
        _fail(SplitErrorCode.duplicateFrame);
        return;
      }
      if (pos > expected) {
        _fail(SplitErrorCode.reorderedFrame);
        return;
      }
      if (token < 0 || token >= kRefVocabSize) {
        _fail(SplitErrorCode.badMessage, message: 'token out of range');
        return;
      }
    }
    if (msg.type == SplitMessageType.health) {
      if (msg.nonce != _healthNonce || msg.reply != true) {
        _fail(SplitErrorCode.badMessage, message: 'bad health reply');
        return;
      }
    }
    _lastStageSeq = msg.seq;
    _inFlight = false;
    _timer?.cancel();
    _timer = null;
    _expectedType = null;
    _expectedPos = null;
    final Completer<SplitMessage>? pending = _pending;
    _pending = null;
    if (pending != null && !pending.isCompleted) pending.complete(msg);
  }

  void _succeed(String session) {
    if (_finished) return;
    _finished = true;
    _timer?.cancel();
    _timer = null;
    _inFlight = false;
    final StreamSubscription<SplitMessage>? sub = _sub;
    _sub = null;
    unawaited(sub?.cancel());
    metrics.runs++;
    metrics.tokens += _tokens.length;
    metrics.bytesTx = messenger.bytesTx;
    metrics.bytesRx = messenger.bytesRx;
    final List<int> one = runReferenceOneDevice(
      _promptTokens,
      maxTokens: maxTokens,
    );
    final SplitRunResult result = SplitRunResult(
      ok: true,
      sessionId: session,
      tokens: List<int>.of(_tokens),
      metrics: metrics,
      matchedOneDevice: _sameTokens(one, _tokens),
      oneDeviceTokens: one,
    );
    unawaited(messenger.close());
    final Completer<SplitRunResult>? done = _runCompleter;
    _runCompleter = null;
    if (done != null && !done.isCompleted) done.complete(result);
  }

  void _finishHealth(bool ok) {
    if (_finished) return;
    _finished = true;
    _timer?.cancel();
    _timer = null;
    _inFlight = false;
    final StreamSubscription<SplitMessage>? sub = _sub;
    _sub = null;
    unawaited(sub?.cancel());
    unawaited(messenger.close());
    final Completer<bool>? done = _healthCompleter;
    _healthCompleter = null;
    if (done != null && !done.isCompleted) done.complete(ok);
  }

  void _fail(String code, {String message = ''}) {
    if (_finished) return;
    _finished = true;
    _timer?.cancel();
    _timer = null;
    _inFlight = false;
    final StreamSubscription<SplitMessage>? sub = _sub;
    _sub = null;
    unawaited(sub?.cancel());
    final Completer<SplitMessage>? pending = _pending;
    _pending = null;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(SplitProtocolException(code, message));
    }
    if (_healthOnly) {
      unawaited(messenger.close());
      final Completer<bool>? health = _healthCompleter;
      _healthCompleter = null;
      if (health != null && !health.isCompleted) health.complete(false);
      return;
    }
    final int tokensBefore = _tokens.length;
    metrics.runs++;
    metrics.tokens += tokensBefore;
    metrics.bytesTx = messenger.bytesTx;
    metrics.bytesRx = messenger.bytesRx;
    metrics.recordFailure(code, tokensBeforeFailure: tokensBefore);
    final String? session = _sessionId;
    if (session != null && code != SplitErrorCode.disconnected) {
      // Best effort only: an abort never carries a retry of the failed step.
      unawaited(
        messenger
            .send(
              SplitMessage.abort(
                sessionId: session,
                seq: _nextSeq(),
                reason: code,
              ),
            )
            .catchError((Object _) {}),
      );
    }
    unawaited(messenger.close());
    final SplitRunResult result = SplitRunResult(
      ok: false,
      sessionId: session ?? '',
      tokens: List<int>.of(_tokens),
      metrics: metrics,
      errorCode: code,
      errorMessage: message,
      failureAction: failureActionForTokens(tokensBefore),
    );
    final Completer<SplitRunResult>? done = _runCompleter;
    _runCompleter = null;
    if (done != null && !done.isCompleted) done.complete(result);
  }

  /// Stops an in-flight run without a retry. Safe to call when idle.
  void cancel() {
    if (!_finished) {
      _fail(SplitErrorCode.timeout, message: 'cancelled');
    }
  }

  String _randomNonce() {
    final Uint8List bytes = Uint8List(8);
    for (int i = 0; i < bytes.length; i++) {
      bytes[i] = _random.nextInt(256);
    }
    return bytes.map((int b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static bool _sameTokens(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
