// Round-twenty-four attacks on identity validation, per-source discovery
// bounds and the routine/MemoryFact URL redaction fixes.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/memory.dart';
import 'package:nexus/core/query_log.dart';
import 'package:nexus/core/routines.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/discovery.dart';
import 'package:nexus/mesh/mesh_service.dart';

const String _marker = 'https://example.invalid/_r24_marker?token=r24secret';
const String _needle = '_r24_marker';
const String _secret = 'r24secret';

Future<void> _waitFor(
  bool Function() check, {
  Duration limit = const Duration(seconds: 4),
}) async {
  final DateTime deadline = DateTime.now().add(limit);
  while (!check() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class _HubSocket implements DiscoverySocket {
  _HubSocket(this.hub, this.boundAddress, this.port);
  final _Hub hub;
  final String boundAddress;
  @override
  final int port;
  @override
  InternetAddress get address => InternetAddress(boundAddress);
  final List<({InternetAddress target, int port})> sends =
      <({InternetAddress target, int port})>[];
  void Function(List<int> data, InternetAddress from, int fromPort)? _onData;
  bool closed = false;

  void _inject(List<int> data, String fromAddress, int fromPort) {
    if (closed) return;
    _onData?.call(List<int>.of(data), InternetAddress(fromAddress), fromPort);
  }

  @override
  void listen(
    void Function(List<int> data, InternetAddress from, int fromPort) onData,
  ) {
    _onData = onData;
  }

  @override
  int send(List<int> data, InternetAddress target, int targetPort) {
    if (closed) return 0;
    sends.add((target: target, port: targetPort));
    hub.deliver(this, data, target, targetPort);
    return data.length;
  }

  @override
  void joinMulticast(InternetAddress group, [NetworkInterface? iface]) {}

  @override
  void close() {
    closed = true;
    hub.remove(this);
  }
}

class _Hub {
  final Map<int, List<_HubSocket>> _byPort = <int, List<_HubSocket>>{};
  void add(_HubSocket socket) =>
      _byPort.putIfAbsent(socket.port, () => <_HubSocket>[]).add(socket);
  void remove(_HubSocket socket) => _byPort[socket.port]?.remove(socket);
  List<_HubSocket> on(int port) => _byPort[port] ?? const <_HubSocket>[];
  void deliver(
    _HubSocket sender,
    List<int> data,
    InternetAddress target,
    int targetPort,
  ) {
    final String text = utf8.decode(data, allowMalformed: true);
    if (text.contains('#receive-probe')) {
      sender._inject(data, '127.0.0.1', targetPort);
      return;
    }
    if (target == InternetAddress.loopbackIPv4 ||
        target == DiscoveryService.group ||
        target == DiscoveryService.broadcast) {
      for (final _HubSocket peer in List<_HubSocket>.of(on(targetPort))) {
        if (peer == sender) continue;
        peer._inject(data, sender.boundAddress, sender.port);
      }
      return;
    }
    for (final _HubSocket peer in List<_HubSocket>.of(on(targetPort))) {
      if (peer != sender && peer.boundAddress == target.address) {
        peer._inject(data, sender.boundAddress, sender.port);
      }
    }
  }

  void inject(int port, List<int> data, String fromAddress, int fromPort) {
    for (final _HubSocket peer in List<_HubSocket>.of(on(port))) {
      peer._inject(data, fromAddress, fromPort);
    }
  }
}

List<int> _announce({
  required String id,
  String name = 'Peer',
  int port = 51820,
}) =>
    utf8.encode(jsonEncode(<String, Object?>{
      'v': 1,
      'id': id,
      'name': name,
      'platform': 'linux',
      'port': port,
    }));

class _FakeClipboard implements ClipboardBackend {
  @override
  Future<String?> readText() async => null;
  @override
  Future<void> writeText(String text) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SecureSecrets.setStoreForTesting(MemorySecretStore());

  test('identity validation rejects corrupt, truncated, hidden and lookalike ids; normal discovery still works',
      () async {
    expect(isValidDeviceId(generateDeviceId()), isTrue);
    expect(isValidDeviceId('phone-1'), isTrue);
    expect(isValidDeviceId('a' * 128), isTrue);
    expect(isValidDeviceId('a' * 129), isFalse);
    for (final String bad in <String>[
      '',
      'unknown',
      ' ',
      'has space',
      'has\thidden',
      'has#hash',
      '\u200b' * 32,
      '\u202e' * 32,
      '\u0430' * 32, // Cyrillic a, a lookalike for Latin a
      'abc\u0007def',
      'abc\u0000def',
    ]) {
      expect(isValidDeviceId(bad), isFalse, reason: 'accepted unsafe id');
    }

    final Directory dir = await Directory.systemTemp.createTemp('nexus_r24_id');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final String path = '${dir.path}/state.json';
    final File file = File(path);

    // Missing identity file: fresh identity is generated and saved, and normal
    // discovery still finds a peer.
    NexusStore miss = NexusStore(explicitPath: path);
    await miss.load();
    expect(isValidDeviceId(miss.identity.id), isFalse);
    DeviceInfo fresh = DeviceInfo(
      id: generateDeviceId(),
      name: 'Phone',
      platform: 'linux',
    );
    miss.setIdentity(fresh);
    await miss.save();
    NexusStore reload = NexusStore(explicitPath: path);
    await reload.load();
    expect(reload.identity.id, fresh.id);

    // Corrupt/truncated file, bad JSON shapes and unsafe saved ids: load drops
    // the identity, a new valid one is generated, and the state is repaired.
    final List<String> rawStates = <String>[
      '{"identity":{"id":"abc",',
      '{"identity":{"id":42,"name":"Phone"}}',
      '{"identity":{"id":"unknown","name":"Phone","platform":"linux"}}',
      '{"identity":{"id":"${'\u200b' * 32}","name":"Phone","platform":"linux"}}',
      '{"identity":{"id":"${'\u0430' * 32}","name":"Phone","platform":"linux"}}',
      '{"identity":{"id":"${'a' * 129}","name":"Phone","platform":"linux"}}',
    ];
    for (final String raw in rawStates) {
      await file.writeAsString(raw);
      final NexusStore bad = NexusStore(explicitPath: path);
      await bad.load();
      expect(isValidDeviceId(bad.identity.id), isFalse);
      final DeviceInfo repaired = DeviceInfo(
        id: generateDeviceId(),
        name: 'Phone',
        platform: 'linux',
      );
      bad.setIdentity(repaired);
      await bad.save();
      final NexusStore check = NexusStore(explicitPath: path);
      await check.load();
      expect(check.identity.id, repaired.id);
      expect(isValidDeviceId(check.identity.id), isTrue);
    }

    // Normal discovery with a newly generated identity and no old file.
    await file.delete();
    const int port = 45941;
    final _Hub hub = _Hub();
    final List<DiscoveredDevice> heard = <DiscoveredDevice>[];
    final _HubSocket socket = _HubSocket(hub, '127.0.0.20', port);
    final DiscoveryService service = DiscoveryService(
      identity: DeviceInfo(id: generateDeviceId(), name: 'Fresh', platform: 'linux'),
      onDiscovered: heard.add,
      port: port,
      socketFactory: (InternetAddress bind, int p) async => socket,
      probeWait: const Duration(milliseconds: 1),
      probeTries: 3,
      repairBackoff: Duration.zero,
      networkWatchInterval: Duration.zero,
    );
    hub.add(socket);
    await service.start();
    await _waitFor(() => service.status.selfCheck == true);
    hub.inject(
      port,
      _announce(id: 'normal-peer', name: 'Normal'),
      '10.0.0.12',
      47000,
    );
    await _waitFor(() => heard.any((d) => d.id == 'normal-peer'));
    expect(heard.any((d) => d.id == 'normal-peer'), isTrue);
    await service.stop();
  });

  test('discovery rejects hidden/lookalike/overlong ids and caps per-source reply table',
      () async {
    const int port = 45942;
    final _Hub hub = _Hub();
    final List<DiscoveredDevice> heard = <DiscoveredDevice>[];
    final _HubSocket socket = _HubSocket(hub, '127.0.0.21', port);
    final DiscoveryService service = DiscoveryService(
      identity: DeviceInfo(id: 'svc-r24', name: 'R24', platform: 'linux'),
      onDiscovered: heard.add,
      port: port,
      socketFactory: (InternetAddress bind, int p) async => socket,
      probeWait: const Duration(milliseconds: 1),
      probeTries: 3,
      repairBackoff: Duration.zero,
      networkWatchInterval: Duration.zero,
    );
    hub.add(socket);
    await service.start();
    await _waitFor(() => service.status.selfCheck == true);
    final List<List<int>> bad = <List<int>>[
      _announce(id: '\u200b' * 32),
      _announce(id: '\u202e' * 32),
      _announce(id: '\u0430' * 32),
      _announce(id: 'has#hash'),
      _announce(id: 'has space'),
      _announce(id: 'a' * 129),
      utf8.encode('{"v":1,"id":'),
    ];
    for (final List<int> packet in bad) {
      hub.inject(port, packet, '10.4.0.1', 44000);
      hub.inject(port, packet, '10.4.0.2', 44000);
    }
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(heard, isEmpty, reason: 'bad ids must not become devices');
    expect(
      socket.sends.where((s) => s.target.address.startsWith('10.4.0.')).length,
      0,
      reason: 'bad ids must not receive a reply',
    );

    // Fill the reply table with distinct sources: it stays capped, and a
    // spoofed extra source gets no reply while the table is full.
    for (int i = 0; i < 400; i++) {
      final String addr = '10.5.${i ~/ 256}.${i % 256}';
      hub.inject(port, _announce(id: 'peer-$i'), addr, 45000);
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(service.debugReplyTableSize, lessThanOrEqualTo(256));
    expect(service.debugHeardLogTableSize, lessThanOrEqualTo(256));
    final int beforeNew = socket.sends
        .where((s) => s.target.address == '10.9.9.9')
        .length;
    hub.inject(port, _announce(id: 'late-peer'), '10.9.9.9', 46000);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final int afterNew = socket.sends
        .where((s) => s.target.address == '10.9.9.9')
        .length;
    expect(afterNew - beforeNew, 0);
    await service.stop();
  });

  test('one discovery peer cannot crowd a real peer out of MeshService nearby',
      () async {
    final Directory dir =
        await Directory.systemTemp.createTemp('nexus_r24_nearby');
    final NexusStore store = NexusStore(explicitPath: '${dir.path}/state.json')
      ..port = 53392;
    await store.load();
    await store.save();
    final MeshService mesh = MeshService(
      identity: DeviceInfo(id: 'r24-device', name: 'R24', platform: 'linux'),
      store: store,
      clipboard: _FakeClipboard(),
      heartbeatInterval: const Duration(seconds: 5),
      connectTimeout: const Duration(milliseconds: 300),
    );
    await mesh.start();
    addTearDown(() async {
      await mesh.stop();
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final DateTime base = DateTime.now();
    mesh.debugDiscoveryHeard(DiscoveredDevice(
      id: 'real-peer',
      name: 'Real',
      platform: 'android',
      address: '10.9.9.9',
      port: 51000,
      lastSeen: base,
    ));
    for (int i = 0; i < 600; i++) {
      mesh.debugDiscoveryHeard(DiscoveredDevice(
        id: 'spoof-$i',
        name: 'Spoof',
        platform: 'linux',
        address: '10.0.0.5',
        port: 52000 + i,
        lastSeen: base.add(Duration(milliseconds: i + 1)),
      ));
    }
    expect(mesh.nearbyDevices.any((d) => d.id == 'real-peer'), isTrue,
        reason: 'one source crowded the real peer out');
    final int spoofCount = mesh.nearbyDevices
        .where((d) => d.address == '10.0.0.5')
        .length;
    expect(spoofCount, lessThanOrEqualTo(32));
    expect(mesh.debugNearbyCount(), lessThanOrEqualTo(256));
    expect(mesh.debugKnownAddressCount(), lessThanOrEqualTo(64));
    // Existing peer changing port still updates under the quota.
    mesh.debugDiscoveryHeard(DiscoveredDevice(
      id: 'spoof-0',
      name: 'Spoof',
      platform: 'linux',
      address: '10.0.0.5',
      port: 60000,
      lastSeen: base.add(const Duration(seconds: 2)),
    ));
    expect(
      mesh.nearbyDevices
          .firstWhere((d) => d.id == 'spoof-0')
          .port,
      60000,
    );
  });

  test('routine id URL and MemoryFact source URL stay out of state, logs and cards',
      () async {
    final Directory dir = await Directory.systemTemp.createTemp('nexus_r24_redact');
    addTearDown(() async {
      QueryLog.i.resetForTest();
      QueryLog.directoryOverride = null;
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final String path = '${dir.path}/state.json';
    final Map<String, dynamic> routine = <String, dynamic>{
      'id': _marker,
      'name': 'morning',
      'steps': <Object?>[
        <String, dynamic>{
          'action': 'app_open',
          'params': <String, dynamic>{'app_name': 'Browser'},
          'label': 'open browser',
        },
        <String, dynamic>{
          'action': 'leave',
          'params': <String, dynamic>{'for': 'work'},
        },
      ],
      'occurrences': <Object?>[
        <String, dynamic>{
          'at': DateTime(2026, 12, 25, 8).toIso8601String(),
          'stepTimes': <String>[
            DateTime(2026, 12, 25, 8).toIso8601String(),
            DateTime(2026, 12, 25, 8, 5).toIso8601String(),
          ],
        },
      ],
    };
    // A legacy/corrupt state file that already carries URLs in a routine id
    // and a MemoryFact source must be cleaned on load and never reappear.
    await File(path).writeAsString(jsonEncode(<String, dynamic>{
      'agent': <String, dynamic>{
        'facts': <Object?>[
          <String, dynamic>{
            'text': 'safe fact',
            'stamp': <String, dynamic>{
              'origin': 'device',
              'source': _marker,
              'learnedAt': DateTime(2026, 12, 25).toIso8601String(),
            },
          },
        ],
        'routines': <String>[jsonEncode(routine)],
      },
    }));
    final NexusStore store = NexusStore(explicitPath: path);
    await store.load();
    final Routines routines = Routines(store: store);
    await routines.ensureLoaded();
    // Facts parsed from the old file are redacted; save writes the clean form.
    store.agentFacts = store.agentFacts;
    await store.save();
    String saved = await File(path).readAsString();
    expect(saved.contains(_needle), isFalse);
    expect(saved.contains(_secret), isFalse);
    expect(saved, contains('"origin":"device"'));
    expect(routines.routines, hasLength(1));
    expect(routines.routines.first.id.contains(_needle), isFalse);
    expect(routines.routines.first.id, '[url]');
    expect(routines.routines.first.offerLine().contains(_needle), isFalse);

    // Remote replay/offer with URL in the id is refused outright.
    final Routines replay = Routines(store: store);
    await replay.ensureLoaded();
    final int before = replay.routines.length;
    await replay.adoptRemote(jsonEncode(routine));
    expect(replay.routines.length, before);
    saved = await File(path).readAsString();
    expect(saved.contains(_needle), isFalse);
    expect(saved.contains(_secret), isFalse);

    // Restart: origin intact, source and id remain clean, logs/cards clean.
    final NexusStore restarted = NexusStore(explicitPath: path);
    await restarted.load();
    expect(restarted.agentFacts, hasLength(1));
    expect(restarted.agentFacts.first.stamp.origin, MemoryOrigin.device);
    expect(restarted.agentFacts.first.stamp.source, '[url]');
    expect(restarted.agentFacts.first.describe().contains(_needle), isFalse);
    QueryLog.directoryOverride = dir;
    QueryLog.flushDelay = const Duration(milliseconds: 10);
    QueryLog.i.syncedFact('fact ${restarted.agentFacts.first.text}',
        from: 'Phone ${restarted.agentFacts.first.stamp.source}');
    QueryLog.i.write('routine', <String, dynamic>{
      'id': restarted.agentRoutines.first,
    });
    await Future<void>.delayed(const Duration(milliseconds: 120));
    final String logText =
        await File('${dir.path}/assistant_log.jsonl').readAsString();
    expect(logText.contains(_needle), isFalse);
    expect(logText.contains(_secret), isFalse);
  });
}
