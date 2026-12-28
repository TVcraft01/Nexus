// Round-twenty-three attacks on the discovery loop fix, MemoryFact provenance
// redaction and routine URL refusal.
//
// The new discovery limits are checked with real Dart DiscoveryService
// instances over an in-memory datagram hub (two peers, a three-peer chain, a
// changing-port peer, a fast-flood peer, empty/spoofed ids, a storm and a
// restart mid-storm), and the MeshService nearby/known-address caps are
// checked directly. Memory provenance, routine refusal and allowed routine
// replay are checked through storage, restart and QueryLog.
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

const String _marker = 'https://example.invalid/_r23_marker?token=r23secret';
const String _needle = '_r23_marker';
const String _secret = 'r23secret';

Future<void> _waitFor(
  bool Function() check, {
  Duration limit = const Duration(seconds: 4),
}) async {
  final DateTime deadline = DateTime.now().add(limit);
  while (!check() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// One fake peer socket connected to [_Hub].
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

/// A tiny UDP-like router for Dart DiscoveryService instances on one port.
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
    final bool probe = text.contains('#receive-probe');
    if (probe) {
      // The receive probe must reach only the sender that sent it.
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

List<int> _announcePacket({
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

  test('two and three Dart services find each other and a peer port change',
      () async {
    const int port = 45931;
    final _Hub hub = _Hub();
    int nextAddress = 1;
    DiscoveryService make(String id, List<DiscoveredDevice> heard) {
      final String address = '127.0.0.${nextAddress++}';
      return DiscoveryService(
        identity: DeviceInfo(id: id, name: 'Device $id', platform: 'linux'),
        onDiscovered: heard.add,
        port: port,
        socketFactory: (InternetAddress bind, int p) async {
          final _HubSocket socket = _HubSocket(hub, address, p);
          hub.add(socket);
          return socket;
        },
        probeWait: const Duration(milliseconds: 1),
        probeTries: 3,
        repairBackoff: Duration.zero,
        networkWatchInterval: Duration.zero,
      );
    }

    final List<DiscoveredDevice> heardA = <DiscoveredDevice>[];
    final List<DiscoveredDevice> heardB = <DiscoveredDevice>[];
    final List<DiscoveredDevice> heardC = <DiscoveredDevice>[];
    final DiscoveryService a = make('dev-a', heardA);
    final DiscoveryService b = make('dev-b', heardB);
    final DiscoveryService c = make('dev-c', heardC);
    await a.start();
    await b.start();
    await _waitFor(() =>
        heardA.any((d) => d.id == 'dev-b') &&
        heardB.any((d) => d.id == 'dev-a'));
    expect(heardA.any((d) => d.id == 'dev-b'), isTrue,
        reason: 'two Dart discovery services must find each other');
    expect(heardB.any((d) => d.id == 'dev-a'), isTrue);

    // Third peer joins: all three form a chain of peers that hear each other.
    await c.start();
    await _waitFor(() =>
        heardA.any((d) => d.id == 'dev-c') &&
        heardB.any((d) => d.id == 'dev-c') &&
        heardC.any((d) => d.id == 'dev-a') &&
        heardC.any((d) => d.id == 'dev-b'));
    expect(heardA.any((d) => d.id == 'dev-c'), isTrue);
    expect(heardB.any((d) => d.id == 'dev-c'), isTrue);
    expect(heardC.any((d) => d.id == 'dev-a'), isTrue);
    expect(heardC.any((d) => d.id == 'dev-b'), isTrue);

    // A peer that changes its announced port is updated, not duplicated.
    hub.inject(
      port,
      _announcePacket(id: 'port-peer', port: 60000),
      '10.0.0.7',
      41000,
    );
    await _waitFor(() => heardA.any(
          (d) => d.id == 'port-peer' && d.port == 60000,
        ));
    hub.inject(
      port,
      _announcePacket(id: 'port-peer', port: 60001),
      '10.0.0.7',
      41001,
    );
    await _waitFor(() => heardA.any(
          (d) => d.id == 'port-peer' && d.port == 60001,
        ));
    expect(
      heardA.lastWhere((d) => d.id == 'port-peer').port,
      60001,
    );

    await a.stop();
    await b.stop();
    await c.stop();
  });

  test('storm, spoofed ids, changing ports, fast peer and restart stay bounded',
      () async {
    const int port = 45932;
    final _Hub hub = _Hub();
    final List<String> logs = <String>[];
    final savedPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = savedPrint);

    final List<DiscoveredDevice> heard = <DiscoveredDevice>[];
    late DiscoveryService service;
    final _HubSocket socket = _HubSocket(hub, '127.0.0.10', port);
    service = DiscoveryService(
      identity: DeviceInfo(
        id: 'svc-storm',
        name: 'Storm Device',
        platform: 'linux',
      ),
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
    logs.clear();

    // Empty id, own id, own probe id, over-long id and malformed JSON: none
    // may become a discovered device or receive a reply.
    final List<List<int>> bad = <List<int>>[
      _announcePacket(id: ''),
      _announcePacket(id: 'svc-storm'),
      _announcePacket(id: 'svc-storm#receive-probe'),
      _announcePacket(id: 'x' * 400),
      utf8.encode('{not json'),
    ];
    for (int i = 0; i < 20; i++) {
      for (final List<int> packet in bad) {
        hub.inject(port, packet, '10.0.0.9', 42000 + i);
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(heard, isEmpty, reason: 'bad ids must not become devices');
    expect(
      socket.sends.where((s) => s.target.address == '10.0.0.9'),
      isEmpty,
      reason: 'bad ids must not receive a reply',
    );

    // Fast peer that answers at once with a fresh id every time: one reply
    // per source address, even while the source port changes every packet.
    final Stopwatch stormWatch = Stopwatch()..start();
    for (int i = 0; i < 2000; i++) {
      hub.inject(
        port,
        _announcePacket(
          id: 'spooffast-$i',
          name: 'Fast $i',
          port: 51820 + (i % 1000),
        ),
        '10.0.0.5',
        43000 + i,
      );
    }
    stormWatch.stop();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(
      socket.sends.where((s) => s.target.address == '10.0.0.5').length,
      1,
      reason: 'a storm from one address must get at most one reply',
    );
    expect(service.debugReplyTableSize, 1);
    expect(service.debugHeardLogTableSize, 1);
    expect(
      logs.where((line) => line.contains('NEXUS discovery: heard')).length,
      1,
      reason: 'a broadcast storm must not flood the log',
    );
    expect(stormWatch.elapsed, lessThan(const Duration(seconds: 5)),
        reason: 'the storm must not spin the event loop');

    // Many spoofed source addresses cannot grow the reply or log tables past
    // their hard caps.
    for (int i = 0; i < 300; i++) {
      final String source = '10.1.${(i ~/ 256)}.${i % 256}';
      hub.inject(port, _announcePacket(id: 'src-$i'), source, 44000);
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(service.debugReplyTableSize, lessThanOrEqualTo(256));
    expect(service.debugHeardLogTableSize, lessThanOrEqualTo(256));
    expect(
      socket.sends.where((s) => s.target.address.startsWith('10.1.')).length,
      lessThanOrEqualTo(256),
    );

    // A fast peer that stops: it hears a bounded number of replies and then
    // discovery continues normally for another peer.
    for (int i = 0; i < 50; i++) {
      hub.inject(port, _announcePacket(id: 'stop-peer'), '10.0.0.6', 45000);
    }
    expect(
      socket.sends.where((s) => s.target.address == '10.0.0.6').length,
      lessThanOrEqualTo(1),
      reason: 'a fast peer gets at most one reply per source address',
    );
    expect(heard.any((d) => d.id == 'stop-peer'), isTrue);

    // Restart mid-storm: stop while packets arrive, then a fresh service on
    // the same port finds a normal peer again within a few seconds.
    for (int i = 0; i < 100; i++) {
      hub.inject(port, _announcePacket(id: 'mid-$i'), '10.0.0.11', 46000);
    }
    await service.stop();
    expect(service.debugReplyTableSize, 0);
    for (int i = 0; i < 100; i++) {
      hub.inject(port, _announcePacket(id: 'after-$i'), '10.0.0.11', 46000);
    }
    final List<DiscoveredDevice> heardAfter = <DiscoveredDevice>[];
    final _HubSocket socket2 = _HubSocket(hub, '127.0.0.11', port);
    final DiscoveryService restarted = DiscoveryService(
      identity: DeviceInfo(
        id: 'svc-storm-restarted',
        name: 'Storm Device',
        platform: 'linux',
      ),
      onDiscovered: heardAfter.add,
      port: port,
      socketFactory: (InternetAddress bind, int p) async => socket2,
      probeWait: const Duration(milliseconds: 1),
      probeTries: 3,
      repairBackoff: Duration.zero,
      networkWatchInterval: Duration.zero,
    );
    hub.add(socket2);
    await restarted.start();
    hub.inject(
      port,
      _announcePacket(id: 'normal-peer', name: 'Normal'),
      '10.0.0.12',
      47000,
    );
    await _waitFor(() => heardAfter.any((d) => d.id == 'normal-peer'));
    expect(heardAfter.any((d) => d.id == 'normal-peer'), isTrue);
    expect(
      socket2.sends.where((s) => s.target.address == '10.0.0.12').length,
      1,
    );
    await restarted.stop();
  });

  test('MeshService nearby and known-address lists stay capped under spoofed ids',
      () async {
    final Directory dir = await Directory.systemTemp.createTemp('nexus_r23_mesh');
    SecureSecrets.setStoreForTesting(MemorySecretStore());
    final NexusStore store = NexusStore(explicitPath: '${dir.path}/state.json')
      ..port = 53391;
    await store.load();
    await store.save();
    final MeshService mesh = MeshService(
      identity: DeviceInfo(
        id: 'cap-device',
        name: 'Caps Device',
        platform: 'linux',
      ),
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
    for (int i = 0; i < 600; i++) {
      mesh.debugDiscoveryHeard(DiscoveredDevice(
        id: 'spoof-$i',
        name: 'Spoof',
        platform: 'linux',
        address: '10.2.${i ~/ 256}.${i % 256}',
        port: 51000 + i,
        lastSeen: base.add(Duration(milliseconds: i)),
      ));
    }
    expect(mesh.debugNearbyCount(), lessThanOrEqualTo(256),
        reason: 'nearby map grew to ${mesh.debugNearbyCount()}');
    expect(mesh.debugKnownAddressCount(), lessThanOrEqualTo(64),
        reason: 'known addresses grew to ${mesh.debugKnownAddressCount()}');
    expect(store.neighbors.length, lessThanOrEqualTo(12));
    // The most recently heard device is the one kept.
    expect(mesh.nearbyDevices.first.id, 'spoof-599');
  });

  test('MemoryFact origin survives, URL text stays out of state, cards and logs',
      () async {
    final Directory dir = await Directory.systemTemp.createTemp('nexus_r23_mem');
    addTearDown(() async {
      QueryLog.i.resetForTest();
      QueryLog.directoryOverride = null;
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final String path = '${dir.path}/state.json';
    final NexusStore store = NexusStore(explicitPath: path);
    await store.load();
    store.agentFacts = <MemoryFact>[
      MemoryFact(
        'my link is $_marker',
        MemoryStamp.now(MemoryOrigin.device, 'Phone A'),
      ),
      MemoryFact(
        'my source is secret',
        MemoryStamp.now(MemoryOrigin.system, _marker),
      ),
      MemoryFact(
        'my inference is secret',
        MemoryStamp(
          origin: MemoryOrigin.inferred,
          source: 'rule',
          learnedAt: DateTime(2026, 12, 25),
          inferredFrom: _marker,
        ),
      ),
    ];
    await store.save();
    String saved = await File(path).readAsString();
    expect(saved.contains(_needle), isFalse);
    expect(saved.contains(_secret), isFalse);
    expect(saved, contains('"origin":"device"'));
    expect(saved, contains('"origin":"inferred"'));

    // Restart: provenance is intact, URL text is still absent, and cards show
    // neither the URL nor the secret.
    final NexusStore restarted = NexusStore(explicitPath: path);
    await restarted.load();
    final List<MemoryFact> facts = restarted.agentFacts;
    expect(facts.length, 3);
    expect(facts[0].stamp.origin, MemoryOrigin.device);
    expect(facts[0].stamp.source, 'Phone A');
    expect(facts[0].text.contains(_needle), isFalse);
    expect(facts[0].describe().contains(_needle), isFalse);
    expect(facts[0].explain(DateTime(2026, 12, 25)).contains(_needle), isFalse);
    expect(facts[1].stamp.origin, MemoryOrigin.system);
    expect(facts[1].stamp.source, '[url]');
    expect(facts[2].stamp.origin, MemoryOrigin.inferred);
    expect(facts[2].stamp.inferredFrom, '[url]');
    for (final MemoryFact fact in facts) {
      expect(jsonEncode(fact.toJson()).contains(_needle), isFalse);
      expect(jsonEncode(fact.toJson()).contains(_secret), isFalse);
    }

    // A routine replay with a URL action must not dirty the fact or the state.
    final Routines routines = Routines(store: restarted);
    await routines.ensureLoaded();
    await routines.recordAction(
      'open_url',
      <String, dynamic>{'url': _marker},
      label: 'opened $_marker',
    );
    await routines.recordAction(
      'open_app',
      <String, dynamic>{
        'app_name': 'Browser',
        'nested': <String, dynamic>{
          'scheme': 'https',
          'host': 'example.invalid',
          'path': '/$_needle',
        },
      },
      label: 'opened ${base64Encode(utf8.encode(_marker))}',
    );
    await restarted.save();
    saved = await File(path).readAsString();
    expect(saved.contains(_needle), isFalse);
    expect(saved.contains(_secret), isFalse);
    expect(saved, contains('"origin":"device"'));
    final NexusStore again = NexusStore(explicitPath: path);
    await again.load();
    expect(again.agentFacts.length, 3);
    expect(again.agentFacts.first.stamp.origin, MemoryOrigin.device);
    expect(again.agentFacts.first.text.contains(_needle), isFalse);

    // QueryLog's synced-fact route keeps the fact but never the URL.
    QueryLog.directoryOverride = dir;
    QueryLog.flushDelay = const Duration(milliseconds: 10);
    for (int i = 0; i < 8; i++) {
      QueryLog.i.syncedFact(
        'fact $i $_marker',
        from: 'Phone A $_marker',
      );
      QueryLog.i.write('probe', <String, dynamic>{'detail': _marker});
    }
    await Future<void>.delayed(const Duration(milliseconds: 150));
    final File log = File('${dir.path}/assistant_log.jsonl');
    expect(await log.exists(), isTrue);
    final String text = await log.readAsString();
    expect(text.contains(_needle), isFalse);
    expect(text.contains(_secret), isFalse);
    expect(text, contains('fact-sync'));
  });

  test('routine URL refusal covers id and kept fields; dropped fields vanish; allowed routine runs',
      () async {
    final Map<String, dynamic> base = <String, dynamic>{
      'id': 'routine-1',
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
    expect(syncSafeRoutineFromJson(base), isNotNull);

    final List<Map<String, dynamic>> bad = <Map<String, dynamic>>[
      <String, dynamic>{...base, 'id': _marker},
      <String, dynamic>{...base, 'id': base64Encode(utf8.encode(_marker))},
      <String, dynamic>{...base, 'name': _marker},
      <String, dynamic>{
        ...base,
        'steps': <Object?>[
          <String, dynamic>{
            'action': 'app_open',
            'params': <String, dynamic>{'app_name': 'Browser'},
            'label': Uri.encodeComponent(_marker),
          },
          <String, dynamic>{
            'action': 'leave',
            'params': <String, dynamic>{'for': 'work'},
          },
        ],
      },
      <String, dynamic>{
        ...base,
        'steps': <Object?>[
          <String, dynamic>{
            'action': 'leave',
            'params': <String, dynamic>{'for': _marker},
          },
          <String, dynamic>{
            'action': 'leave',
            'params': <String, dynamic>{'for': 'work'},
          },
        ],
      },
    ];
    for (final Map<String, dynamic> raw in bad) {
      expect(syncSafeRoutineFromJson(raw), isNull,
          reason: 'kept URL was accepted: ${raw['id']} ${raw['name']}');
    }

    // A URL in a dropped field is accepted only into the clean copy, and the
    // stored line carries neither the URL nor the dropped field.
    final Map<String, dynamic> extra = <String, dynamic>{
      ...base,
      'extra': <String, dynamic>{'url': _marker},
      'steps': <Object?>[
        <String, dynamic>{
          'action': 'app_open',
          'params': <String, dynamic>{
            'app_name': 'Browser',
            'nested': <String, dynamic>{
              'scheme': 'https',
              'host': 'example.invalid',
              'path': '/$_needle',
            },
          },
        },
        <String, dynamic>{
          'action': 'leave',
          'params': <String, dynamic>{
            'for': 'work',
            'url': _marker,
          },
        },
      ],
    };
    final Routine? cleanExtra = syncSafeRoutineFromJson(extra);
    expect(cleanExtra, isNotNull);
    expect(cleanExtra!.toJsonLine().contains(_needle), isFalse);
    expect(cleanExtra.toJsonLine().contains(_secret), isFalse);
    expect(cleanExtra.steps.first.params.containsKey('nested'), isFalse);
    expect(cleanExtra.steps.last.params.containsKey('url'), isFalse);

    final Directory dir = await Directory.systemTemp.createTemp('nexus_r23_routine');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final String path = '${dir.path}/state.json';
    final NexusStore store = NexusStore(explicitPath: path);
    await store.load();
    final Routines routines = Routines(store: store);
    await routines.ensureLoaded();
    final List<String> ran = <String>[];
    routines.stepRunner = (RoutineStep step) async {
      ran.add(step.action);
      return RoutineStepResult(true, step.action);
    };

    // Allowed routine is adopted, saved, replayed and runs its steps.
    await routines.adoptRemote(jsonEncode(base));
    expect(routines.routines.length, 1);
    final RoutineReply reply =
        await routines.runRoutine(routines.routines.single);
    expect(reply.ran, isTrue);
    expect(ran, <String>['app_open', 'leave']);
    await store.save();
    String saved = await File(path).readAsString();
    expect(saved.contains('routine-1'), isTrue);
    expect(saved.contains(_needle), isFalse);

    // A legacy routine with a URL in its id is cleaned on load and restart.
    final Map<String, dynamic> state =
        jsonDecode(await File(path).readAsString()) as Map<String, dynamic>;
    (state['agent'] as Map<String, dynamic>)['routines'] = <String>[
      jsonEncode(<String, dynamic>{
        ...base,
        'id': _marker,
      }),
    ];
    await File(path).writeAsString(jsonEncode(state));
    final NexusStore legacy = NexusStore(explicitPath: path);
    await legacy.load();
    final Routines legacyRoutines = Routines(store: legacy);
    await legacyRoutines.ensureLoaded();
    saved = await File(path).readAsString();
    expect(saved.contains(_needle), isFalse);
    expect(saved.contains(_secret), isFalse);
    expect(legacyRoutines.routines.length, 1);
    expect(legacyRoutines.routines.single.id.contains(_needle), isFalse);
  });
}
