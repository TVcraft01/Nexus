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
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ChangeNotifier, debugPrint;

import '../core/crypto.dart' show deriveSplitKey;
import '../core/device_permissions.dart';
import '../core/llm.dart' show kLlamaModel;
import '../mesh/iroh_link.dart';
import '../mesh/mesh_service.dart';
import 'llama_split_engine.dart';
import 'reference_model.dart';
import 'split_coordinator.dart';
import 'split_messenger.dart';
import 'split_metrics.dart';
import 'split_models.dart';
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

/// Outcome of one real Llama 3.2 1B split run on the phone.
class RealRunReport {
  const RealRunReport({
    required this.result,
    this.answer,
    this.loadMs = 0,
    this.phoneModelBytes = 0,
    this.phoneKvBytes = 0,
  });

  final SplitRunResult result;
  final String? answer;
  final int loadMs;
  final int phoneModelBytes;
  final int phoneKvBytes;

  bool get ok => result.ok;

  String get plainFailure => ok
      ? ''
      : splitFailureSentence(
          result.errorCode,
          tokensBeforeFailure: result.tokensBeforeFailure,
          message: result.errorMessage,
        );
}

/// Max new tokens for a normal chat answer through the split. The lab keeps
/// 32 for its fixed prompt; chat gets 48 so an answer can reach a short
/// sentence while staying inside the protocol cap.
const int kRealChatMaxTokens = 48;

/// One plain short line for normal chat when the split cannot answer and the
/// phone's own model answers instead. No codes, no jargon.
const String kSplitChatFallbackPcUnreachable =
    'PC is off or not reachable. Answering on the phone.';
const String kSplitChatFallbackPermission =
    'The PC has not allowed split answers. Answering on the phone.';
const String kSplitChatFallbackPermissionLost =
    'The PC stopped allowing split answers. Answering on the phone.';
const String kSplitChatFallbackStopped =
    'The PC stopped mid-answer. Answering on the phone.';
const String kSplitChatFallbackModel =
    'The PC does not have the same split model. Answering on the phone.';
const String kSplitChatFallbackBusy =
    'A split answer is already running. Answering on the phone.';
const String kSplitChatFallbackGeneric =
    'The split could not run. Answering on the phone.';

/// Maps a split failure to the one short plain line normal chat shows before
/// the phone's local model answers.
String splitChatFallbackLine(String? code, {int tokensBeforeFailure = 0}) {
  switch (code) {
    case SplitErrorCode.noDirectRoute:
    case SplitErrorCode.unpaired:
    case SplitErrorCode.disconnected:
    case SplitErrorCode.timeout:
      return tokensBeforeFailure > 0
          ? kSplitChatFallbackStopped
          : kSplitChatFallbackPcUnreachable;
    case SplitErrorCode.permissionRequired:
      return kSplitChatFallbackPermission;
    case SplitErrorCode.permissionRevoked:
      return kSplitChatFallbackPermissionLost;
    case SplitErrorCode.modelMismatch:
    case SplitErrorCode.tokenizerMismatch:
    case SplitErrorCode.layerCutMismatch:
    case SplitErrorCode.tensorMismatch:
    case SplitErrorCode.modelMissing:
      return kSplitChatFallbackModel;
    case SplitErrorCode.sessionBusy:
      return kSplitChatFallbackBusy;
    default:
      return kSplitChatFallbackGeneric;
  }
}

/// Outcome of one normal-chat attempt through the split pipeline.
class SplitChatOutcome {
  const SplitChatOutcome.notApplicable()
    : usedSplit = false,
      text = null,
      fallbackLine = null,
      code = null;

  const SplitChatOutcome.split(String this.text)
    : usedSplit = true,
      fallbackLine = null,
      code = null;

  const SplitChatOutcome.fallback(String this.fallbackLine, {this.code})
    : usedSplit = false,
      text = null;

  /// True when the split run produced the reply.
  final bool usedSplit;

  /// The split reply, when [usedSplit] is true.
  final String? text;

  /// The one plain line to show before the local model answers.
  final String? fallbackLine;

