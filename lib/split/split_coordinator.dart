// The phone-side coordinator state machine for the Model split lab.
//
// One request in flight, a hard deadline on each reply, strict session and
// sequence checks, and no automatic retry: a timeout or a bad frame aborts the
// session. Before the first token the failure can fall back to Phase A; after
// the first token it stops and offers "Try on the PC" (see split_metrics.dart).
//
// Prompt text stays here. Only hidden-state tensors and one sampled token at a
// time cross the messenger. The model compute lives behind [SplitPrefixCompute]
// so the same machine drives the tiny reference model and the real GGUF model.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'reference_model.dart';
import 'split_messenger.dart';
import 'split_metrics.dart';
import 'split_models.dart';
import 'split_protocol.dart';

class SplitCoordinator {
  SplitCoordinator({
    required SplitMessenger messenger,
    required ReferencePrefix prefix,
    required String modelHash,
    required String tokenizerHash,
    required int maxTokens,
    SplitDeadlines deadlines = const SplitDeadlines(),
    SplitMetrics? metrics,
    Random? random,
    SplitModelProgress? onProgress,
  }) : this.model(
         messenger: messenger,
         prefix: ReferencePrefixCompute(
           prefix,
           modelHash: modelHash,
           tokenizerHash: tokenizerHash,
         ),
         maxTokens: maxTokens,
         deadlines: deadlines,
         metrics: metrics,
         random: random,
         onProgress: onProgress,
       );

  SplitCoordinator.model({
    required this.messenger,
    required SplitPrefixCompute prefix,
    required this.maxTokens,
    this.deadlines = const SplitDeadlines(),
    SplitMetrics? metrics,
    Random? random,
    this.onProgress,
  }) : _prefix = prefix,
       metrics = metrics ?? SplitMetrics(),
       _random = random ?? Random.secure();

  final SplitMessenger messenger;
  final SplitPrefixCompute _prefix;
  final int maxTokens;
  final SplitDeadlines deadlines;
  final SplitMetrics metrics;
  final SplitModelProgress? onProgress;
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
  int _runStartUs = 0;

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

