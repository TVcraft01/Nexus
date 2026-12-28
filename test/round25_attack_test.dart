// Round-twenty-five attacks on spelling-stable id checks, same-id conflicts,
// the per-source nearby cap (including restart) and the 64-entry seed trim.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/crypto.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SecureSecrets.setStoreForTesting(MemorySecretStore());

  test('id check is spelling-stable, saved id is not trimmed, and rotation changes keys',
      () async {
    const String mixed = 'AbCdEfGhIjKlMnOpQrStUvWxYz012345';
    expect(isValidDeviceId(mixed), isTrue);
    final DeviceInfo info = DeviceInfo(id: mixed, name: 'PC', platform: 'linux');
    expect(info.toJson()['id'], mixed);
    expect(info.toJson()['id'], isNot(mixed.toLowerCase()));
    // ASCII-only rules are unchanged by Unicode normalisation; no whitespace
    // or hidden bytes can survive a trim/normalise step into a valid id.
    for (final String bad in <String>[
      ' goodid ',
      'abc\t',
      ' abc',
      '\u00a0abc',
      '\u200babc',
      '\u0430bc',
      'abc#def',
    ]) {
      expect(isValidDeviceId(bad), isFalse);
    }

    final Directory dir = await Directory.systemTemp.createTemp('nexus_r25_id');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final String path = '${dir.path}/state.json';
    await File(path).writeAsString(jsonEncode(<String, dynamic>{
      'identity': <String, dynamic>{
        'id': ' goodid ',
        'name': 'Phone',
        'platform': 'linux',
      },
    }));
    final NexusStore store = NexusStore(explicitPath: path);
    await store.load();
    expect(isValidDeviceId(store.identity.id), isFalse,
        reason: 'a trimmed-valid id must not be accepted');
    expect(store.identity.id, 'unknown');

    // A saved id changed to unsafe while the app runs does not change the live
    // MeshService identity; a fresh store load drops it for regeneration.
    final NexusStore live = NexusStore(explicitPath: path);
    await live.load();
    final DeviceInfo original = DeviceInfo(
      id: generateDeviceId(),
      name: 'Live',
      platform: 'linux',
    );
    live.setIdentity(original);
    live.port = 53394;
    await live.save();
    final MeshService mesh = MeshService(
      identity: original,
      store: live,
      clipboard: _FakeClipboard(),
      heartbeatInterval: const Duration(seconds: 5),
      connectTimeout: const Duration(milliseconds: 300),
    );
    await mesh.start();
    addTearDown(() async {
      await mesh.stop();
    });
    final Map<String, dynamic> raw =
        jsonDecode(await File(path).readAsString()) as Map<String, dynamic>;
    (raw['identity'] as Map<String, dynamic>)['id'] = '\u200b' * 32;
    await File(path).writeAsString(jsonEncode(raw));
    expect(mesh.identity.id, original.id);
    final NexusStore reloaded = NexusStore(explicitPath: path);
    await reloaded.load();
    expect(isValidDeviceId(reloaded.identity.id), isFalse);

    // Rotating the device id changes the session key, so an old peer holding
    // the old id/key cannot decrypt with the new instance.
    const String secret = 'ABCD-2345';
    final String oldPc = 'oldpc000000000000000000000000001';
    final String newPc = 'newpc000000000000000000000000001';
    final String phone = 'phone000000000000000000000000001';
    final List<int> oldKey = await deriveSessionKey(
      pairingSecret: secret,
      myId: oldPc,
      peerId: phone,
    );
    final List<int> newKey = await deriveSessionKey(
      pairingSecret: secret,
      myId: newPc,
      peerId: phone,
    );
    expect(oldKey, isNot(equals(newKey)));
  });

  test('two sources with one valid id keep the first address and port changes work',
      () async {
    final Directory dir =
        await Directory.systemTemp.createTemp('nexus_r25_sameid');
    final NexusStore store = NexusStore(explicitPath: '${dir.path}/state.json')
      ..port = 53395;
    await store.load();
    await store.save();
    final MeshService mesh = MeshService(
      identity: DeviceInfo(id: 'r25-same', name: 'Same', platform: 'linux'),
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
      id: 'one-id',
      name: 'Real',
      platform: 'android',
      address: '10.9.9.9',
      port: 51820,
      lastSeen: base,
    ));
    for (int i = 0; i < 20; i++) {
      mesh.debugDiscoveryHeard(DiscoveredDevice(
        id: 'one-id',
        name: 'Spoof $i',
        platform: 'other',
        address: '10.0.0.${i + 1}',
        port: 60000 + i,
        lastSeen: base.add(const Duration(milliseconds: 100)),
      ));
    }
    DiscoveredDevice row =
        mesh.nearbyDevices.firstWhere((d) => d.id == 'one-id');
    expect(row.address, '10.9.9.9');
    expect(row.name, 'Real');
    expect(row.port, 51820);
    // Same source port change updates the row.
    mesh.debugDiscoveryHeard(DiscoveredDevice(
      id: 'one-id',
      name: 'Real',
      platform: 'android',
      address: '10.9.9.9',
      port: 61000,
      lastSeen: base.add(const Duration(seconds: 1)),
    ));
    row = mesh.nearbyDevices.firstWhere((d) => d.id == 'one-id');
    expect(row.port, 61000);
    // A real move to a new address is accepted once the old row is stale.
    mesh.debugDiscoveryHeard(DiscoveredDevice(
      id: 'one-id',
      name: 'Real',
      platform: 'android',
      address: '10.8.8.8',
      port: 62000,
      lastSeen: base.add(const Duration(seconds: 12)),
    ));
    row = mesh.nearbyDevices.firstWhere((d) => d.id == 'one-id');
    expect(row.address, '10.8.8.8');
    expect(row.port, 62000);
  });

  test('per-source cap 32 under many sources, cap restart and 64-address seed list',
      () async {
    final Directory dir = await Directory.systemTemp.createTemp('nexus_r25_cap');
    final String path = '${dir.path}/state.json';
    final List<Map<String, dynamic>> neighbors = <Map<String, dynamic>>[
      for (int i = 0; i < 100; i++)
        <String, dynamic>{
          'id': 'saved-$i',
          'address': '10.7.${i ~/ 256}.${i % 256}',
          'port': 51000 + i,
          'name': 'Saved $i',
          'lastSeen': DateTime.now().toIso8601String(),
        },
    ];
    await File(path).writeAsString(jsonEncode(<String, dynamic>{
      'neighbors': neighbors,
    }));
    final NexusStore store = NexusStore(explicitPath: path)..port = 53396;
    await store.load();
    expect(store.neighbors.length, 100);
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });

    // Repeated starts: the seeded known-address list never exceeds 64.
    for (int round = 0; round < 5; round++) {
      final MeshService mesh = MeshService(
        identity: DeviceInfo(id: 'r25-cap', name: 'Cap', platform: 'linux'),
        store: store,
        clipboard: _FakeClipboard(),
        heartbeatInterval: const Duration(seconds: 5),
        connectTimeout: const Duration(milliseconds: 300),
      );
      await mesh.start();
      expect(mesh.debugKnownAddressCount(), lessThanOrEqualTo(64),
          reason: 'seeded known list exceeded 64 on start $round');
      // Fill the known-address list to its cap with distinct peers, then
      // check it stays at 64 on later starts too.
      final DateTime fillBase = DateTime.now();
      for (int i = 0; i < 90; i++) {
        mesh.debugDiscoveryHeard(DiscoveredDevice(
          id: 'addr-fill-$i',
          name: 'Fill $i',
          platform: 'linux',
          address: '10.6.${i ~/ 256}.${i % 256}',
          port: 54000 + i,
          lastSeen: fillBase.add(Duration(milliseconds: i)),
        ));
      }
      expect(mesh.debugKnownAddressCount(), 64,
          reason: 'known list should be capped at 64 on start $round');
      // One source fills its own cap; the next id from it is ignored, while
      // an existing id can still change port.
      final DateTime base = DateTime.now();
      for (int i = 0; i < 50; i++) {
        mesh.debugDiscoveryHeard(DiscoveredDevice(
          id: 'cap-src-$i',
          name: 'Cap $i',
          platform: 'linux',
          address: '10.0.0.5',
          port: 52000 + i,
          lastSeen: base.add(Duration(milliseconds: i)),
        ));
      }
      expect(
        mesh.nearbyDevices.where((d) => d.address == '10.0.0.5').length,
        32,
      );
      mesh.debugDiscoveryHeard(DiscoveredDevice(
        id: 'cap-src-0',
        name: 'Cap 0',
        platform: 'linux',
        address: '10.0.0.5',
        port: 60000,
        lastSeen: base.add(const Duration(seconds: 2)),
      ));
      expect(
        mesh.nearbyDevices.firstWhere((d) => d.id == 'cap-src-0').port,
        60000,
      );
      await mesh.stop();
      // Restart: in-memory cap rows are gone and the cap applies fresh.
      final MeshService again = MeshService(
        identity: DeviceInfo(id: 'r25-cap', name: 'Cap', platform: 'linux'),
        store: store,
        clipboard: _FakeClipboard(),
        heartbeatInterval: const Duration(seconds: 5),
        connectTimeout: const Duration(milliseconds: 300),
      );
      await again.start();
      expect(
        again.nearbyDevices.where((d) => d.address == '10.0.0.5'),
        isEmpty,
      );
      // Many sources each under the 32 cap: total stays <=256 and every
      // source stays within its cap.
      final DateTime base2 = DateTime.now();
      for (int src = 0; src < 20; src++) {
        for (int i = 0; i < 30; i++) {
          again.debugDiscoveryHeard(DiscoveredDevice(
            id: 'many-$src-$i',
            name: 'Many $src-$i',
            platform: 'linux',
            address: '10.1.0.${src + 1}',
            port: 53000 + i,
            lastSeen: base2.add(Duration(milliseconds: src * 100 + i)),
          ));
        }
      }
      expect(again.debugNearbyCount(), lessThanOrEqualTo(256));
      final Map<String, int> perSource = <String, int>{};
      for (final DiscoveredDevice d in again.nearbyDevices) {
        perSource[d.address] = (perSource[d.address] ?? 0) + 1;
      }
      for (final MapEntry<String, int> e in perSource.entries) {
        expect(e.value, lessThanOrEqualTo(32),
            reason: 'source ${e.key} exceeded its cap');
      }
      expect(again.debugKnownAddressCount(), lessThanOrEqualTo(64));
      await again.stop();
    }
  });

  test('deleted or corrupt state file still regenerates a valid id and discovers',
      () async {
    final Directory dir =
        await Directory.systemTemp.createTemp('nexus_r25_state');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final String path = '${dir.path}/state.json';
    for (final bool corrupt in <bool>[false, true]) {
      if (corrupt) {
        await File(path).writeAsString('{not valid json');
      } else {
        if (await File(path).exists()) await File(path).delete();
      }
      final NexusStore store = NexusStore(explicitPath: path)
        ..port = corrupt ? 53398 : 53397;
      await store.load();
      expect(isValidDeviceId(store.identity.id), isFalse);
      final DeviceInfo fresh = DeviceInfo(
        id: generateDeviceId(),
        name: 'Phone',
        platform: 'linux',
      );
      expect(isValidDeviceId(fresh.id), isTrue);
      store.setIdentity(fresh);
      await store.save();
      final MeshService mesh = MeshService(
        identity: fresh,
        store: store,
        clipboard: _FakeClipboard(),
        heartbeatInterval: const Duration(seconds: 5),
        connectTimeout: const Duration(milliseconds: 300),
      );
      await mesh.start();
      expect(mesh.identity.id, fresh.id);
      mesh.debugDiscoveryHeard(DiscoveredDevice(
        id: 'r25-peer-${corrupt ? 'c' : 'd'}',
        name: 'Peer',
        platform: 'android',
        address: '10.5.5.5',
        port: 51820,
        lastSeen: DateTime.now(),
      ));
      expect(
        mesh.nearbyDevices.any((d) => d.id == 'r25-peer-${corrupt ? 'c' : 'd'}'),
        isTrue,
      );
      await mesh.stop();
    }
  });
}