  /// The split failure code, or null on success/not applicable.
  final String? code;

  bool get applicable => usedSplit || fallbackLine != null;
}

/// Outcome of running the same Llama 3.2 1B model on the PC alone.
class RealBaselineResult {
  const RealBaselineResult({
    required this.tokens,
    required this.answer,
    required this.loadMs,
    required this.prefillMs,
    required this.firstTokenMs,
    required this.tokenIntervalsMs,
    required this.stepRttMs,
    required this.totalMs,
    required this.modelBytes,
    this.modelKvBytes = 0,
  });

  final List<int> tokens;
  final String answer;
  final int loadMs;
  final int prefillMs;
  final int firstTokenMs;
  final List<int> tokenIntervalsMs;
  final List<int> stepRttMs;
  final int totalMs;
  final int modelBytes;
  final int modelKvBytes;

  double get decodeTokensPerSecond {
    if (tokenIntervalsMs.isEmpty) return 0;
    int sum = 0;
    for (final int v in tokenIntervalsMs) {
      sum += v;
    }
    return sum > 0 ? tokenIntervalsMs.length * 1000.0 / sum : 0;
  }

  double get tokensPerSecond =>
      totalMs > 0 ? tokens.length * 1000.0 / totalMs : 0;

  int get meanStepRttMs => stepRttMs.isEmpty
      ? 0
      : (stepRttMs.reduce((int a, int b) => a + b) / stepRttMs.length).round();
}

