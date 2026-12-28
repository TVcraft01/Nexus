// Round 66 Job 3: the non-loopback proof guard on paired route updates.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/mesh_service.dart';

void main() {
  SecureSecrets.setStoreForTesting(MemorySecretStore());
  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('nexus_r66_guard_');
  });
  tearDown(() async {
    try {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<MeshService> serviceWithPeer(String name) async {
    final NexusStore store = NexusStore(explicitPath: '${tmp.path}/$name.json');
    await store.save();
    store.upsertPaired(<String, dynamic>{
      'id': 'device-b',
      'name': 'Phone',
      'public_key': 'pk-test',
      'platform': 'android',
      'address': '192.0.2.10',
      'addresses': <String>['192.0.2.10'],
      'port': 50000,
    });
    await store.save();
    return MeshService(
      identity: DeviceInfo(id: 'device-a', name: 'PC', platform: 'linux'),
      store: store,
    );
  }

  test('loopback spellings are all recognised as loopback', () async {
    final MeshService m = await serviceWithPeer('classes');
    for (final String a in <String>[
      '127.0.0.1',
      '127.0.0.2',
      '127.1.2.3',
      '127.255.255.255',
      '::1',
      '0:0:0:0:0:0:0:1',
      '::ffff:127.0.0.1',
      '::ffff:127.10.20.30',
      '::ffff:7f00:1',
      'localhost',
      'LOCALHOST',
      'x.localhost',
    ]) {
      expect(m.isLoopbackAddressForTesting(a), isTrue, reason: a);
    }
    for (final String a in <String>['192.0.2.10', '10.0.0.1', '100.64.0.1', '2001:db8::1']) {
      expect(m.isLoopbackAddressForTesting(a), isFalse, reason: a);
    }
  });

  test('loopback, IPv4-mapped and link-local addresses cannot move a paired route', () async {
    final List<String> attacks = <String>[
      '127.0.0.1',
      '127.0.0.2',
      '127.255.255.255',
      '::1',
      '0:0:0:0:0:0:0:1',
      '::ffff:127.0.0.1',
      '::ffff:7f00:1',
      '169.254.1.1',
      '169.254.169.254',
      'fe80::1',
      'fe80::1%eth0',
      '::ffff:169.254.1.1',
      '0.0.0.0',
      '::',
      '224.0.0.1',
      'ff02::1',
      'localhost',
    ];
    for (int i = 0; i < attacks.length; i++) {
      final MeshService m = await serviceWithPeer('attack_$i');
      final String address = attacks[i];
      expect(m.isLocalProofAddressForTesting(address), isTrue, reason: address);
      await m.learnAddressForTesting('device-b', address, 51111, trusted: true);
      expect(m.pairedDevices.single.id, 'device-b');
      expect(m.pairedDevices.single.address, '192.0.2.10',
          reason: '$address must not become the route address');
      expect(m.pairedDevices.single.addresses.first, '192.0.2.10',
          reason: '$address must not be added as a route candidate');
      expect(m.pairedDevices.single.port, 50000,
          reason: '$address must not move the route port');
    }
  });

  test('a real LAN, Tailscale or public address still updates the paired route', () async {
    for (final String address in <String>['192.0.2.20', '100.64.0.7', '2001:db8::7']) {
      final MeshService m = await serviceWithPeer('legit_${address.hashCode}');
      expect(m.isLocalProofAddressForTesting(address), isFalse, reason: address);
      await m.learnAddressForTesting('device-b', address, 52222, trusted: true);
      expect(m.pairedDevices.single.address, address);
      expect(m.pairedDevices.single.addresses.first, address);
      expect(m.pairedDevices.single.port, 52222);
    }
  });
}
