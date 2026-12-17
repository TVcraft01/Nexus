// The Model split lab service: the glue between paired devices, the shared
// iroh endpoint and the pure-Dart state machines.
//
// Default off. When off, no split ALPN handler is installed and no dial is
// made. When on, an inbound split connection is opened only with the pair's
// split key (derived from the pairing secret), and the stage checks the
// "Help run split AI models" permission before split.prepare. Nothing here is
// called by normal chat, the fast path or Phase A.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ChangeNotifier, debugPrint;

import '../core/crypto.dart' show deriveSplitKey;
import '../core/device_permissions.dart';
import '../mesh/iroh_link.dart';
import '../mesh/mesh_service.dart';
import 'reference_model.dart';
import 'split_coordinator.dart';
import 'split_messenger.dart';
import 'split_metrics.dart';
import 'split_protocol.dart';
import 'split_stage.dart';

/// Result of the local one-device reference run ("Try on the PC").
class PcReferenceResult {
  const PcReferenceResult({
    required this.tokens,
    required this.elapsedMs,
  });

  final List<int> tokens;
  final int elapsedMs;
}

class _KeyCandidate {
  const _KeyCandidate(this.peerId, this.key);

  final String peerId;
  final Uint8List key;
}

/// One inbound split connection before and after the peer is identified.
class _InboundConnection implements SplitMessenger {
  _InboundConnection(this._pipe, this._candidates) {
    _sub = _pipe.incoming.listen(
      _onChunk,
      onError: (Object _) => _close(),
      onDone: _close,
      cancelOnError: false,
    );
  }

  final IrohPipe _pipe;
  final List<_KeyCandidate> _candidates;
  final SplitFrameDecoder _decoder = SplitFrameDecoder();
  final StreamController<SplitMessage> _in = StreamController<SplitMessage>();
  final Completer<String?> _peer = Completer<String?>();
  StreamSubscription<List<int>>? _sub;
  Uint8List? _key;
  int _bytesTx = 0;
  int _bytesRx = 0;
  bool _closed = false;

  /// Completes with the paired peer id once a frame opens with its key, or
  /// null when the connection closes or no paired key fits.
  Future<String?> get identified => _peer.future;

  @override
  Stream<SplitMessage> get incoming => _in.stream;

  @override
  int get bytesTx => _bytesTx;

  @override
  int get bytesRx => _bytesRx;

  void _onChunk(List<int> chunk) {
    if (_closed) return;
    try {
      _decoder.add(chunk);
    } on SplitProtocolException {
      _close();
      return;
    }
    while (!_closed) {
      Uint8List? body;
      try {
        body = _decoder.takeFrame();
      } on SplitProtocolException {
        _close();
        return;
      }
      if (body == null) return;
      _bytesRx += body.length;
      unawaited(_open(body));
    }
  }

  Future<void> _open(Uint8List body) async {
    if (_closed) return;
    try {
      final Uint8List? key = _key;
      if (key == null) {
        for (final _KeyCandidate candidate in _candidates) {
          try {
            final SplitMessage message = await SplitWire.open(body, candidate.key);
            if (_closed) return;
            _key = candidate.key;
            if (!_peer.isCompleted) _peer.complete(candidate.peerId);
            if (!_in.isClosed) _in.add(message);
            return;
          } on SplitProtocolException catch (error) {
            if (error.code == SplitErrorCode.plaintextRejected ||
                error.code == SplitErrorCode.unsupportedVersion ||
                error.code == SplitErrorCode.malformedFrame) {
              rethrow;
            }
            // authFailed: this key is not the sender's; try the next pair.
          }
        }
        // No paired device holds this key: unpaired or tampered.
        _close();
        return;
      }
      final SplitMessage message = await SplitWire.open(body, key);
      if (!_in.isClosed) _in.add(message);
    } on SplitProtocolException {
      _close();
    }
  }

  @override
  Future<void> send(SplitMessage message) async {
    final Uint8List? key = _key;
    if (key == null || _closed) {
      throw const SplitProtocolException(SplitErrorCode.disconnected);
    }
    final Uint8List body = await SplitWire.seal(message, key);
    _bytesTx += body.length;
    await _pipe.write(SplitWire.encodeFrameBody(body));
  }

  void _close() {
    if (_closed) return;
    _closed = true;
    if (!_peer.isCompleted) _peer.complete(null);
    unawaited(_sub?.cancel());
    _sub = null;
    if (!_in.isClosed) unawaited(_in.close());
    unawaited(_pipe.close());
  }

