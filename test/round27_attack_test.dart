// Round-twenty-seven attacks on anchor memory, identity writes and the
// restart/reply paths that broke paired presence after a PC restart.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/discovery.dart';
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/mesh/nearby.dart';
import 'package:nexus/core/pair_scope.dart';

class _FakeClipboard implements ClipboardBackend {
  @override
  Future<String?> readText() async => null;
  @override
  Future<void> writeText(String text) async {}
}

Future<bool> _waitFor(bool Function() test, Duration timeout) async {
  final DateTime end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    if (test()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 60));
  }
  return test();
}

MeshService _mesh(NexusStore store, String id, {String? fileRoot, Duration? nearbyWindow}) =>
    MeshService(
      identity: DeviceInfo(id: id, name: 'R27', platform: 'linux'),
      store: store,
      clipboard: _FakeClipboard(),
      fileRoot: fileRoot,
      onlineWindow: const Duration(seconds: 3),
      nearbyWindow: nearbyWindow ?? const Duration(seconds: 60),
      heartbeatInterval: const Duration(seconds: 1),
      connectTimeout: const Duration(milliseconds: 300),
    );

DiscoveredDevice _heard(
  String id,
  String address,
  DateTime at, {
  int port = 51820,
}) =>
    DiscoveredDevice(
      id: id,
      name: 'Peer',
      platform: 'android',
      address: address,
      port: port,
      lastSeen: at,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SecureSecrets.setStoreForTesting(MemorySecretStore()));

  test('anchors: stale/forged seed, duplicate anchor, hours away, port change and claim in use',
      () async {
    final Directory dir = await Directory.systemTemp.createTemp('nexus_r27_anchor');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final String path = '${dir.path}/state.json';
    final DateTime now = DateTime.now();
    await File(path).writeAsString(jsonEncode(<String, dynamic>{
      'neighbors': <Map<String, dynamic>>[
        // Duplicate saved rows for one id: the first saved address is the
        // anchor, the second one cannot also be an anchor.
        <String, dynamic>{
          'id': 'edge-id',
          'address': '10.1.1.1',
          'port': 51820,
          'name': 'Edge',
          'lastSeen': now.subtract(const Duration(hours: 5)).toIso8601String(),
        },
        <String, dynamic>{
          'id': 'edge-id',
          'address': '10.9.9.9',
          'port': 51820,
          'name': 'Forged',
          'lastSeen': now.toIso8601String(),
        },
        // Forged/garbage saved rows are ignored as anchors.
        <String, dynamic>{
          'id': 'bad id\n',
          'address': '10.7.7.7',
          'port': 51820,
        },
        <String, dynamic>{
          'id': 'null-id',
          'address': '10.6.6.6\u0000',
          'port': 51820,
        },
      ],
    }));
    final NexusStore store = NexusStore(explicitPath: path)..port = 53501;
    await store.load();
    final MeshService mesh = _mesh(store, 'r27-phone');
    await mesh.start();
    addTearDown(mesh.stop);

    // A stale saved row still seeds the anchor; returning hours later still
    // reclaims its row at once.
    mesh.debugDiscoveryHeard(_heard('edge-id', '10.1.1.1', now));
    expect(mesh.nearbyDevices.single.address, '10.1.1.1');
    // A different source using the same id cannot take the fresh row.
    mesh.debugDiscoveryHeard(
      _heard('edge-id', '10.2.2.2', now.add(const Duration(seconds: 1))),
    );
    expect(mesh.nearbyDevices.single.address, '10.1.1.1');
    // Port change on the anchor address is the same owner (claim stays).
    final DateTime portChange = now.add(const Duration(seconds: 3));
    mesh.debugDiscoveryHeard(
      _heard('edge-id', '10.1.1.1', portChange, port: 62000),
    );
    expect(mesh.nearbyDevices.single.port, 62000);
    // Wait out the window: a spoof takes the row; the anchor returns six
    // hours later and reclaims it immediately while the spoof is refreshing.
    final DateTime hours = portChange.add(const Duration(hours: 6));
    mesh.debugDiscoveryHeard(_heard('edge-id', '10.2.2.2', hours));
    expect(mesh.nearbyDevices.single.address, '10.2.2.2');
    mesh.debugDiscoveryHeard(
      _heard('edge-id', '10.2.2.2', hours.add(const Duration(seconds: 5))),
    );
    mesh.debugDiscoveryHeard(
      _heard('edge-id', '10.1.1.1', hours.add(const Duration(seconds: 6))),
    );
    expect(mesh.nearbyDevices.single.address, '10.1.1.1');
    // The duplicate saved address is not an anchor: while the real anchor is
    // fresh it cannot take the row.
    mesh.debugDiscoveryHeard(
      _heard('edge-id', '10.9.9.9', hours.add(const Duration(seconds: 7))),
    );
    expect(mesh.nearbyDevices.single.address, '10.1.1.1');

    // An anchor that never appears again does not keep a row alive: after the
    // nearby keep window it disappears; 520 new ids stay bounded below 256.
    final DateTime never = hours.add(const Duration(minutes: 20));
    mesh.debugDiscoveryHeard(_heard('never-id', '10.3.3.3', never));
    expect(mesh.nearbyDevices.any((d) => d.id == 'never-id'), isTrue);
    for (int i = 0; i < 600; i++) {
      mesh.debugDiscoveryHeard(
        _heard('fill-$i', '10.50.${i ~/ 250}.${i % 250 + 1}', never),
      );
    }
    expect(mesh.nearbyDevices.length, lessThanOrEqualTo(256));
    expect(
      mesh.nearbyDevices.any((d) => d.id == 'never-id'),
      isFalse,
      reason: 'an anchor that never returns must not keep its UI row alive',
    );

    // Forged saved rows with unsafe ids never become nearby rows.
    mesh.debugDiscoveryHeard(_heard('bad id\n', '10.7.7.7', never));
    expect(mesh.nearbyDevices.any((d) => d.id == 'bad id\n'), isFalse);
  });

  test('identity stays valid across every save path: setIdentity, later writes, secret scrub and reload',
      () async {
    const String mixed = 'AbCdEfGhIjKlMnOpQrStUvWxYz012345';
    final Directory dir = await Directory.systemTemp.createTemp('nexus_r27_id');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final String path = '${dir.path}/state.json';
    await File(path).writeAsString(jsonEncode(<String, dynamic>{
      'identity': <String, dynamic>{
        'id': mixed,
        'name': 'Phone',
        'platform': 'android',
      },
      'paired': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'peer-1',
          'name': 'PC',
          'platform': 'linux',
          'pairingSecret': 'LEGACY-CODE',
        },
      ],
      'settings': <String, dynamic>{'port': 53502},
    }));
    final NexusStore store = NexusStore(explicitPath: path);
    await store.load();
    expect(store.identity.id, mixed);

    // Null, newline, mixed-case-unsafe and trailing-space ids are refused.
    for (final String bad in <String>[
      'bad\u0000id',
      'bad\nid',
      'bad\tid',
      'bad id',
      'unknown',
      'bad#id',
      'a' * 129,
    ]) {
      store.setIdentity(DeviceInfo(id: bad, name: 'X', platform: 'android'));
      expect(store.identity.id, mixed, reason: 'setIdentity accepted $bad');
    }
    // A valid id with mixed case is kept exactly (no lower-case rewrite).
    final String otherMixed = 'ZzYyXxWwVvUuTtSsRrQqPpOoNnMmLlKk';
    store.setIdentity(DeviceInfo(id: otherMixed, name: 'Phone', platform: 'android'));
    store.setIdentity(DeviceInfo(id: mixed, name: 'Phone', platform: 'android'));
    expect(store.identity.id, mixed);

    // Later write after an external unsafe id repairs the saved file.
    Map<String, dynamic> raw =
        jsonDecode(await File(path).readAsString()) as Map<String, dynamic>;
    (raw['identity'] as Map<String, dynamic>)['id'] = 'bad\nid\u0000';
    await File(path).writeAsString(jsonEncode(raw));
    store.port = 53503;
    await store.save();
    raw = jsonDecode(await File(path).readAsString()) as Map<String, dynamic>;
    expect((raw['identity'] as Map<String, dynamic>)['id'], mixed);

    // Secret migration/scrub writes state too, and must keep the identity.
    await SecureSecrets.migratePeerPairingSecrets(store);
    await store.save();
    raw = jsonDecode(await File(path).readAsString()) as Map<String, dynamic>;
    expect((raw['identity'] as Map<String, dynamic>)['id'], mixed);
    expect(
      (raw['paired'] as List).single.containsKey('pairingSecret'),
      isFalse,
    );

    // Loading a file with a null/newline id drops it; a valid replacement
    // saves cleanly. Deleted state also accepts a fresh valid id.
    (raw['identity'] as Map<String, dynamic>)['id'] = 'bad\u0000\r\n';
    await File(path).writeAsString(jsonEncode(raw));
    final NexusStore broken = NexusStore(explicitPath: path);
    await broken.load();
    expect(isValidDeviceId(broken.identity.id), isFalse);
    final DeviceInfo fresh = DeviceInfo(
      id: generateDeviceId(),
      name: 'Phone',
      platform: 'android',
    );
    broken.setIdentity(fresh);
    await broken.save();
    raw = jsonDecode(await File(path).readAsString()) as Map<String, dynamic>;
    expect((raw['identity'] as Map<String, dynamic>)['id'], fresh.id);
    await File(path).delete();
    final NexusStore deleted = NexusStore(explicitPath: path);
    await deleted.load();
    expect(isValidDeviceId(deleted.identity.id), isFalse);
    deleted.setIdentity(fresh);
    await deleted.save();
    expect(await File(path).exists(), isTrue);
  });

  test('presence redials a stale cached socket and file replies return on the requesting connection',
      () async {
    final Directory dir = await Directory.systemTemp.createTemp('nexus_r27_presence');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });

    // 1. Silent peer: first connection is kept open and never answers. The
    // supervisor marks the link down; the retry must open a NEW connection
    // instead of writing again into the first cached socket.
    final ServerSocket silent =
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final List<Socket> held = <Socket>[];
    silent.listen(held.add);
    addTearDown(() async {
      for (final Socket s in held) {
        s.destroy();
      }
      await silent.close();
    });
    final NexusStore storeA = NexusStore(explicitPath: '${dir.path}/a.json');
    await storeA.load();
    storeA.port = 53510;
    storeA.pairingEnabled = true;
    storeA.upsertPaired(<String, dynamic>{
      'id': 'silent-peer',
      'name': 'Silent PC',
      'platform': 'linux',
      'address': '127.0.0.1',
      'addresses': <String>['127.0.0.1'],
      'port': silent.port,
      'pairingSecret': 'shared-secret',
    });
    await SecureSecrets.setPeerPairingSecret('silent-peer', 'shared-secret');
    await storeA.save();
    final MeshService meshA = _mesh(storeA, 'r27-phone',
        nearbyWindow: const Duration(milliseconds: 1));
    await meshA.start();
    addTearDown(meshA.stop);
    expect(
      await _waitFor(() => held.isNotEmpty, const Duration(seconds: 4)),
      isTrue,
      reason: 'supervisor must dial on start',
    );
    expect(
      await _waitFor(
        () => meshA.supervisor!.links.single.up == false,
        const Duration(seconds: 12),
      ),
      isTrue,
      reason: 'silent peer must be marked down',
    );
    expect(
      await _waitFor(() => held.length >= 2, const Duration(seconds: 20)),
      isTrue,
      reason: 'retry after down must open a fresh connection, not reuse the stale socket',
    );

    // 2. Real pair: both sides have outbound presence sockets; a file list
    // request from one side must get its reply on the requesting socket.
    final Directory rootA = Directory('${dir.path}/served-a')..createSync();
    final Directory rootB = Directory('${dir.path}/served-b')..createSync();
    File('${rootA.path}/from-a.txt').writeAsStringSync('a');
    File('${rootB.path}/from-b.txt').writeAsStringSync('b');
    final NexusStore pcStore = NexusStore(explicitPath: '${dir.path}/pc.json');
    final NexusStore phoneStore =
        NexusStore(explicitPath: '${dir.path}/phone.json');
    await pcStore.load();
    await phoneStore.load();
    pcStore.port = 53511;
    phoneStore.port = 53512;
    pcStore.pairingEnabled = true;
    phoneStore.pairingEnabled = true;
    pcStore.fileShare = true;
    phoneStore.fileShare = true;
    final MeshService pc = _mesh(pcStore, 'r27-pc', fileRoot: rootA.path);
    final MeshService phone =
        _mesh(phoneStore, 'r27-phone2', fileRoot: rootB.path);
    await pc.start();
    await phone.start();
    addTearDown(pc.stop);
    addTearDown(phone.stop);
    final session = pc.beginPairing();
    final result = await phone.pairWith(
      address: '127.0.0.1',
      port: pc.port,
      code: session.code,
    );
    expect(result.ok, isTrue, reason: result.error);
    await phone.setDeviceScopes('r27-pc', <PairScope>{PairScope.files}, freshYes: true);
    await pc.setDeviceScopes('r27-phone2', <PairScope>{PairScope.files}, freshYes: true);
    // Let presence run so both sides hold cached outbound sockets.
    await Future<void>.delayed(const Duration(seconds: 2));
    final peerPc = phone.pairedDevices.single;
    final peerPhone = pc.pairedDevices.single;
    final entriesA = await phone.listRemoteFiles(peerPc, '');
    expect(entriesA, isNotNull, reason: phone.lastFileError);
    expect(entriesA!.map((e) => e.name), contains('from-a.txt'));
    final entriesB = await pc.listRemoteFiles(peerPhone, '');
    expect(entriesB, isNotNull, reason: pc.lastFileError);
    expect(entriesB!.map((e) => e.name), contains('from-b.txt'));
  }, timeout: const Timeout(Duration(seconds: 90)));
}