  /// Runs the fixed prompt through the split and returns the outcome.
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
    _runStartUs = _nowUs();
    metrics.prefixMs = 0;
    metrics.firstTokenMs = 0;
    metrics.totalMs = 0;
    metrics.tokenIntervalsMs.clear();
    metrics.rttMs.clear();
    metrics.stepRttMs.clear();
    try {
      await _prefix.reset();
      _promptTokens = await _prefix.tokenize(prompt);
    } catch (_) {
      return _localFailure(SplitErrorCode.modelLoadFailed);
    }
    final String session = _startSession();
    _runCompleter = Completer<SplitRunResult>();
    // Fire the flow; every path completes [_runCompleter] through _succeed/_fail.
    unawaited(_runFlow(session).catchError((Object _) {}));
    return _runCompleter!.future;
  }

  SplitRunResult _localFailure(String code) {
    metrics.runs++;
    metrics.recordFailure(code, tokensBeforeFailure: 0);
    final SplitRunResult result = SplitRunResult(
      ok: false,
      sessionId: '',
      tokens: const <int>[],
      metrics: metrics,
      errorCode: code,
      failureAction: SplitFailureAction.fallbackToPhaseA,
    );
    onProgress?.call('done', 0);
    return result;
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
    onProgress?.call('preparing', 0);
    final SplitMessage ready = await _request(
      SplitMessage.prepare(
        sessionId: session,
        seq: _nextSeq(),
        modelHash: _prefix.modelHash,
        tokenizerHash: _prefix.tokenizerHash,
        layerCut: _prefix.layerCut,
        tensor: _prefix.specTensor(),
        maxTokens: maxTokens,
      ),
      SplitMessageType.ready,
      deadlines.prepare,
    );
    if (_finished) return;
    if (ready.modelHash != _prefix.modelHash) {
      _fail(SplitErrorCode.modelMismatch);
      return;
    }
    if (ready.tokenizerHash != _prefix.tokenizerHash) {
      _fail(SplitErrorCode.tokenizerMismatch);
      return;
    }
    if (ready.layerCut != _prefix.layerCut ||
        ready.totalLayers != _prefix.totalLayers) {
      _fail(SplitErrorCode.layerCutMismatch);
      return;
    }
    final int hiddenDim = _prefix.hiddenDim;
    final SplitTensor? readySpec = ready.tensor;
    if (readySpec == null ||
        readySpec.shape.length != 1 ||
        readySpec.shape[0] != hiddenDim) {
      _fail(SplitErrorCode.tensorMismatch);
      return;
    }
    metrics.prepareMs = ((_nowUs() - prepareStarted) / 1000).round();

    // 2. prefill -> first token
    onProgress?.call('prefilling', 0);
    final int prefixStarted = _nowUs();
    final List<Float32List> hiddenRows = await _prefix.hiddenForPrompt(
      _promptTokens,
    );
    metrics.prefixMs = ((_nowUs() - prefixStarted) / 1000).round();
    if (_finished) return;
    if (hiddenRows.isEmpty) {
      _fail(SplitErrorCode.badMessage, message: 'empty prompt');
      return;
    }
    final Float32List flat = Float32List(hiddenRows.length * hiddenDim);
    for (int r = 0; r < hiddenRows.length; r++) {
      flat.setRange(r * hiddenDim, (r + 1) * hiddenDim, hiddenRows[r]);
    }
    final int prefillStarted = _nowUs();
    final SplitMessage first = await _request(
      SplitMessage.prefill(
        sessionId: session,
        seq: _nextSeq(),
        tensor: SplitTensor(<int>[hiddenRows.length, hiddenDim], flat),
      ),
      SplitMessageType.token,
      deadlines.prefill,
      pos: 0,
    );
    if (_finished) return;
    final int firstAt = _nowUs();
    metrics.prefillMs = ((firstAt - prefillStarted) / 1000).round();
    metrics.firstTokenMs = ((firstAt - _runStartUs) / 1000).round();
    metrics.rttMs.add(metrics.prefillMs);
    _tokens.add(first.token!);
    onProgress?.call('generating', _tokens.length);
    int lastTokenAt = firstAt;
    if (first.done == true || _tokens.length >= maxTokens) {
      await _succeed(session);
      return;
    }

    // 3. one step per token, strictly in position order
    while (_tokens.length < maxTokens) {
      final int pos = _promptTokens.length + _tokens.length - 1;
      final Float32List hidden = await _prefix.hiddenForToken(
        _tokens.last,
        pos,
      );
      if (_finished) return;
      final int stepStarted = _nowUs();
      final SplitMessage tok = await _request(
        SplitMessage.step(
          sessionId: session,
          seq: _nextSeq(),
          pos: pos,
          tensor: SplitTensor(<int>[hiddenDim], hidden),
        ),
        SplitMessageType.token,
        deadlines.step,
        pos: pos,
      );
      if (_finished) return;
      final int at = _nowUs();
      final int stepMs = ((at - stepStarted) / 1000).round();
      metrics.tokenIntervalsMs.add(((at - lastTokenAt) / 1000).round());
      metrics.rttMs.add(stepMs);
      metrics.stepRttMs.add(stepMs);
      lastTokenAt = at;
      _tokens.add(tok.token!);
      onProgress?.call('generating', _tokens.length);
      if (tok.done == true || _tokens.length >= maxTokens) break;
    }
    await _succeed(session);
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
      _fail(
        SplitErrorCode.reorderedFrame,
        message: 'unexpected ${msg.type.wireName}',
      );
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
      if (token < 0 || token >= _prefix.vocabSize) {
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

  Future<void> _succeed(String session) async {
    if (_finished) return;
    List<int>? one;
    try {
      one = await _prefix.runOneDevice(
        List<int>.of(_promptTokens),
        maxTokens: maxTokens,
      );
    } catch (_) {
      one = null;
    }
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
    metrics.lastRunTokens = _tokens.length;
    metrics.totalMs = ((_nowUs() - _runStartUs) / 1000).round();
    metrics.bytesTx = messenger.bytesTx;
    metrics.bytesRx = messenger.bytesRx;
    final SplitRunResult result = SplitRunResult(
      ok: true,
      sessionId: session,
      tokens: List<int>.of(_tokens),
      metrics: metrics,
      matchedOneDevice: one == null ? null : _sameTokens(one, _tokens),
      oneDeviceTokens: one,
    );
    onProgress?.call('done', _tokens.length);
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
    metrics.lastRunTokens = tokensBefore;
    if (_runStartUs > 0) {
      metrics.totalMs = ((_nowUs() - _runStartUs) / 1000).round();
    }
    metrics.bytesTx = messenger.bytesTx;
    metrics.bytesRx = messenger.bytesRx;
    metrics.recordFailure(code, tokensBeforeFailure: tokensBefore);
    onProgress?.call('done', tokensBefore);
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