  @override
  Future<void> close() async {
    _close();
  }
}

/// The lab for one device: stage on the serving side, coordinator on the
/// dialling side. Off unless [NexusStore.splitLabEnabled] is true.
class SplitLabService extends ChangeNotifier {
  SplitLabService({required this.mesh, this.iroh}) {
    if (enabled) _install();
  }

  final MeshService mesh;
  final IrohLink? iroh;

  final SplitMetrics metrics = SplitMetrics();
  final List<SplitStage> _stages = <SplitStage>[];

  SplitRunResult? lastResult;
  SplitGateDecision? lastGate;
  int? lastPcOnlyMs;
  bool? lastPcMatched;
  String? lastError;
  bool busy = false;
  bool _disposed = false;

  bool get enabled => mesh.store.splitLabEnabled;

  /// Enables or disables the lab. Off removes the split ALPN handler at once,
  /// so no new split connection is served or dialled.
  Future<void> setEnabled(bool value) async {
    if (enabled == value) return;
    mesh.store.splitLabEnabled = value;
    if (value) {
      _install();
    } else {
      if (iroh?.onSplitInbound == _onInbound) iroh?.onSplitInbound = null;
    }
    notifyListeners();
    await mesh.store.save();
  }

  void _install() {
    iroh?.onSplitInbound = _onInbound;
  }

  void _onInbound(IrohPipe pipe) {
    if (!enabled) {
      unawaited(pipe.close());
      return;
    }
    unawaited(_serveInbound(pipe));
  }

  /// Serves one inbound connection as the stage for the paired peer whose key
  /// opens its first frame. Unpaired or plaintext frames close the pipe.
  Future<void> _serveInbound(IrohPipe pipe) async {
    final ReferenceModel model;
    final List<_KeyCandidate> candidates = <_KeyCandidate>[];
    try {
      model = await ReferenceModel.load();
      for (final PairedDevice peer in mesh.pairedDevices) {
        if (peer.pairingSecret.isEmpty) continue;
        candidates.add(
          _KeyCandidate(
            peer.id,
            await deriveSplitKey(
              pairingSecret: peer.pairingSecret,
              myId: mesh.identity.id,
              peerId: peer.id,
            ),
          ),
        );
      }
    } catch (_) {
      await pipe.close();
      return;
    }
    if (candidates.isEmpty) {
      await pipe.close();
      return;
    }
    final _InboundConnection connection = _InboundConnection(pipe, candidates);
    final String? peerId = await connection.identified;
    if (peerId == null || !enabled || _disposed) {
      await connection.close();
      return;
    }
    final SplitStage stage = SplitStage(
      messenger: connection,
      suffix: model.suffix,
      modelHash: model.modelHash,
      tokenizerHash: model.tokenizerHash,
      layerCut: kRefLayerCut,
      totalLayers: kRefTotalLayers,
      canServe: () =>
          enabled &&
          !_disposed &&
          mesh.hasPermission(peerId, NexusPermission.runSplitModels),
      onRejected: (String code) {
        // Code only: never a prompt, a token or a tensor.
        debugPrint('NEXUS split: stage refused $code');
      },
    );
    _stages.add(stage);
  }

