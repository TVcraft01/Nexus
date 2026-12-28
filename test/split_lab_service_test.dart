// The split lab service over a fake iroh switchboard: paired devices, real
// sealing, split ALPN on the same endpoint, permission guard and every
// rejection path. Only the QUIC transport is faked; no native library needed.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/crypto.dart' show deriveSplitKey;
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/iroh_link.dart';
import 'package:nexus/mesh/mesh_service.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:nexus/split/reference_model.dart';
import 'package:nexus/split/rust_core_bridge.dart';
import 'package:nexus/split/llama_split_engine.dart';
import 'package:nexus/split/split_models.dart';
import 'package:nexus/split/split_lab_service.dart';
import 'package:nexus/split/split_metrics.dart';
import 'package:nexus/split/split_protocol.dart';
import 'package:nexus/core/secret_store.dart';

/// In-memory byte pipe that reports a close to the far end too.
class _Pipe implements IrohPipe {
  final StreamController<List<int>> _in =
      StreamController<List<int>>(sync: true);
  _Pipe? _peer;
  bool _closed = false;

  @override
  Future<void> write(List<int> bytes) async {
    final _Pipe? peer = _peer;
    if (_closed || peer == null || peer._closed || peer._in.isClosed) return;
    peer._in.add(List<int>.of(bytes));
  }

  @override
  Stream<List<int>> get incoming => _in.stream;

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final _Pipe? peer = _peer;
    if (peer != null && !peer._closed) {
      peer._closed = true;
      if (!peer._in.isClosed) unawaited(peer._in.close());
    }
    // Do not wait for a listener: an unlistened controller's close future
    // never completes, and the far side must see the close at once.
    if (!_in.isClosed) unawaited(_in.close());
  }

  static (IrohPipe, IrohPipe) pair() {
    final _Pipe a = _Pipe();
    final _Pipe b = _Pipe();
    a._peer = b;
    b._peer = a;
    return (a, b);
  }
}

class _FakeNetwork {
  final Map<String, _FakeEndpoint> byTicket = <String, _FakeEndpoint>{};
  int binds = 0;
  int dials = 0;

