// Round-twenty-six attacks on the 10 s same-id conflict window, raw saved-id
// validation and later state writes, and discovery after a bad state file.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/discovery.dart';
import 'package:nexus/mesh/mesh_service.dart';

class _FakeClipboard implements ClipboardBackend {
  @override
  Future<String?> readText() async => null;
  @override
  Future<void> writeText(String text) async {}
}

MeshService _mesh(NexusStore store, String id) => MeshService(
      identity: DeviceInfo(id: id, name: 'R26', platform: 'linux'),
      store: store,
      clipboard: _FakeClipboard(),
      heartbeatInterval: const Duration(seconds: 5),
      connectTimeout: const Duration(milliseconds: 300),
    );

DiscoveredDevice _heard(
  String id,
  String name,
  String address,
  DateTime at, {
  int port = 51820,
}) =>
    DiscoveredDevice(
      id: id,
      name: name,
      platform: 'android',
      address: address,
      port: port,
      lastSeen: at,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SecureSecrets.setStoreForTesting(MemorySecretStore());

  test('conflict window: wait-out takeover, anchor return, three sources and restart',
      () async {
    final Directory dir =
        await Directory.systemTemp.createTemp('nexus_r26_conflict');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final String path = '${dir.path}/state.json';
    final DateTime now = DateTime.now();
    await File(path).writeAsString(jsonEncode(<String, dynamic>{
      'neighbors': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'owner-id',
          'address': '10.9.9.9',
          'port': 51820,
          'name': 'Real',
          'lastSeen': now.toIso8601String(),
        },
      ],
    }));
    final NexusStore store = NexusStore(explicitPath: path)..port = 53401;
    await store.load();
    final MeshService mesh = _mesh(store, 'r26-phone');
    await mesh.start();
    addTearDown(mesh.stop);

    // Fast and slow flips while the owner is fresh do not flap the row.
    mesh.debugDiscoveryHeard(
      _heard('owner-id', 'Real', '10.9.9.9', now),
    );
    for (final int sec in <int>[1, 3, 9]) {
      mesh.debugDiscoveryHeard(
        _heard('owner-id', 'Spoof', '10.0.0.1', now.add(Duration(seconds: sec))),
      );
      expect(
        mesh.nearbyDevices.firstWhere((d) => d.id == 'owner-id').address,
        '10.9.9.9',
      );
    }
    // Exactly at 10 s the conflicting source is still blocked.
    mesh.debugDiscoveryHeard(
      _heard('owner-id', 'Spoof', '10.0.0.1', now.add(const Duration(seconds: 10))),
    );
    expect(
      mesh.nearbyDevices.firstWhere((d) => d.id == 'owner-id').address,
      '10.9.9.9',
    );

    // A source that waits out the window takes the row.
    final DateTime take = now.add(const Duration(seconds: 12));
    mesh.debugDiscoveryHeard(
      _heard('owner-id', 'Spoof', '10.0.0.1', take),
    );
    expect(
      mesh.nearbyDevices.firstWhere((d) => d.id == 'owner-id').address,
      '10.0.0.1',
    );
    // The spoofer refreshes every 5 s; without the anchor fix this locked the
    // real owner out forever. The owner returns from its original address and
    // takes the row back at once, even inside the 10 s window.
    mesh.debugDiscoveryHeard(
      _heard('owner-id', 'Spoof', '10.0.0.1', take.add(const Duration(seconds: 5))),
    );
    mesh.debugDiscoveryHeard(
      _heard('owner-id', 'Real', '10.9.9.9', take.add(const Duration(seconds: 6))),
    );
    expect(
      mesh.nearbyDevices.firstWhere((d) => d.id == 'owner-id').address,
      '10.9.9.9',
    );
    // Two other sources are blocked while the real owner is fresh.
    for (final String spoof in <String>['10.0.0.1', '10.0.0.2']) {
      mesh.debugDiscoveryHeard(
        _heard(
          'owner-id',
          'Spoof',
          spoof,
          take.add(const Duration(seconds: 7)),
        ),
      );
      expect(
        mesh.nearbyDevices.firstWhere((d) => d.id == 'owner-id').address,
        '10.9.9.9',
      );
    }
    // A real move to a new address is blocked inside the window and wins once
    // the old row is stale.
    final DateTime move = take.add(const Duration(seconds: 10));
    mesh.debugDiscoveryHeard(
      _heard('owner-id', 'Real', '10.8.8.8', move, port: 61000),
    );
    expect(
      mesh.nearbyDevices.firstWhere((d) => d.id == 'owner-id').address,
      '10.9.9.9',
    );
    mesh.debugDiscoveryHeard(
      _heard('owner-id', 'Real', '10.8.8.8', move.add(const Duration(seconds: 11)), port: 61000),
    );
    expect(
      mesh.nearbyDevices.firstWhere((d) => d.id == 'owner-id').address,
      '10.8.8.8',
    );

    // Restart: the saved neighbour address is the anchor. An attacker that
    // announces first after restart cannot lock the real owner out.
    await mesh.stop();
    final MeshService restarted = _mesh(store, 'r26-phone');
    await restarted.start();
    addTearDown(restarted.stop);
    final DateTime restart = DateTime.now();
    restarted.debugDiscoveryHeard(
      _heard('owner-id', 'Spoof', '10.0.0.3', restart),
    );
    expect(
      restarted.nearbyDevices.firstWhere((d) => d.id == 'owner-id').address,
      '10.0.0.3',
    );
    restarted.debugDiscoveryHeard(
      _heard('owner-id', 'Real', '10.8.8.8', restart.add(const Duration(seconds: 1))),
    );
    expect(
      restarted.nearbyDevices.firstWhere((d) => d.id == 'owner-id').address,
      '10.8.8.8',
    );
  });

  test('raw saved ids reject whitespace, controls, nulls and normalisation tricks; later writes stay valid',
      () async {
    for (final String bad in <String>[
      ' abc',
      'abc ',
      'abc\t',
      'abc\n',
      'abc\r\n',
      'abc\u0000',
      'abc#def',
      'unknown',
      '\u00a0abc',
      '\u200babc',
      '\u202eabc',
      '\u0430bc',
      'e\u0301abc',
      'a' * 129,
    ]) {
      expect(isValidDeviceId(bad), isFalse, reason: 'accepted unsafe id $bad');
    }
    const String mixed = 'AbCdEfGhIjKlMnOpQrStUvWxYz012345';
    expect(isValidDeviceId(mixed), isTrue);
    expect(isValidDeviceId('a' * 128), isTrue);

    final Directory dir = await Directory.systemTemp.createTemp('nexus_r26_id');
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
    }));
    final NexusStore store = NexusStore(explicitPath: path)..port = 53402;
    await store.load();
    expect(store.identity.id, mixed);
    // An unsafe id handed to setIdentity after a valid one is refused; a later
    // save keeps the exact saved spelling.
    store.setIdentity(
      DeviceInfo(id: 'bad\tid\n', name: 'Bad', platform: 'android'),
    );
    expect(store.identity.id, mixed);
    await store.save();
    Map<String, dynamic> raw =
        jsonDecode(await File(path).readAsString()) as Map<String, dynamic>;
    expect((raw['identity'] as Map<String, dynamic>)['id'], mixed);

    // An external write puts an unsafe id in the file while the app runs; a
    // later save from the valid in-memory identity repairs the file.
    (raw['identity'] as Map<String, dynamic>)['id'] = ' bad\u0000';
    await File(path).writeAsString(jsonEncode(raw));
    store.port = 53403;
    await store.save();
    raw = jsonDecode(await File(path).readAsString()) as Map<String, dynamic>;
    expect((raw['identity'] as Map<String, dynamic>)['id'], mixed);

    // Loading a file whose saved id is unsafe drops it for regeneration.
    (raw['identity'] as Map<String, dynamic>)['id'] = 'bad\r\n';
    await File(path).writeAsString(jsonEncode(raw));
    final NexusStore bad = NexusStore(explicitPath: path);
    await bad.load();
    expect(isValidDeviceId(bad.identity.id), isFalse);
    final DeviceInfo fresh = DeviceInfo(
      id: generateDeviceId(),
      name: 'Phone',
      platform: 'android',
    );
    bad.setIdentity(fresh);
    await bad.save();
    raw = jsonDecode(await File(path).readAsString()) as Map<String, dynamic>;
    expect((raw['identity'] as Map<String, dynamic>)['id'], fresh.id);
    // Deleted state also loads empty and accepts a fresh valid id.
    await File(path).delete();
    final NexusStore deleted = NexusStore(explicitPath: path);
    await deleted.load();
    expect(isValidDeviceId(deleted.identity.id), isFalse);
    deleted.setIdentity(fresh);
    await deleted.save();
    expect(await File(path).exists(), isTrue);
  });

  test('normal discovery works after deleted or corrupt state and on a fresh id',
      () async {
    final Directory dir =
        await Directory.systemTemp.createTemp('nexus_r26_state');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final String path = '${dir.path}/state.json';
    for (final bool corrupt in <bool>[false, true]) {
      if (corrupt) {
        await File(path).writeAsString('{corrupt');
      } else if (await File(path).exists()) {
        await File(path).delete();
      }
      final NexusStore store = NexusStore(explicitPath: path)
        ..port = corrupt ? 53404 : 53405;
      await store.load();
      final DeviceInfo fresh = DeviceInfo(
        id: generateDeviceId(),
        name: 'After state loss',
        platform: 'linux',
      );
      store.setIdentity(fresh);
      await store.save();
      final MeshService mesh = _mesh(store, fresh.id);
      await mesh.start();
      addTearDown(mesh.stop);
      mesh.debugDiscoveryHeard(
        _heard(
          'r26-peer-${corrupt ? 'c' : 'd'}',
          'Peer',
          '10.5.5.5',
          DateTime.now(),
        ),
      );
      expect(
        mesh.nearbyDevices.any((d) => d.id == 'r26-peer-${corrupt ? 'c' : 'd'}'),
        isTrue,
      );
      await mesh.stop();
    }
  });
}