  /// Runs the reference prompt split with [peerId] over the direct iroh link.
  /// Returns a failed result with a failure action when there is no route.
  Future<SplitRunResult> runOnPeer(
    String peerId, {
    String prompt = kRefDefaultPrompt,
  }) async {
    if (busy) {
      return _unrecordedFailure(SplitErrorCode.sessionBusy);
    }
    if (!enabled) {
      return _unrecordedFailure(SplitErrorCode.disabled);
    }
    PairedDevice? peer;
    for (final PairedDevice candidate in mesh.pairedDevices) {
      if (candidate.id == peerId) {
        peer = candidate;
        break;
      }
    }
    if (peer == null || peer.pairingSecret.isEmpty) {
      return _recordedFailure(SplitErrorCode.unpaired);
    }
    final IrohLink? link = iroh;
    if (peer.irohTicket.isEmpty ||
        link == null ||
        link.status != IrohStatus.ready ||
        !link.relaysDisabled) {
      return _recordedFailure(SplitErrorCode.noDirectRoute);
    }
    busy = true;
    lastError = null;
    notifyListeners();
    try {
      final IrohPipe? pipe = await link.dialSplit(peer.irohTicket);
      if (pipe == null) {
        return _recordedFailure(SplitErrorCode.noDirectRoute);
      }
      final Uint8List key = await deriveSplitKey(
        pairingSecret: peer.pairingSecret,
        myId: mesh.identity.id,
        peerId: peer.id,
      );
      final SecureSplitMessenger messenger = SecureSplitMessenger(
        pipe: pipe,
        key: key,
      );
      final ReferenceModel model = await ReferenceModel.load();
      final SplitCoordinator coordinator = SplitCoordinator(
        messenger: messenger,
        prefix: model.prefix,
        modelHash: model.modelHash,
        tokenizerHash: model.tokenizerHash,
        maxTokens: kRefMaxTokens,
        metrics: metrics,
      );
      final SplitRunResult result = await coordinator.run(prompt: prompt);
      lastResult = result;
      lastError = result.ok ? null : result.errorCode;
      await _recordGate(model, prompt, result);
      return result;
    } catch (error) {
      debugPrint('NEXUS split: run failed (${error.runtimeType})');
      return _recordedFailure(SplitErrorCode.stageError);
    } finally {
      busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// The local one-device reference run, used by "Try on the PC" and as the
  /// PC-only timing baseline. It never touches the network.
  Future<PcReferenceResult> runOnOneDevice({
    String prompt = kRefDefaultPrompt,
  }) async {
    final ReferenceModel model = await ReferenceModel.load();
    final List<int> promptTokens = model.tokenize(prompt);
    final Stopwatch watch = Stopwatch()..start();
    final List<int> tokens = runReferenceOneDevice(promptTokens);
    watch.stop();
    lastPcOnlyMs = watch.elapsedMilliseconds;
    notifyListeners();
    return PcReferenceResult(tokens: tokens, elapsedMs: watch.elapsedMilliseconds);
  }

  Future<void> _recordGate(
    ReferenceModel model,
    String prompt,
    SplitRunResult result,
  ) async {
    final Stopwatch watch = Stopwatch()..start();
    final List<int> pcTokens = runReferenceOneDevice(model.tokenize(prompt));
    watch.stop();
    lastPcOnlyMs = watch.elapsedMilliseconds;
    lastPcMatched = _sameTokens(pcTokens, result.tokens);
    final int splitTotalMs =
        result.metrics.prepareMs +
        result.metrics.prefillMs +
        result.metrics.tokenIntervalsMs.fold<int>(0, (int a, int b) => a + b);
    final SplitGateDecision gate = evaluateSplitGate(
      pcCannotFit: false,
      splitFits: true,
      pcOnlyMs: lastPcOnlyMs,
      splitTotalMs: splitTotalMs,
      failures: metrics.failures,
      runs: metrics.runs,
    );
    lastGate = gate;
    mesh.store.splitLabLastGate = gate.encode();
    await mesh.store.save();
  }

  /// A local failure before any session started: not counted in the
  /// split run failure rate, but still carries the Phase A fallback action.
  SplitRunResult _unrecordedFailure(String code) => SplitRunResult(
    ok: false,
    sessionId: '',
    tokens: const <int>[],
    metrics: metrics,
    errorCode: code,
    failureAction: SplitFailureAction.fallbackToPhaseA,
  );

  SplitRunResult _recordedFailure(String code) {
    metrics.runs++;
    metrics.recordFailure(code, tokensBeforeFailure: 0);
    lastResult = SplitRunResult(
      ok: false,
      sessionId: '',
      tokens: const <int>[],
      metrics: metrics,
      errorCode: code,
      failureAction: SplitFailureAction.fallbackToPhaseA,
    );
    lastError = code;
    if (!_disposed) notifyListeners();
    return lastResult!;
  }

  static bool _sameTokens(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  void dispose() {
    _disposed = true;
    if (iroh?.onSplitInbound == _onInbound) iroh?.onSplitInbound = null;
    for (final SplitStage stage in _stages) {
      unawaited(stage.close());
    }
    _stages.clear();
    super.dispose();
  }
}

/// Formats a run result as plain local text for the lab screen. No prompt or
/// tensor values are included.
String splitResultText(SplitRunResult result) {
  if (result.ok) {
    return 'ok tokens=${result.tokens.length} '
        'match=${result.matchedOneDevice == true ? 'yes' : 'no'}';
  }
  return 'failed code=${result.errorCode} tokensBeforeFailure='
      '${result.tokensBeforeFailure} action=${result.failureAction?.name}';
}

/// Product name for the screen and docs.
const String kSplitLabTitle = 'Model split lab';

/// Fixed wording for the default-off state.
const String kSplitLabOffLine =
    'Off. The lab is an opt-in test and normal chat never uses it.';
