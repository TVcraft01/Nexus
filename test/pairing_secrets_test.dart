// Fix 3: pairing secrets live in the platform secret store, and move there.
//
// A token in SharedPreferences is a token in Android's cloud backup. The move
// only works for people already paired if the first read migrates the old
// value, which is what most of this file pins.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/pair_invite.dart';
import 'package:nexus/core/pair_token.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late MemorySecretStore secrets;

  setUp(() {
    secrets = MemorySecretStore();
    debugSecretStore = secrets;
    PairToken.debugReset();
  });

  tearDown(() {
    PairToken.debugReset();
    debugSecretStore = null;
  });

  group('the transfer token', () {
    test('is written to the secret store, not to preferences', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final String token = await PairToken.current();

      expect(secrets.values[kPairTokenKey], token);
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kLegacyPairTokenPrefsKey), isNull);
      // Nothing under the old key anywhere in the preference file.
      expect(
        prefs.getKeys().where((String k) => k.contains('pair_transfer')),
        isEmpty,
      );
    });

    test('an existing preference token is migrated, not replaced', () async {
      const String legacy = 'legacy-token-0123456789abcdef';
      SharedPreferences.setMockInitialValues(<String, Object>{
        kLegacyPairTokenPrefsKey: legacy,
      });
      PairToken.debugReset();

      expect(await PairToken.current(), legacy,
          reason: 'a new token here would break every pairing made yesterday');
      expect(secrets.values[kPairTokenKey], legacy);
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey(kLegacyPairTokenPrefsKey), isFalse,
          reason: 'the plaintext copy must not outlive the move');
    });

    test('a second launch reads the secure copy and not the preference',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final String token = await PairToken.current();

      PairToken.debugReset();
      // A stale preference from an older build must never win over the store.
      SharedPreferences.setMockInitialValues(<String, Object>{
        kLegacyPairTokenPrefsKey: 'stale-preference-token-012345',
      });
      expect(await PairToken.current(), token);
    });
  });

  group('the paired list', () {
    PairedDevice row({required String code}) => PairedDevice(
      id: 'peer-000000000000000000000001',
      name: 'Kitchen tablet',
      publicKey: 'peer-key',
      addresses: const <String>['192.168.1.44'],
      port: 51821,
      code: code,
    );

    test('migrates peer tokens off the preference file', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        SharedPrefsPairedDevicesStore.key: jsonEncode(<Object>[
          row(code: 'PEER-TOKEN-0123456789abcdef').toJson(),
        ]),
      });

      final SecurePairedDevicesStore store = SecurePairedDevicesStore(
        secrets: secrets,
      );
      final List<PairedDevice>? devices = await store.read();

      expect(devices, hasLength(1));
      expect(devices!.single.code, 'PEER-TOKEN-0123456789abcdef');
      // The peer's token is in the secret store, and no longer in preferences.
      expect(
        secrets.values[SecurePairedDevicesStore.key],
        contains('PEER-TOKEN-0123456789abcdef'),
      );
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey(SharedPrefsPairedDevicesStore.key), isFalse);
    });

    test('a second read sees the secure copy and leaves the migration alone',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final SecurePairedDevicesStore store = SecurePairedDevicesStore(
        secrets: secrets,
      );
      await store.write(<PairedDevice>[row(code: 'TOKEN-A-0123456789abcdef')]);

      final List<PairedDevice>? back = await store.read();
      expect(back!.single.code, 'TOKEN-A-0123456789abcdef');
    });

    test('the app-wide list writes to the secret store', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final PairedDevices paired = PairedDevices(
        store: SecurePairedDevicesStore(secrets: secrets),
        seed: const <PairedDevice>[],
      );
      paired.add(
        const PairInviteStub(
          deviceId: 'peer-000000000000000000000001',
          deviceName: 'Kitchen tablet',
          code: 'PEER-TOKEN-0123456789abcdef',
        ).invite,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(
        secrets.values[SecurePairedDevicesStore.key],
        contains('PEER-TOKEN-0123456789abcdef'),
      );
    });
  });
}

/// A minimal invite with a peer token, built through the real constructor.
class PairInviteStub {
  const PairInviteStub({
    required this.deviceId,
    required this.deviceName,
    required this.code,
  });

  final String deviceId;
  final String deviceName;
  final String code;

  PairInvite get invite => PairInvite(
    deviceName: deviceName,
    deviceId: deviceId,
    publicKey: 'peer-key',
    code: code,
    port: 51821,
  );
}