/// Plain sentences for every failure the lab can show. No code names, no
/// jargon, and always a next step.
String splitFailureSentence(
  String? code, {
  int tokensBeforeFailure = 0,
  String message = '',
}) {
  final String trimmed = message.trim();
  switch (code) {
    case SplitErrorCode.disabled:
      return 'The Model split lab is off. Turn it on first.';
    case SplitErrorCode.sessionBusy:
      return 'A split run is already running. Wait for it to finish.';
    case SplitErrorCode.unpaired:
      return 'This phone and the PC are not paired. Pair them first.';
    case SplitErrorCode.noDirectRoute:
      return 'The PC stage is not reachable. Start Nexus on the PC and turn on '
          'the Model split lab, then try again.';
    case SplitErrorCode.disconnected:
      return tokensBeforeFailure > 0
          ? 'The PC stage stopped before the answer finished. Try on the PC.'
          : 'The PC stage stopped before the answer started. Start Nexus on '
                'the PC and try again.';
    case SplitErrorCode.timeout:
      return tokensBeforeFailure > 0
          ? 'The PC stage stopped before the answer finished. Try on the PC.'
          : 'The PC stage did not answer in time. Start Nexus on the PC and '
                'try again.';
    case SplitErrorCode.permissionRequired:
      return 'The PC has not allowed “Help run split AI models”. Grant it on '
          'the PC, then try again.';
    case SplitErrorCode.permissionRevoked:
      return 'Permission to help run split AI models was removed on the PC. '
          'The run stopped.';
    case SplitErrorCode.modelMismatch:
    case SplitErrorCode.tokenizerMismatch:
    case SplitErrorCode.layerCutMismatch:
    case SplitErrorCode.tensorMismatch:
      return 'The PC stage does not have the same Llama 3.2 1B split as this '
          'phone. Check that both devices have the same model file.';
    case SplitErrorCode.modelMissing:
      return trimmed.isNotEmpty
          ? trimmed
          : 'The PC does not have Llama 3.2 1B. Download it on the PC, then try '
                'again.';
    case SplitErrorCode.modelLoadFailed:
      return trimmed.isNotEmpty
          ? trimmed
          : 'The model could not be loaded on this device. Check the model file '
                'and try again.';
    case SplitErrorCode.notEnoughMemory:
      return trimmed.isNotEmpty
          ? trimmed
          : 'Not enough free memory to load the model layers. Close other apps '
                'and try again.';
    case SplitErrorCode.nativeUnavailable:
      return 'The Llama split engine is not available in this build.';
    default:
      return trimmed.isNotEmpty
          ? trimmed
          : tokensBeforeFailure > 0
          ? 'The PC stage stopped before the answer finished. Try on the PC.'
          : 'The split run stopped. Check that the PC stage is running, then '
                'try again.';
  }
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
  SplitLabService({
    required this.mesh,
    this.iroh,
    this.realModelPathOverride,
    this.freeMemoryOverride,
    this.realPrefixFactory,
    this.realSuffixFactory,
  }) {
    if (enabled) _install();
  }

  final MeshService mesh;
  final IrohLink? iroh;

  /// Test seams for the real model: a path when the file exists, a fake free
  /// memory number, and fake compute halves. Null in the app.
  final Future<String?> Function()? realModelPathOverride;
  final Future<int?> Function()? freeMemoryOverride;
  final SplitPrefixCompute Function()? realPrefixFactory;
  final SplitSuffixCompute Function()? realSuffixFactory;

  final SplitMetrics metrics = SplitMetrics();
  final SplitMetrics realMetrics = SplitMetrics();
  final List<SplitStage> _stages = <SplitStage>[];

  SplitRunResult? lastResult;
  SplitGateDecision? lastGate;
  int? lastPcOnlyMs;
  bool? lastPcMatched;
  String? lastError;
  bool busy = false;

  // Real-model lab state, kept separate from the tiny reference model.
  bool realBusy = false;
  RealRunReport? lastRealRun;
  RealBaselineResult? lastRealBaseline;
  String realPhase = '';
  int realProgressTokens = 0;
  bool? realModelPresent;
  bool _disposed = false;

  SplitPrefixCompute? _realPrefix;
  SplitSuffixCompute? _realSuffix;
  Future<SplitPrefixCompute>? _realPrefixLoading;
  Future<SplitSuffixCompute>? _realSuffixLoading;
  LlamaSplitWorker? _realFullWorker;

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
    final SplitStage stage = SplitStage.lab(
      messenger: connection,
      loader: (String hash) async {
        if (hash == model.modelHash) {
          return ReferenceSuffixCompute(
            model.suffix,
            modelHash: model.modelHash,
            tokenizerHash: model.tokenizerHash,
          );
        }
        if (hash == kRealModelHash) {
          return _ensureRealSuffix();
        }
        return null;
      },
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

  Future<String?> _realModelPath() async {
    if (realModelPathOverride != null) return realModelPathOverride!();
    try {
      final File file = await realSplitModelFile();
      if (!file.existsSync()) return null;
      if (file.lengthSync() != kLlamaModel.bytes) return null;
      return file.path;
    } catch (_) {
      return null;
    }
  }

  Future<bool> checkRealModelPresent() async {
    final bool present = await _realModelPath() != null;
    realModelPresent = present;
    if (!_disposed) notifyListeners();
    return present;
  }

  Future<int?> _freeMemory() async {
    if (freeMemoryOverride != null) return freeMemoryOverride!();
    return readMemAvailableBytes();
  }

  Future<void> _ensureFree(int neededBytes) async {
    final int? free = await _freeMemory();
    if (free != null && free < neededBytes) {
      throw const SplitModelException(
        SplitErrorCode.notEnoughMemory,
        'Not enough free memory to load the model layers. Close other apps '
        'and try again.',
      );
    }
  }

  Future<SplitPrefixCompute> _ensureRealPrefix() async {
    final SplitPrefixCompute? cached = _realPrefix;
    if (cached != null) return cached;
    final Future<SplitPrefixCompute>? loading = _realPrefixLoading;
    if (loading != null) return loading;
    final Future<SplitPrefixCompute> future = _loadRealPrefix();
    _realPrefixLoading = future;
    try {
      final SplitPrefixCompute prefix = await future;
      _realPrefix = prefix;
      return prefix;
    } finally {
      _realPrefixLoading = null;
    }
  }

  Future<SplitPrefixCompute> _loadRealPrefix() async {
    if (realPrefixFactory != null) return realPrefixFactory!();
    final String? path = await _realModelPath();
    if (path == null) {
      throw const SplitModelException(
        SplitErrorCode.modelMissing,
        'Llama 3.2 1B is not on this phone yet. Download it first.',
      );
    }
    await _ensureFree(kRealPhoneNeedBytes);
    final LlamaSplitWorker worker = await LlamaSplitWorker.spawn();
    try {
      final LoadResult meta = await worker.load(
        path: path,
        layerStart: 0,
        layerEnd: kRealLayerCut,
        nCtx: kRealContextSize,
        threads: realSplitThreads(),
      );
      if (meta.layers != kRealLayerCut ||
          meta.hidden != kRealHiddenDim ||
          meta.vocab != kRealVocabSize) {
        throw const SplitModelException(
          SplitErrorCode.modelMismatch,
          'The model file on this phone is not Llama 3.2 1B Q4_K_M.',
        );
      }
      return LlamaSplitPrefix(worker);
    } catch (_) {
      await worker.dispose();
      rethrow;
    }
  }

  Future<SplitSuffixCompute> _ensureRealSuffix() async {
    final SplitSuffixCompute? cached = _realSuffix;
    if (cached != null) return cached;
    final Future<SplitSuffixCompute>? loading = _realSuffixLoading;
    if (loading != null) return loading;
    final Future<SplitSuffixCompute> future = _loadRealSuffix();
    _realSuffixLoading = future;
    try {
      final SplitSuffixCompute suffix = await future;
      _realSuffix = suffix;
      return suffix;
    } finally {
      _realSuffixLoading = null;
    }
  }

  Future<SplitSuffixCompute> _loadRealSuffix() async {
    if (realSuffixFactory != null) return realSuffixFactory!();
    final String? path = await _realModelPath();
    if (path == null) {
      throw const SplitModelException(
        SplitErrorCode.modelMissing,
        'Llama 3.2 1B is not on this PC yet. Download it on the PC first.',
      );
    }
    await _ensureFree(kRealPcSuffixNeedBytes);
    final LlamaSplitWorker worker = await LlamaSplitWorker.spawn();
    try {
      final LoadResult meta = await worker.load(
        path: path,
        layerStart: kRealLayerCut,
        layerEnd: 0,
        nCtx: kRealContextSize,
        threads: realSplitThreads(),
      );
      if (meta.layers != kRealTotalLayers - kRealLayerCut ||
          meta.hidden != kRealHiddenDim ||
          meta.vocab != kRealVocabSize) {
        throw const SplitModelException(
          SplitErrorCode.modelMismatch,
          'The model file on the PC is not Llama 3.2 1B Q4_K_M.',
        );
      }
      return LlamaSplitSuffix(worker);
    } catch (_) {
      await worker.dispose();
      rethrow;
    }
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

  /// Answers a normal chat message through the split pipeline when the lab is
  /// on and this phone has the Llama 3.2 1B split model: the phone runs layers
  /// 0-7 and the paired PC runs layers 8-15.
  ///
  /// Returns [SplitChatOutcome.notApplicable] when the lab is off or this phone
  /// has no split model, so normal chat is unchanged. Otherwise returns the
  /// split answer, or a short plain fallback line for the phone's local model
  /// when the PC is off, unreachable or refuses.
  Future<SplitChatOutcome> answerChat(String prompt) async {
    if (!enabled) return const SplitChatOutcome.notApplicable();
    if (await _realModelPath() == null) {
      return const SplitChatOutcome.notApplicable();
    }
    if (busy || realBusy) {
      return const SplitChatOutcome.fallback(
        kSplitChatFallbackBusy,
        code: SplitErrorCode.sessionBusy,
      );
    }
    final PairedDevice? peer = _chatStagePeer();
    if (peer == null) {
      await _releasePhonePrefix();
      return const SplitChatOutcome.fallback(
        kSplitChatFallbackPcUnreachable,
        code: SplitErrorCode.noDirectRoute,
      );
    }
    final RealRunReport report = await runRealOnPeer(
      peer.id,
      prompt: prompt,
      maxTokens: kRealChatMaxTokens,
    );
    if (report.ok) {
      final String text = (report.answer ?? '').trim();
      if (text.isNotEmpty) return SplitChatOutcome.split(text);
    }
    // The phone model answers next: free the split layers now so the local
    // model has the memory it needs on the same phone.
    await _releasePhonePrefix();
    final String? code = report.ok ? null : report.result.errorCode;
    return SplitChatOutcome.fallback(
      splitChatFallbackLine(
        code,
        tokensBeforeFailure: report.result.tokensBeforeFailure,
      ),
      code: code,
    );
  }

  /// Frees the cached phone layer range so the local model can load after a
  /// split fallback. The next split chat loads it again.
  Future<void> _releasePhonePrefix() async {
    final SplitPrefixCompute? prefix = _realPrefix;
    _realPrefix = null;
    if (prefix == null) return;
    try {
      await prefix.dispose();
    } catch (_) {}
  }

  /// The paired computer normal chat asks to run layers 8-15. Prefers a
  /// desktop that already allows “Help run split AI models” and has a direct
  /// iroh ticket; falls back to any paired desktop with a ticket.
  PairedDevice? _chatStagePeer() {
    PairedDevice? withTicket;
    PairedDevice? anyDesktop;
    for (final PairedDevice peer in mesh.pairedDevices) {
      if (peer.id == mesh.identity.id) continue;
      if (!_looksLikeChatComputer(peer)) continue;
      anyDesktop ??= peer;
      if (peer.irohTicket.isEmpty) continue;
      if (mesh.peerGrants(peer.id).contains(NexusPermission.runSplitModels)) {
        return peer;
      }
      withTicket ??= peer;
    }
    return withTicket ?? anyDesktop;
  }

  static bool _looksLikeChatComputer(PairedDevice peer) {
    final String platform = peer.platform.toLowerCase();
    if (platform == 'linux' ||
        platform == 'macos' ||
        platform == 'windows' ||
        platform == 'desktop') {
      return true;
    }
    final String where = peer.name.toLowerCase();
    return where.contains('pc') ||
        where.contains('desktop') ||
        where.contains('mac') ||
        where.contains('linux') ||
        where.contains('windows');
  }

  /// Runs the real Llama 3.2 1B split with [peerId] over the direct iroh link.
  Future<RealRunReport> runRealOnPeer(
    String peerId, {
    String prompt = kRealDefaultPrompt,
    int maxTokens = kRealMaxTokens,
  }) async {
    if (realBusy) {
      return _realFailure(SplitErrorCode.sessionBusy);
    }
    if (!enabled) {
      return _realFailure(SplitErrorCode.disabled);
    }
    PairedDevice? peer;
    for (final PairedDevice candidate in mesh.pairedDevices) {
      if (candidate.id == peerId) {
        peer = candidate;
        break;
      }
    }
    if (peer == null || peer.pairingSecret.isEmpty) {
      return _realFailure(SplitErrorCode.unpaired);
    }
    final IrohLink? link = iroh;
    if (peer.irohTicket.isEmpty ||
        link == null ||
        link.status != IrohStatus.ready ||
        !link.relaysDisabled) {
      return _realFailure(SplitErrorCode.noDirectRoute);
    }
    final String? path = await _realModelPath();
    if (path == null) {
      return _realFailure(
        SplitErrorCode.modelMissing,
        message: 'Llama 3.2 1B is not on this phone yet. Download it first.',
      );
    }
    try {
      await _ensureFree(kRealPhoneNeedBytes);
    } on SplitModelException catch (error) {
      return _realFailure(error.code, message: error.message);
    }
    if (_disposed) return _realFailure(SplitErrorCode.disabled);
    realBusy = true;
    realPhase = 'Preparing the phone stage…';
    realProgressTokens = 0;
    lastError = null;
    notifyListeners();
    final Stopwatch loadWatch = Stopwatch()..start();
    int loadMs = 0;
    int phoneBytes = 0;
    int phoneKv = 0;
    try {
      final SplitPrefixCompute prefix = await _ensureRealPrefix();
      loadWatch.stop();
      loadMs = loadWatch.elapsedMilliseconds;
      if (prefix is LlamaSplitPrefix) {
        phoneBytes = prefix.loadedBytes;
        phoneKv = prefix.loadedKvBytes;
      }
      if (_disposed) return _realFailure(SplitErrorCode.disabled);
      final IrohPipe? pipe = await link.dialSplit(peer.irohTicket);
      if (pipe == null) {
        return _recordedRealFailure(SplitErrorCode.noDirectRoute);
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
      final SplitCoordinator coordinator = SplitCoordinator.model(
        messenger: messenger,
        prefix: prefix,
        maxTokens: maxTokens,
        deadlines: const SplitDeadlines.real(),
        metrics: realMetrics,
        onProgress: (String phase, int tokens) {
          if (_disposed) return;
          realProgressTokens = tokens;
          realPhase = switch (phase) {
            'preparing' => 'Preparing the PC stage…',
            'prefilling' => 'Running the prompt…',
            'generating' => 'Generating token $tokens…',
            'done' => '',
            _ => realPhase,
          };
          notifyListeners();
        },
      );
      final SplitRunResult result = await coordinator.run(prompt: prompt);
      String? answer;
      if (result.ok) {
        try {
          answer = await prefix.detokenize(result.tokens);
        } catch (_) {
          answer = null;
        }
      }
      final RealRunReport report = RealRunReport(
        result: result,
        answer: answer,
        loadMs: loadMs,
        phoneModelBytes: phoneBytes,
        phoneKvBytes: phoneKv,
      );
      lastRealRun = report;
      lastError = result.ok ? null : result.errorCode;
      realPhase = '';
      realProgressTokens = 0;
      return report;
    } on SplitModelException catch (error) {
      return _realFailureFromReport(
        error.code,
        message: error.message,
        loadMs: loadMs,
        phoneBytes: phoneBytes,
      );
    } on SplitProtocolException catch (error) {
      return _realFailureFromReport(
        error.code,
        message: error.detail,
        loadMs: loadMs,
        phoneBytes: phoneBytes,
      );
    } catch (error) {
      debugPrint('NEXUS split: real run failed (${error.runtimeType})');
      return _realFailureFromReport(
        SplitErrorCode.stageError,
        loadMs: loadMs,
        phoneBytes: phoneBytes,
      );
    } finally {
      realBusy = false;
      realPhase = '';
      if (!_disposed) notifyListeners();
    }
  }

  /// Runs the same Llama 3.2 1B model fully on the PC for the baseline. The
  /// desktop lab screen calls this; the phone does not have the memory for it.
  Future<RealBaselineResult?> runRealOnOneDevice({
    String prompt = kRealDefaultPrompt,
  }) async {
    if (realBusy) return null;
    final String? path = await _realModelPath();
    if (path == null) return null;
    try {
      await _ensureFree(kRealPcFullNeedBytes);
    } catch (_) {
      return null;
    }
    realBusy = true;
    realPhase = 'Loading the full model on the PC…';
    realProgressTokens = 0;
    notifyListeners();
    final Stopwatch loadWatch = Stopwatch()..start();
    int loadMs = 0;
    try {
      LlamaSplitWorker? worker = _realFullWorker;
      if (worker == null) {
        worker = await LlamaSplitWorker.spawn();
        final LoadResult meta = await worker.load(
          path: path,
          layerStart: 0,
          layerEnd: 0,
          nCtx: kRealContextSize,
          threads: realSplitThreads(),
        );
        if (meta.layers != kRealTotalLayers ||
            meta.hidden != kRealHiddenDim ||
            meta.vocab != kRealVocabSize) {
          await worker.dispose();
          return null;
        }
        _realFullWorker = worker;
      }
      loadWatch.stop();
      loadMs = loadWatch.elapsedMilliseconds;
      final LlamaSplitFull full = LlamaSplitFull(worker);
      await worker.reset();
      final List<int> promptTokens = await worker.tokenize(
        prompt,
        maxTokens: kRealMaxPromptTokens,
      );
      final Stopwatch runWatch = Stopwatch()..start();
      realPhase = 'Running the prompt…';
      notifyListeners();
      final int prefillStarted = runWatch.elapsedMilliseconds;
      final int first = await worker.fullPrefill(promptTokens);
      final int firstAt = runWatch.elapsedMilliseconds;
      final int prefillMs = firstAt - prefillStarted;
      final List<int> tokens = <int>[first];
      final List<int> intervals = <int>[];
      final List<int> stepRtts = <int>[];
      realPhase = 'Generating token 1…';
      realProgressTokens = 1;
      notifyListeners();
      if (first != kRealEosToken) {
        int lastAt = firstAt;
        while (tokens.length < kRealMaxTokens) {
          final int pos = promptTokens.length + tokens.length - 1;
          final int stepStart = runWatch.elapsedMilliseconds;
          final int next = await worker.fullStep(tokens.last, pos);
          final int at = runWatch.elapsedMilliseconds;
          intervals.add(at - lastAt);
          stepRtts.add(at - stepStart);
          lastAt = at;
          tokens.add(next);
          realPhase = 'Generating token ${tokens.length}…';
          realProgressTokens = tokens.length;
          notifyListeners();
          if (next == kRealEosToken) break;
        }
      }
      runWatch.stop();
      String answer = '';
      try {
        answer = await full.detokenize(tokens);
      } catch (_) {}
      final RealBaselineResult baseline = RealBaselineResult(
        tokens: tokens,
        answer: answer,
        loadMs: loadMs,
        prefillMs: prefillMs,
        firstTokenMs: prefillMs,
        tokenIntervalsMs: intervals,
        stepRttMs: stepRtts,
        totalMs: runWatch.elapsedMilliseconds,
        modelBytes: full.loadedBytes,
        modelKvBytes: full.loadedKvBytes,
      );
      lastRealBaseline = baseline;
      return baseline;
    } on SplitModelException catch (error) {
      debugPrint('NEXUS split: PC baseline failed (${error.code})');
      return null;
    } catch (error) {
      debugPrint(
        'NEXUS split: PC baseline failed (${error.runtimeType})',
      );
      return null;
    } finally {
      realBusy = false;
      realPhase = '';
      if (!_disposed) notifyListeners();
    }
  }

  RealRunReport _realFailure(String code, {String message = ''}) {
    final SplitRunResult result = SplitRunResult(
      ok: false,
      sessionId: '',
      tokens: const <int>[],
      metrics: realMetrics,
      errorCode: code,
      errorMessage: message,
      failureAction: SplitFailureAction.fallbackToPhaseA,
    );
    final RealRunReport report = RealRunReport(result: result);
    lastRealRun = report;
    lastError = code;
    if (!_disposed) notifyListeners();
    return report;
  }

  RealRunReport _recordedRealFailure(String code) {
    realMetrics.runs++;
    realMetrics.lastRunTokens = 0;
    realMetrics.recordFailure(code, tokensBeforeFailure: 0);
    return _realFailure(code);
  }

  RealRunReport _realFailureFromReport(
    String code, {
    String message = '',
    int loadMs = 0,
    int phoneBytes = 0,
  }) {
    realMetrics.runs++;
    realMetrics.lastRunTokens = 0;
    realMetrics.recordFailure(code, tokensBeforeFailure: 0);
    final SplitRunResult result = SplitRunResult(
      ok: false,
      sessionId: '',
      tokens: const <int>[],
      metrics: realMetrics,
      errorCode: code,
      errorMessage: message,
      failureAction: SplitFailureAction.fallbackToPhaseA,
    );
    final RealRunReport report = RealRunReport(
      result: result,
      loadMs: loadMs,
      phoneModelBytes: phoneBytes,
    );
    lastRealRun = report;
    lastError = code;
    return report;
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
    final SplitPrefixCompute? prefix = _realPrefix;
    _realPrefix = null;
    if (prefix != null) unawaited(prefix.dispose());
    final SplitSuffixCompute? suffix = _realSuffix;
    _realSuffix = null;
    if (suffix != null) unawaited(suffix.dispose());
    final LlamaSplitWorker? full = _realFullWorker;
    _realFullWorker = null;
    if (full != null) unawaited(full.dispose());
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