  Future<IrohEndpoint> bind(List<int> secret) async {
    binds++;
    final String id = secret
        .take(7)
        .map((int b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final _FakeEndpoint endpoint = _FakeEndpoint(this, id);
    byTicket[endpoint.ticket] = endpoint;
    return endpoint;
  }
}

class _FakeEndpoint implements IrohEndpoint {
  _FakeEndpoint(this._net, this._id);

  final _FakeNetwork _net;
  final String _id;
  final List<IrohInbound> _ready = <IrohInbound>[];
  final List<Completer<IrohInbound?>> _waiters = <Completer<IrohInbound?>>[];
  bool closed = false;

  @override
  String get ticket => 'ticket:$_id';

  @override
  String get shortCode => IrohTicket.shortCodeFor(_id);

  @override
  Future<IrohPipe> dial(String ticket) => dialAlpn(ticket, kNexusIrohAlpn);

  @override
  Future<IrohPipe> dialAlpn(String ticket, String alpn) async {
    _net.dials++;
    final _FakeEndpoint? target = _net.byTicket[ticket];
    if (target == null || target.closed) {
      throw const SocketException('no such endpoint');
    }
    final (IrohPipe mine, IrohPipe theirs) = _Pipe.pair();
    target._deliver(IrohInbound(alpn, theirs));
    return mine;
  }

  void _deliver(IrohInbound inbound) {
    if (_waiters.isNotEmpty) {
      _waiters.removeAt(0).complete(inbound);
    } else {
      _ready.add(inbound);
    }
  }

  @override
  Future<IrohInbound?> accept() {
    if (_ready.isNotEmpty) {
      return Future<IrohInbound?>.value(_ready.removeAt(0));
    }
    if (closed) return Future<IrohInbound?>.value(null);
    final Completer<IrohInbound?> waiter = Completer<IrohInbound?>();
    _waiters.add(waiter);
    return waiter.future;
  }

  @override
  Future<void> close() async {
    closed = true;
    for (final Completer<IrohInbound?> waiter in _waiters) {
      if (!waiter.isCompleted) waiter.complete(null);
    }
    _waiters.clear();
  }
}

/// A raw peer that speaks the sealed split protocol over an iroh pipe, so a
/// test can send bad frames and read the stage's replies.
class _RawPeer {
  _RawPeer(this.pipe, this.key) {
    _sub = pipe.incoming.listen(_onChunk, onDone: _onDone);
  }

  final IrohPipe pipe;
  final List<int> key;
  final SplitFrameDecoder _decoder = SplitFrameDecoder();
  final List<SplitMessage> received = <SplitMessage>[];
  final Completer<void> _closed = Completer<void>();
  late final StreamSubscription<List<int>> _sub;
  Future<void> _chain = Future<void>.value();
  bool done = false;

  Future<void> get closed => _closed.future;

  void _onChunk(List<int> chunk) {
    try {
      _decoder.add(chunk);
    } catch (_) {
      return;
    }
    while (true) {
      final Uint8List? body;
      try {
        body = _decoder.takeFrame();
      } catch (_) {
        return;
      }
      if (body == null) break;
      _chain = _chain.then((_) async {
        try {
          final SplitMessage msg = await SplitWire.open(body!, key);
          received.add(msg);
        } catch (_) {
          // Ignore unreadable frames in this test helper.
        }
      });
    }
  }

  void _onDone() {
    done = true;
    if (!_closed.isCompleted) _closed.complete();
  }

  Future<void> send(SplitMessage message) async {
    final Uint8List body = await SplitWire.seal(message, key);
    await pipe.write(SplitWire.encodeFrameBody(body));
  }

  Future<void> sendRaw(List<int> bytes) async {
    await pipe.write(bytes);
  }

  Future<SplitMessage> waitFor(
    bool Function(SplitMessage message) test, {
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final Stopwatch watch = Stopwatch()..start();
    while (watch.elapsed < timeout) {
      await _chain;
      for (final SplitMessage msg in received) {
        if (test(msg)) return msg;
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('no matching message within $timeout; got ${received.map((m) => m.type.wireName).toList()}');
  }

  Future<void> cancel() => _sub.cancel();
}

Future<int> _freePort() async {
  final ServerSocket probe = await ServerSocket.bind(
    InternetAddress.loopbackIPv4,
    0,
  );
  final int port = probe.port;
  await probe.close();
  return port;
}

class _Labs {
  _Labs({
    required this.net,
    required this.linkPc,
    required this.linkPhone,
    required this.storePc,
    required this.storePhone,
    required this.meshPc,
    required this.meshPhone,
    required this.labPc,
    required this.labPhone,
    required this.tmp,
  });

  final _FakeNetwork net;
  final IrohLink linkPc;
  final IrohLink linkPhone;
  final NexusStore storePc;
  final NexusStore storePhone;
  final MeshService meshPc;
  final MeshService meshPhone;
  final SplitLabService labPc;
  final SplitLabService labPhone;
  final Directory tmp;

  Future<void> close() async {
    labPc.dispose();
    labPhone.dispose();
    await meshPc.stop();
    await meshPhone.stop();
    linkPc.dispose();
    linkPhone.dispose();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  }
}

Future<_Labs> _buildLabs({
  bool enabled = true,
  bool grant = true,
  Future<String?> Function()? realModelPathPc,
  Future<String?> Function()? realModelPathPhone,
  Future<int?> Function()? freeMemory,
  SplitPrefixCompute Function()? realPrefixFactory,
  SplitSuffixCompute Function()? realSuffixFactory,
  SplitEnginePreference enginePreference = SplitEnginePreference.dart,
  String? rustCoreBinaryOverride,
}) async {
  final Directory tmp = await Directory.systemTemp.createTemp('nexus_split_lab');
  final _FakeNetwork net = _FakeNetwork();
  final IrohLink linkPc = IrohLink(net.bind);
  final IrohLink linkPhone = IrohLink(net.bind);
  await linkPc.start(await irohSecretForSeed(List<int>.filled(32, 31)));
  await linkPhone.start(await irohSecretForSeed(List<int>.filled(32, 32)));

  final int pcPort = await _freePort();
  final int phonePort = await _freePort();
  final NexusStore storePc = NexusStore(explicitPath: '${tmp.path}/pc.json')
    ..port = pcPort;
  final NexusStore storePhone =
      NexusStore(explicitPath: '${tmp.path}/phone.json')..port = phonePort;
  storePc.upsertPaired(<String, dynamic>{
    'id': 'phone-1',
    'name': 'Phone',
    'platform': 'android',
    'address': '127.0.0.1',
    'addresses': <String>['127.0.0.1'],
    'port': phonePort,
    'pairingSecret': 'shared-secret',
    'irohTicket': linkPhone.ticket,
  });
  storePhone.upsertPaired(<String, dynamic>{
    'id': 'pc-1',
    'name': 'PC',
    'platform': 'linux',
    'address': '127.0.0.1',
    'addresses': <String>['127.0.0.1'],
    'port': pcPort,
    'pairingSecret': 'shared-secret',
    'irohTicket': linkPc.ticket,
  });
  // Never implied by shareAiModel: grant it only when asked.
  if (grant) storePc.grantPermission('phone-1', NexusPermission.runSplitModels);
  await storePc.save();
  await storePhone.save();

  final MeshService meshPc = MeshService(
    identity: DeviceInfo(id: 'pc-1', name: 'PC', platform: 'linux'),
    store: storePc,
    connectTimeout: const Duration(milliseconds: 200),
    heartbeatInterval: const Duration(seconds: 10),
  );
  final MeshService meshPhone = MeshService(
    identity: DeviceInfo(id: 'phone-1', name: 'Phone', platform: 'android'),
    store: storePhone,
    connectTimeout: const Duration(milliseconds: 200),
    heartbeatInterval: const Duration(seconds: 10),
  );
  meshPc.attachIroh(linkPc);
  meshPhone.attachIroh(linkPhone);
  await meshPc.start();
  await meshPhone.start();

  final SplitLabService labPc = SplitLabService(
    mesh: meshPc,
    iroh: linkPc,
    realModelPathOverride: realModelPathPc,
    freeMemoryOverride: freeMemory,
    realSuffixFactory: realSuffixFactory,
    enginePreference: enginePreference,
    rustCoreBinaryOverride: rustCoreBinaryOverride,
  );
  final SplitLabService labPhone = SplitLabService(
    mesh: meshPhone,
    iroh: linkPhone,
    realModelPathOverride: realModelPathPhone,
    freeMemoryOverride: freeMemory,
    realPrefixFactory: realPrefixFactory,
  );
  if (enabled) {
    await labPc.setEnabled(true);
    await labPhone.setEnabled(true);
  }
  return _Labs(
    net: net,
    linkPc: linkPc,
    linkPhone: linkPhone,
    storePc: storePc,
    storePhone: storePhone,
    meshPc: meshPc,
    meshPhone: meshPhone,
    labPc: labPc,
    labPhone: labPhone,
    tmp: tmp,
  );
}

Future<_RawPeer> _dialSplitRaw(
  _Labs labs, {
  required List<int> key,
}) async {
  final IrohPipe pipe = await labs.linkPhone.endpoint!.dialAlpn(
    labs.linkPc.ticket,
    kSplitAlpn,
  );
  return _RawPeer(pipe, key);
}

Future<List<int>> _pairKey() => deriveSplitKey(
  pairingSecret: 'shared-secret',
  myId: 'phone-1',
  peerId: 'pc-1',
);


/// Fake real-model halves with the real Llama 3.2 1B metadata and shapes.
class _FakeRealPrefix implements SplitPrefixCompute {
  int tokenizeCalls = 0;
  int hiddenPromptCalls = 0;
  int hiddenTokenCalls = 0;
  int disposeCalls = 0;

  @override
  String get modelHash => kRealModelHash;
  @override
  String get tokenizerHash => kRealTokenizerHash;
  @override
  int get layerCut => kRealLayerCut;
  @override
  int get totalLayers => kRealTotalLayers;
  @override
  int get hiddenDim => kRealHiddenDim;
  @override
  int get vocabSize => kRealVocabSize;

  @override
  SplitTensor specTensor() =>
      SplitTensor(<int>[hiddenDim], Float32List(hiddenDim));

  @override
  Future<List<int>> tokenize(String prompt) async {
    tokenizeCalls++;
    return <int>[11, 12, 13];
  }

  @override
  Future<List<Float32List>> hiddenForPrompt(List<int> tokens) async {
    hiddenPromptCalls++;
    return <Float32List>[
      for (final int token in tokens)
        Float32List(hiddenDim)..[0] = token.toDouble(),
    ];
  }

  @override
  Future<Float32List> hiddenForToken(int token, int pos) async {
    hiddenTokenCalls++;
    return Float32List(hiddenDim)
      ..[0] = token.toDouble()
      ..[1] = pos.toDouble();
  }

  @override
  Future<List<int>?> runOneDevice(
    List<int> tokens, {
    required int maxTokens,
  }) async => null;

  @override
  Future<void> reset() async {}

  @override
  Future<String> detokenize(List<int> tokens) async => 'The capital is Paris.';

  @override
  Future<void> dispose() async {
    disposeCalls++;
  }
}

class _FakeRealSuffix implements SplitSuffixCompute {
  _FakeRealSuffix({this.onFirstStep, this.throwOnStep = false});

  final void Function()? onFirstStep;
  final bool throwOnStep;
  int resetCalls = 0;
  int prefillCalls = 0;
  int stepCalls = 0;
  int promptRows = 0;

  @override
  String get modelHash => kRealModelHash;
  @override
  String get tokenizerHash => kRealTokenizerHash;
  @override
  int get layerCut => kRealLayerCut;
  @override
  int get totalLayers => kRealTotalLayers;
  @override
  int get hiddenDim => kRealHiddenDim;
  @override
  int get vocabSize => kRealVocabSize;
  @override
  int get eosToken => kRealEosToken;

  @override
  Future<void> reset() async {
    resetCalls++;
    stepCalls = 0;
    promptRows = 0;
  }

  @override
  Future<int> samplePrefill(List<Float32List> rows) async {
    prefillCalls++;
    promptRows = rows.length;
    expect(rows.every((Float32List r) => r.length == kRealHiddenDim), isTrue);
    return 100;
  }

  @override
  Future<int> sampleStep(Float32List hidden, int pos) async {
    expect(hidden.length, kRealHiddenDim);
    if (throwOnStep) {
      throw const SplitModelException(
        SplitErrorCode.stageError,
        'The PC stage stopped.',
      );
    }
    if (stepCalls == 0) {
      stepCalls = 1;
      onFirstStep?.call();
      return 101;
    }
    return kRealEosToken;
  }

  @override
  Future<void> dispose() async {}
}

void main() {
  SecureSecrets.setStoreForTesting(MemorySecretStore());
  test('store defaults the lab off', () async {
    final Directory tmp = await Directory.systemTemp.createTemp('nexus_split_off');
    final NexusStore store = NexusStore(explicitPath: '${tmp.path}/s.json');
    expect(store.splitLabEnabled, isFalse);
    expect(store.splitLabLastGate, isEmpty);
    await tmp.delete(recursive: true);
  });

  test('full reference flow runs between two paired lab services', () async {
    final _Labs labs = await _buildLabs();
    try {
      expect(labs.net.binds, 2, reason: 'one iroh endpoint per device, no second port');
      expect(labs.linkPc.relaysDisabled, isTrue);
      expect(labs.linkPhone.relaysDisabled, isTrue);
      final SplitRunResult result = await labs.labPhone.runOnPeer('pc-1');
      expect(result.ok, isTrue, reason: result.errorCode);
      expect(result.tokens, isNotEmpty);
      expect(result.tokens, result.oneDeviceTokens);
      expect(result.matchedOneDevice, isTrue);
      expect(result.metrics.runs, 1);
      expect(result.metrics.failures, 0);
      expect(result.metrics.bytesPerToken, greaterThan(0));
      expect(labs.labPhone.lastGate, isNotNull);
      expect(labs.storePhone.splitLabLastGate, isNotEmpty);

      final PcReferenceResult pc = await labs.labPhone.runOnOneDevice();
      expect(pc.tokens, result.tokens);
      expect(labs.labPhone.lastPcMatched, isTrue);
      expect(labs.net.binds, 2, reason: 'the lab never opens a second listener');
    } finally {
      await labs.close();
    }
  });

  test('PC uses the Rust core by default when the binary exists', () async {
    final String? binary = resolveRustCoreBinary();
    if (binary == null) {
      markTestSkipped('nexus-core binary not built; run cargo build');
      return;
    }
    final _Labs labs = await _buildLabs(
      enginePreference: SplitEnginePreference.auto,
      rustCoreBinaryOverride: binary,
    );
    try {
      final SplitRunResult result = await labs.labPhone.runOnPeer('pc-1');
      expect(result.ok, isTrue, reason: result.errorCode);
      expect(result.tokens, isNotEmpty);
      expect(result.tokens, result.oneDeviceTokens);
      expect(result.matchedOneDevice, isTrue);
      expect(result.metrics.failures, 0);
    } finally {
      await labs.close();
    }
  });

  test('missing Rust binary falls back to the Dart stage', () async {
    final _Labs labs = await _buildLabs(
      enginePreference: SplitEnginePreference.auto,
      rustCoreBinaryOverride: '/definitely/not/here/nexus-core',
    );
    try {
      final SplitRunResult result = await labs.labPhone.runOnPeer('pc-1');
      expect(result.ok, isTrue, reason: result.errorCode);
      expect(result.tokens, result.oneDeviceTokens);
      expect(result.matchedOneDevice, isTrue);
    } finally {
      await labs.close();
    }
  });

  test('NEXUS_SPLIT_ENGINE=dart keeps the old Dart stage even with a binary',
      () async {
    final String? binary = resolveRustCoreBinary();
    final _Labs labs = await _buildLabs(
      rustCoreBinaryOverride: binary,
    );
    try {
      final SplitRunResult result = await labs.labPhone.runOnPeer('pc-1');
      expect(result.ok, isTrue, reason: result.errorCode);
      expect(result.matchedOneDevice, isTrue);
    } finally {
      await labs.close();
    }
  });

  test('real Llama split: Dart phone prefix and Rust PC suffix match baseline',
      () async {
    final String model =
        (Platform.environment['NEXUS_SPLIT_MODEL_PATH'] ?? '').trim();
    final String? binary = resolveRustCoreBinary();
    if (model.isEmpty || !File(model).existsSync() || binary == null) {
      markTestSkipped(
        'set NEXUS_SPLIT_MODEL_PATH and build nexus-core and libnexus_split.so',
      );
      return;
    }
    final _Labs labs = await _buildLabs(
      realModelPathPhone: () async => model,
      realModelPathPc: () async => model,
      enginePreference: SplitEnginePreference.auto,
      rustCoreBinaryOverride: binary,
    );
    try {
      final RealBaselineResult? baseline =
          await labs.labPc.runRealOnOneDevice();
      expect(baseline, isNotNull);
      final RealRunReport split = await labs.labPhone.runRealOnPeer('pc-1');
      expect(split.result.ok, isTrue, reason: split.result.errorCode);
      expect(split.result.tokens, isNotEmpty);
      expect(split.result.tokens, baseline!.tokens);
      expect(split.answer, baseline.answer);
      debugPrint(
        'NEXUS real Rust split: tokens=${split.result.tokens.length} '
        'splitTotalMs=${split.result.metrics.totalMs} '
        'baselineTotalMs=${baseline.totalMs} match=true',
      );
    } finally {
      await labs.close();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('real Llama split: Rust PC stage vs Dart PC stage timings', () async {
    final String model =
        (Platform.environment['NEXUS_SPLIT_MODEL_PATH'] ?? '').trim();
    final String? binary = resolveRustCoreBinary();
    if (model.isEmpty || !File(model).existsSync() || binary == null) {
      markTestSkipped(
        'set NEXUS_SPLIT_MODEL_PATH and build nexus-core and libnexus_split.so',
      );
      return;
    }
    Future<List<RealRunReport>> runEngine(SplitEnginePreference engine) async {
      final _Labs labs = await _buildLabs(
        realModelPathPhone: () async => model,
        realModelPathPc: () async => model,
        enginePreference: engine,
        rustCoreBinaryOverride: binary,
      );
      try {
        final List<RealRunReport> out = <RealRunReport>[];
        for (int i = 0; i < 2; i++) {
          final RealRunReport report =
              await labs.labPhone.runRealOnPeer('pc-1');
          expect(report.result.ok, isTrue, reason: report.result.errorCode);
          out.add(report);
        }
        return out;
      } finally {
        await labs.close();
      }
    }

    final List<RealRunReport> dartRuns =
        await runEngine(SplitEnginePreference.dart);
    final List<RealRunReport> rustRuns =
        await runEngine(SplitEnginePreference.rust);
    expect(rustRuns.first.result.tokens, dartRuns.first.result.tokens);
    for (int i = 0; i < 2; i++) {
      for (final (String name, RealRunReport r) in <(String, RealRunReport)>[
        ('dart', dartRuns[i]),
        ('rust', rustRuns[i]),
      ]) {
        debugPrint(
          'NEXUS real PC stage $name run=${i + 1}: '
          'totalMs=${r.result.metrics.totalMs} '
          'firstTokenMs=${r.result.metrics.firstTokenMs} '
          'prepareMs=${r.result.metrics.prepareMs} '
          'prefillMs=${r.result.metrics.prefillMs} '
          'decodeTokPerSec=${r.result.metrics.decodeTokensPerSecond.toStringAsFixed(1)} '
          'tokens=${r.result.tokens.length}',
        );
      }
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('default off: no handler, no dial, disabled result', () async {
    final _Labs labs = await _buildLabs(enabled: false);
    try {
      expect(labs.storePc.splitLabEnabled, isFalse);
      expect(labs.storePhone.splitLabEnabled, isFalse);
      expect(labs.linkPc.onSplitInbound, isNull);
      expect(labs.linkPhone.onSplitInbound, isNull);
      final SplitRunResult result = await labs.labPhone.runOnPeer('pc-1');
      expect(result.ok, isFalse);
      expect(result.errorCode, SplitErrorCode.disabled);
      expect(result.failureAction, SplitFailureAction.fallbackToPhaseA);
      expect(labs.net.dials, 0);

      // A split dial while the serving lab is off is closed at the link.
      final IrohPipe pipe = await labs.linkPhone.endpoint!.dialAlpn(
        labs.linkPc.ticket,
        kSplitAlpn,
      );
      final Completer<void> done = Completer<void>();
      pipe.incoming.listen((_) {}, onDone: () {
        if (!done.isCompleted) done.complete();
      });
      await done.future.timeout(const Duration(seconds: 2));
    } finally {
      await labs.close();
    }
  });

  test('changing the switch installs and removes the split handler', () async {
    final _Labs labs = await _buildLabs(enabled: false);
    try {
      await labs.labPc.setEnabled(true);
      expect(labs.linkPc.onSplitInbound, isNotNull);
      await labs.labPc.setEnabled(false);
      expect(labs.linkPc.onSplitInbound, isNull);
    } finally {
      await labs.close();
    }
  });

  test('shareAiModel alone does not satisfy the split permission', () async {
    final _Labs labs = await _buildLabs(grant: false);
    try {
      labs.storePc.grantPermission('phone-1', NexusPermission.shareAiModel);
      final SplitRunResult denied = await labs.labPhone.runOnPeer('pc-1');
      expect(denied.ok, isFalse);
      expect(denied.errorCode, SplitErrorCode.permissionRequired);
      expect(denied.tokensBeforeFailure, 0);
      expect(denied.failureAction, SplitFailureAction.fallbackToPhaseA);
      expect(denied.metrics.fallbacks, 1);
    } finally {
      await labs.close();
    }
  });

  test('granting the split permission lets the next run pass', () async {
    final _Labs labs = await _buildLabs(grant: false);
    try {
      final SplitRunResult denied = await labs.labPhone.runOnPeer('pc-1');
      expect(denied.errorCode, SplitErrorCode.permissionRequired);
      labs.storePc.grantPermission('phone-1', NexusPermission.runSplitModels);
      final SplitRunResult ok = await labs.labPhone.runOnPeer('pc-1');
      expect(ok.ok, isTrue, reason: ok.errorCode);
      expect(ok.matchedOneDevice, isTrue);
    } finally {
      await labs.close();
    }
  });

  test('plaintext frames are refused and the link stays usable', () async {
    final _Labs labs = await _buildLabs();
    try {
      final IrohPipe pipe = await labs.linkPhone.endpoint!.dialAlpn(
        labs.linkPc.ticket,
        kSplitAlpn,
      );
      final Completer<void> done = Completer<void>();
      pipe.incoming.listen((_) {}, onDone: () {
        if (!done.isCompleted) done.complete();
      });
      final Map<String, dynamic> plain = SplitMessage.prepare(
        sessionId: newSplitSessionId(),
        seq: 0,
        modelHash: 'm',
        tokenizerHash: 't',
        layerCut: kRefLayerCut,
        tensor: ReferenceModel.specTensor(),
        maxTokens: 4,
      ).toJson();
      await pipe.write(
        SplitWire.encodeFrameBody(Uint8List.fromList(utf8.encode(jsonEncode(plain)))),
      );
      await done.future.timeout(const Duration(seconds: 2));

      final SplitRunResult ok = await labs.labPhone.runOnPeer('pc-1');
      expect(ok.ok, isTrue, reason: ok.errorCode);
    } finally {
      await labs.close();
    }
  });

  test('an unpaired device with the wrong key is refused', () async {
    final _Labs labs = await _buildLabs();
    try {
      final _RawPeer raw = await _dialSplitRaw(
        labs,
        key: List<int>.filled(32, 99),
      );
      try {
        await raw.send(
          SplitMessage.health(
            sessionId: newSplitSessionId(),
            seq: 0,
            nonce: 'x',
          ),
        );
        await raw.closed.timeout(const Duration(seconds: 2));
        expect(raw.received, isEmpty);
      } finally {
        await raw.cancel();
      }
      final SplitRunResult ok = await labs.labPhone.runOnPeer('pc-1');
      expect(ok.ok, isTrue, reason: ok.errorCode);
    } finally {
      await labs.close();
    }
  });

  test('an oversized frame closes the split connection', () async {
    final _Labs labs = await _buildLabs();
    try {
      final _RawPeer raw = await _dialSplitRaw(labs, key: await _pairKey());
      try {
        final Uint8List header = Uint8List(4);
        ByteData.sublistView(header).setUint32(0, kSplitMaxFrameBytes + 10);
        await raw.sendRaw(header);
        await raw.closed.timeout(const Duration(seconds: 2));
      } finally {
        await raw.cancel();
      }
      final SplitRunResult ok = await labs.labPhone.runOnPeer('pc-1');
      expect(ok.ok, isTrue, reason: ok.errorCode);
    } finally {
      await labs.close();
    }
  });

  test('model mismatch is refused before any tensor is sent', () async {
    final _Labs labs = await _buildLabs();
    try {
      final ReferenceModel model = await ReferenceModel.load();
      final _RawPeer raw = await _dialSplitRaw(labs, key: await _pairKey());
      try {
        final String session = newSplitSessionId();
        await raw.send(
          SplitMessage.prepare(
            sessionId: session,
            seq: 0,
            modelHash: 'wrong-model',
            tokenizerHash: model.tokenizerHash,
            layerCut: kRefLayerCut,
            tensor: ReferenceModel.specTensor(),
            maxTokens: 4,
          ),
        );
        final SplitMessage error = await raw.waitFor(
          (m) => m.type == SplitMessageType.error && m.sessionId == session,
        );
        expect(error.code, SplitErrorCode.modelMismatch);
      } finally {
        await raw.cancel();
        await raw.pipe.close();
      }
      final SplitRunResult ok = await labs.labPhone.runOnPeer('pc-1');
      expect(ok.ok, isTrue, reason: ok.errorCode);
    } finally {
      await labs.close();
    }
  });

  test('revoking the permission mid-session stops the next step', () async {
    final _Labs labs = await _buildLabs();
    try {
      final ReferenceModel model = await ReferenceModel.load();
      final _RawPeer raw = await _dialSplitRaw(labs, key: await _pairKey());
      try {
        final String session = newSplitSessionId();
        await raw.send(
          SplitMessage.prepare(
            sessionId: session,
            seq: 0,
            modelHash: model.modelHash,
            tokenizerHash: model.tokenizerHash,
            layerCut: kRefLayerCut,
            tensor: ReferenceModel.specTensor(),
            maxTokens: 4,
          ),
        );
        await raw.waitFor(
          (m) => m.type == SplitMessageType.ready && m.sessionId == session,
        );
        await raw.send(
          SplitMessage.prefill(
            sessionId: session,
            seq: 1,
            tensor: SplitTensor(<int>[1, kRefDim], Float32List(kRefDim)),
          ),
        );
        await raw.waitFor(
          (m) => m.type == SplitMessageType.token && m.pos == 0,
        );
        labs.storePc.revokePermission('phone-1', NexusPermission.runSplitModels);
        await raw.send(
          SplitMessage.step(
            sessionId: session,
            seq: 2,
            pos: 1,
            tensor: SplitTensor(<int>[kRefDim], Float32List(kRefDim)),
          ),
        );
        final SplitMessage error = await raw.waitFor(
          (m) => m.type == SplitMessageType.error,
        );
        expect(error.code, SplitErrorCode.permissionRevoked);
      } finally {
        await raw.cancel();
        await raw.pipe.close();
      }
    } finally {
      await labs.close();
    }
  });

  test('duplicate and reordered tensors are refused over the real wire', () async {
    final _Labs labs = await _buildLabs();
    try {
      final ReferenceModel model = await ReferenceModel.load();
      final _RawPeer raw = await _dialSplitRaw(labs, key: await _pairKey());
      try {
        final String session = newSplitSessionId();
        await raw.send(
          SplitMessage.prepare(
            sessionId: session,
            seq: 0,
            modelHash: model.modelHash,
            tokenizerHash: model.tokenizerHash,
            layerCut: kRefLayerCut,
            tensor: ReferenceModel.specTensor(),
            maxTokens: 4,
          ),
        );
        await raw.waitFor(
          (m) => m.type == SplitMessageType.ready && m.sessionId == session,
        );
        await raw.send(
          SplitMessage.prefill(
            sessionId: session,
            seq: 1,
            tensor: SplitTensor(<int>[1, kRefDim], Float32List(kRefDim)),
          ),
        );
        await raw.waitFor((m) => m.type == SplitMessageType.token);
        expect(raw.received.where((m) => m.type == SplitMessageType.ready).length, 1);
        await raw.send(
          SplitMessage.step(
            sessionId: session,
            seq: 2,
            pos: 2,
            tensor: SplitTensor(<int>[kRefDim], Float32List(kRefDim)),
          ),
        );
        final SplitMessage error = await raw.waitFor(
          (m) => m.type == SplitMessageType.error,
        );
        expect(error.code, SplitErrorCode.reorderedFrame);
      } finally {
        await raw.cancel();
        await raw.pipe.close();
      }
    } finally {
      await labs.close();
    }
  });

  test('real Llama flow runs with fake halves and keeps its metrics separate',
      () async {
    final _FakeRealPrefix prefix = _FakeRealPrefix();
    final _FakeRealSuffix suffix = _FakeRealSuffix();
    final _Labs labs = await _buildLabs(
      realModelPathPhone: () async => '/fake/model.gguf',
      realModelPathPc: () async => '/fake/model.gguf',
      freeMemory: () async => 8 * 1024 * 1024 * 1024,
      realPrefixFactory: () => prefix,
      realSuffixFactory: () => suffix,
    );
    try {
      final RealRunReport report = await labs.labPhone.runRealOnPeer('pc-1');
      expect(report.ok, isTrue, reason: report.result.errorCode);
      expect(report.answer, 'The capital is Paris.');
      expect(report.result.tokens, <int>[100, 101, kRealEosToken]);
      expect(report.result.metrics.prepareMs, greaterThanOrEqualTo(0));
      expect(report.result.metrics.prefixMs, greaterThanOrEqualTo(0));
      expect(report.result.metrics.prefillMs, greaterThanOrEqualTo(0));
      expect(report.result.metrics.firstTokenMs, greaterThan(0));
      expect(report.result.metrics.lastRunBytesPerToken, greaterThan(0));
      expect(report.result.metrics.stepRttMs, hasLength(2));
      expect(report.plainFailure, isEmpty);
      expect(labs.labPhone.realMetrics.runs, 1);
      expect(labs.labPhone.metrics.runs, 0);
      expect(prefix.tokenizeCalls, 1);
      expect(prefix.hiddenPromptCalls, 1);
      expect(prefix.hiddenTokenCalls, 2);
      expect(suffix.prefillCalls, 1);
      expect(suffix.promptRows, 3);
    } finally {
      await labs.close();
    }
  });

  test('missing phone model gives the download sentence', () async {
    final _Labs labs = await _buildLabs(
      realModelPathPhone: () async => null,
      realModelPathPc: () async => '/fake/model.gguf',
      freeMemory: () async => 8 * 1024 * 1024 * 1024,
      realPrefixFactory: _FakeRealPrefix.new,
      realSuffixFactory: _FakeRealSuffix.new,
    );
    try {
      final RealRunReport report = await labs.labPhone.runRealOnPeer('pc-1');
      expect(report.ok, isFalse);
      expect(report.result.errorCode, SplitErrorCode.modelMissing);
      expect(
        report.plainFailure,
        'Llama 3.2 1B is not on this phone yet. Download it first.',
      );
    } finally {
      await labs.close();
    }
  });

  test('missing PC stage gives the unreachable sentence', () async {
    final _Labs labs = await _buildLabs(
      realModelPathPhone: () async => '/fake/model.gguf',
      realModelPathPc: () async => '/fake/model.gguf',
      freeMemory: () async => 8 * 1024 * 1024 * 1024,
      realPrefixFactory: _FakeRealPrefix.new,
      realSuffixFactory: _FakeRealSuffix.new,
    );
    try {
      labs.storePhone.upsertPaired(<String, dynamic>{
        'id': 'pc-1',
        'name': 'PC',
        'platform': 'linux',
        'address': '127.0.0.1',
        'addresses': <String>['127.0.0.1'],
        'port': 0,
        'pairingSecret': 'shared-secret',
        'irohTicket': '',
      });
      labs.meshPhone.reloadPairedDevices();
      final RealRunReport report = await labs.labPhone.runRealOnPeer('pc-1');
      expect(report.ok, isFalse);
      expect(report.result.errorCode, SplitErrorCode.noDirectRoute);
      expect(
        report.plainFailure,
        'The PC stage is not reachable. Start Nexus on the PC and turn on the '
        'Model split lab, then try again.',
      );
    } finally {
      await labs.close();
    }
  });

  test('PC missing the model gives the PC download sentence', () async {
    final _Labs labs = await _buildLabs(
      realModelPathPhone: () async => '/fake/model.gguf',
      realModelPathPc: () async => null,
      freeMemory: () async => 8 * 1024 * 1024 * 1024,
      realPrefixFactory: _FakeRealPrefix.new,
    );
    try {
      final RealRunReport report = await labs.labPhone.runRealOnPeer('pc-1');
      expect(report.ok, isFalse);
      expect(report.result.errorCode, SplitErrorCode.modelMissing);
      expect(
        report.plainFailure,
        'The PC does not have Llama 3.2 1B. Download it on the PC, then try '
        'again.',
      );
    } finally {
      await labs.close();
    }
  });

  test('low free memory refuses before loading any weights', () async {
    final _FakeRealPrefix prefix = _FakeRealPrefix();
    final _Labs labs = await _buildLabs(
      realModelPathPhone: () async => '/fake/model.gguf',
      realModelPathPc: () async => '/fake/model.gguf',
      freeMemory: () async => 64 * 1024 * 1024,
      realPrefixFactory: () => prefix,
      realSuffixFactory: _FakeRealSuffix.new,
    );
    try {
      final RealRunReport report = await labs.labPhone.runRealOnPeer('pc-1');
      expect(report.ok, isFalse);
      expect(report.result.errorCode, SplitErrorCode.notEnoughMemory);
      expect(
        report.plainFailure,
        'Not enough free memory to load the model layers. Close other apps '
        'and try again.',
      );
      expect(prefix.tokenizeCalls, 0);
    } finally {
      await labs.close();
    }
  });

  test('missing split permission gives the grant sentence', () async {
    final _Labs labs = await _buildLabs(
      realModelPathPhone: () async => '/fake/model.gguf',
      realModelPathPc: () async => '/fake/model.gguf',
      freeMemory: () async => 8 * 1024 * 1024 * 1024,
      realPrefixFactory: _FakeRealPrefix.new,
      realSuffixFactory: _FakeRealSuffix.new,
    );
    try {
      labs.storePc.revokePermission('phone-1', NexusPermission.runSplitModels);
      final RealRunReport report = await labs.labPhone.runRealOnPeer('pc-1');
      expect(report.ok, isFalse);
      expect(report.result.errorCode, SplitErrorCode.permissionRequired);
      expect(
        report.plainFailure,
        'The PC has not allowed “Help run split AI models”. Grant it on the PC, '
        'then try again.',
      );
    } finally {
      await labs.close();
    }
  });

  test('permission revoked after the first token stops with the plain sentence',
      () async {
    late _Labs labs;
    final _FakeRealSuffix suffix = _FakeRealSuffix(
      onFirstStep: () {
        labs.storePc.revokePermission(
          'phone-1',
          NexusPermission.runSplitModels,
        );
      },
    );
    labs = await _buildLabs(
      realModelPathPhone: () async => '/fake/model.gguf',
      realModelPathPc: () async => '/fake/model.gguf',
      freeMemory: () async => 8 * 1024 * 1024 * 1024,
      realPrefixFactory: _FakeRealPrefix.new,
      realSuffixFactory: () => suffix,
    );
    try {
      final RealRunReport report = await labs.labPhone.runRealOnPeer('pc-1');
      expect(report.ok, isFalse);
      expect(report.result.errorCode, SplitErrorCode.permissionRevoked);
      expect(report.result.tokensBeforeFailure, 2);
      expect(report.result.failureAction, SplitFailureAction.stopAndOfferPc);
      expect(
        report.plainFailure,
        'Permission to help run split AI models was removed on the PC. The run '
        'stopped.',
      );
    } finally {
      await labs.close();
    }
  });

  test('dead PC stage after the first token gives the stopped sentence',
      () async {
    final _Labs labs = await _buildLabs(
      realModelPathPhone: () async => '/fake/model.gguf',
      realModelPathPc: () async => '/fake/model.gguf',
      freeMemory: () async => 8 * 1024 * 1024 * 1024,
      realPrefixFactory: _FakeRealPrefix.new,
      realSuffixFactory: () => _FakeRealSuffix(throwOnStep: true),
    );
    try {
      final RealRunReport report = await labs.labPhone.runRealOnPeer('pc-1');
      expect(report.ok, isFalse);
      expect(report.result.errorCode, SplitErrorCode.stageError);
      expect(report.result.tokensBeforeFailure, 1);
      expect(report.result.failureAction, SplitFailureAction.stopAndOfferPc);
      expect(
        report.plainFailure,
        'The PC stage stopped before the answer finished. Try on the PC.',
      );
    } finally {
      await labs.close();
    }
  });

  group('normal chat split', () {
    test('lab off: chat is untouched (not applicable)', () async {
      final _Labs labs = await _buildLabs(
        enabled: false,
        realModelPathPhone: () async => '/fake/model.gguf',
        realModelPathPc: () async => '/fake/model.gguf',
        freeMemory: () async => 8 * 1024 * 1024 * 1024,
        realPrefixFactory: _FakeRealPrefix.new,
        realSuffixFactory: _FakeRealSuffix.new,
      );
      try {
        final SplitChatOutcome out = await labs.labPhone.answerChat('hello');
        expect(out.applicable, isFalse);
        expect(out.usedSplit, isFalse);
        expect(labs.net.dials, 0);
      } finally {
        await labs.close();
      }
    });

    test('phone has no split model: chat is untouched (not applicable)',
        () async {
      final _Labs labs = await _buildLabs(
        realModelPathPhone: () async => null,
        realModelPathPc: () async => '/fake/model.gguf',
        freeMemory: () async => 8 * 1024 * 1024 * 1024,
        realPrefixFactory: _FakeRealPrefix.new,
        realSuffixFactory: _FakeRealSuffix.new,
      );
      try {
        final SplitChatOutcome out = await labs.labPhone.answerChat('hello');
        expect(out.applicable, isFalse);
        expect(labs.net.dials, 0);
      } finally {
        await labs.close();
      }
    });

    test('split answers a normal chat message with the PC stage', () async {
      final _FakeRealPrefix prefix = _FakeRealPrefix();
      final _FakeRealSuffix suffix = _FakeRealSuffix();
      final _Labs labs = await _buildLabs(
        realModelPathPhone: () async => '/fake/model.gguf',
        realModelPathPc: () async => '/fake/model.gguf',
        freeMemory: () async => 8 * 1024 * 1024 * 1024,
        realPrefixFactory: () => prefix,
        realSuffixFactory: () => suffix,
      );
      try {
        final SplitChatOutcome out = await labs.labPhone.answerChat(
          'What is the capital of France?',
        );
        expect(out.usedSplit, isTrue, reason: out.code);
        expect(out.text, 'The capital is Paris.');
        expect(out.fallbackLine, isNull);
        expect(prefix.tokenizeCalls, 1);
        expect(suffix.prefillCalls, 1);
      } finally {
        await labs.close();
      }
    });

    test('PC off or no direct ticket: plain fallback line', () async {
      final _Labs labs = await _buildLabs(
        realModelPathPhone: () async => '/fake/model.gguf',
        realModelPathPc: () async => '/fake/model.gguf',
        freeMemory: () async => 8 * 1024 * 1024 * 1024,
        realPrefixFactory: _FakeRealPrefix.new,
        realSuffixFactory: _FakeRealSuffix.new,
      );
      try {
        labs.storePhone.upsertPaired(<String, dynamic>{
          'id': 'pc-1',
          'name': 'PC',
          'platform': 'linux',
          'address': '127.0.0.1',
          'addresses': <String>['127.0.0.1'],
          'port': 0,
          'pairingSecret': 'shared-secret',
          'irohTicket': '',
        });
        labs.meshPhone.reloadPairedDevices();
        final SplitChatOutcome out = await labs.labPhone.answerChat('hello');
        expect(out.usedSplit, isFalse);
        expect(out.code, SplitErrorCode.noDirectRoute);
        expect(out.fallbackLine, kSplitChatFallbackPcUnreachable);
      } finally {
        await labs.close();
      }
    });

    test('PC refuses the split permission: plain fallback line', () async {
      final _Labs labs = await _buildLabs(
        realModelPathPhone: () async => '/fake/model.gguf',
        realModelPathPc: () async => '/fake/model.gguf',
        freeMemory: () async => 8 * 1024 * 1024 * 1024,
        realPrefixFactory: _FakeRealPrefix.new,
        realSuffixFactory: _FakeRealSuffix.new,
      );
      try {
        labs.storePc.revokePermission(
          'phone-1',
          NexusPermission.runSplitModels,
        );
        final SplitChatOutcome out = await labs.labPhone.answerChat('hello');
        expect(out.usedSplit, isFalse);
        expect(out.code, SplitErrorCode.permissionRequired);
        expect(out.fallbackLine, kSplitChatFallbackPermission);
      } finally {
        await labs.close();
      }
    });

    test('PC stops mid-answer: plain fallback line', () async {
      final _Labs labs = await _buildLabs(
        realModelPathPhone: () async => '/fake/model.gguf',
        realModelPathPc: () async => '/fake/model.gguf',
        freeMemory: () async => 8 * 1024 * 1024 * 1024,
        realPrefixFactory: _FakeRealPrefix.new,
        realSuffixFactory: () => _FakeRealSuffix(throwOnStep: true),
      );
      try {
        final SplitChatOutcome out = await labs.labPhone.answerChat('hello');
        expect(out.usedSplit, isFalse);
        expect(out.code, SplitErrorCode.stageError);
        expect(out.fallbackLine, kSplitChatFallbackGeneric);
      } finally {
        await labs.close();
      }
    });

    test('fallback frees the phone split layers for the local model', () async {
      final _FakeRealPrefix prefix = _FakeRealPrefix();
      final _Labs labs = await _buildLabs(
        realModelPathPhone: () async => '/fake/model.gguf',
        realModelPathPc: () async => '/fake/model.gguf',
        freeMemory: () async => 8 * 1024 * 1024 * 1024,
        realPrefixFactory: () => prefix,
        realSuffixFactory: _FakeRealSuffix.new,
      );
      try {
        final SplitChatOutcome first = await labs.labPhone.answerChat('hi');
        expect(first.usedSplit, isTrue);
        expect(prefix.disposeCalls, 0);
        labs.storePc.revokePermission(
          'phone-1',
          NexusPermission.runSplitModels,
        );
        final SplitChatOutcome second = await labs.labPhone.answerChat('hi');
        expect(second.usedSplit, isFalse);
        expect(second.fallbackLine, kSplitChatFallbackPermission);
        expect(prefix.disposeCalls, 1);
      } finally {
        await labs.close();
      }
    });

    test('every split failure has one short plain fallback line', () {
      expect(
        splitChatFallbackLine(SplitErrorCode.noDirectRoute),
        kSplitChatFallbackPcUnreachable,
      );
      expect(
        splitChatFallbackLine(
          SplitErrorCode.timeout,
          tokensBeforeFailure: 2,
        ),
        kSplitChatFallbackStopped,
      );
      expect(
        splitChatFallbackLine(SplitErrorCode.permissionRequired),
        kSplitChatFallbackPermission,
      );
      expect(
        splitChatFallbackLine(SplitErrorCode.permissionRevoked),
        kSplitChatFallbackPermissionLost,
      );
      expect(
        splitChatFallbackLine(SplitErrorCode.modelMismatch),
        kSplitChatFallbackModel,
      );
      expect(
        splitChatFallbackLine(SplitErrorCode.sessionBusy),
        kSplitChatFallbackBusy,
      );
      expect(
        splitChatFallbackLine('anything else'),
        kSplitChatFallbackGeneric,
      );
      for (final String line in <String>[
        kSplitChatFallbackPcUnreachable,
        kSplitChatFallbackPermission,
        kSplitChatFallbackPermissionLost,
        kSplitChatFallbackStopped,
        kSplitChatFallbackModel,
        kSplitChatFallbackBusy,
        kSplitChatFallbackGeneric,
      ]) {
        expect(line.endsWith('Answering on the phone.'), isTrue, reason: line);
        expect(line.contains('\n'), isFalse, reason: line);
      }
    });
  });
}
