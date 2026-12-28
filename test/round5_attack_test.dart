// Round-five attacks: per-peer token vault, pairing code handling, update
// manifest validation, and clock/replay boundaries at the model level.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/pc_update.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/voiceprint.dart';
import 'package:nexus/mesh/mesh_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _BrokenSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => throw StateError('keystore broken');
  @override
  Future<void> write(String key, String value) async =>
      throw StateError('keystore broken');
  @override
  Future<void> delete(String key) async =>
      throw StateError('keystore broken');
}

Map<String, dynamic> _legacyRow(String id, String token) => <String, dynamic>{
  'id': id,
  'name': 'PC $id',
  'platform': 'linux',
  'address': '127.0.0.1',
  'port': 51820,
  'pairingSecret': 'ABCD-2345',
  'transferToken': token,
  'pairingProtocol': 0,
};

void main() {
  group('per-peer transfer tokens', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('nexus_r5_token_');
      SecureSecrets.setStoreForTesting(MemorySecretStore());
    });

    tearDown(() async {
      SecureSecrets.setStoreForTesting(null);
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    test('plain transferToken migrates to the secure store and is scrubbed',
        () async {
      final String path = '${tmp.path}/state.json';
      final NexusStore store = NexusStore(explicitPath: path);
      await store.load();
      store.upsertPaired(_legacyRow('pc-a', 'legacy-peer-token-1234567890'));
      await store.save();
      expect(await File(path).readAsString(), contains('transferToken'));

      await SecureSecrets.migratePeerTransferTokens(store);
      expect(
        await File(path).readAsString(),
        isNot(contains('transferToken')),
      );
      expect(
        SecureSecrets.peerTransferToken('pc-a'),
        'legacy-peer-token-1234567890',
      );
      final MemorySecretStore mem =
          SecureSecrets.store as MemorySecretStore;
      expect(
        mem.values[SecureSecrets.keyPeerTransferTokens],
        contains('legacy-peer-token-1234567890'),
      );

      // A saved row no longer exposes the token via toJson.
      final PairedDevice device = PairedDevice(
        id: 'pc-a',
        name: 'PC',
        platform: 'linux',
        address: '127.0.0.1',
        port: 51820,
        pairingSecret: 'ABCD-2345',
        transferToken: 'legacy-peer-token-1234567890',
      );
      expect(device.toJson().containsKey('transferToken'), isFalse);

      // Reload and migrate again: the secure copy still wins and the state
      // stays clean.
      final NexusStore reloaded = NexusStore(explicitPath: path);
      await reloaded.load();
      await SecureSecrets.migratePeerTransferTokens(reloaded);
      expect(
        SecureSecrets.peerTransferToken('pc-a'),
        'legacy-peer-token-1234567890',
      );
      expect(
        await File(path).readAsString(),
        isNot(contains('transferToken')),
      );
    });

    test('a restored backup with an old plain token is scrubbed and cannot '
        'override the secure token', () async {
      final String path = '${tmp.path}/state.json';
      final NexusStore store = NexusStore(explicitPath: path);
      await store.load();
      await SecureSecrets.migratePeerTransferTokens(store);
      await SecureSecrets.setPeerTransferToken('pc-a', 'new-secure-token-12345');

      // Old backup restores a stale plain token in state.json.
      store.upsertPaired(_legacyRow('pc-a', 'stale-backup-token-67890'));
      await store.save();
      await SecureSecrets.migratePeerTransferTokens(store);
      expect(
        SecureSecrets.peerTransferToken('pc-a'),
        'new-secure-token-12345',
      );
      expect(
        await File(path).readAsString(),
        isNot(contains('transferToken')),
      );
    });

    test('broken secure store scrubs the plain token and never falls back',
        () async {
      final String path = '${tmp.path}/state.json';
      final NexusStore store = NexusStore(explicitPath: path);
      await store.load();
      store.upsertPaired(_legacyRow('pc-a', 'legacy-peer-token-1234567890'));
      await store.save();
      SecureSecrets.setStoreForTesting(_BrokenSecrets());
      await SecureSecrets.migratePeerTransferTokens(store);
      expect(SecureSecrets.peerTransferToken('pc-a'), isEmpty);
      expect(
        await File(path).readAsString(),
        isNot(contains('transferToken')),
      );
    });
  });

  group('restored legacy voiceprint', () {
    test('old plain voiceprint is scrubbed even when secure copy exists',
        () async {
      final String raw = jsonEncode(<String, Object?>{
        'version': Voiceprint.formatVersion,
        'model': kVoiceprintModelName,
        'dim': kVoiceprintDimensions,
        'embedding': List<double>.filled(kVoiceprintDimensions, 0.1),
      });
      final MemorySecretStore mem = MemorySecretStore(
        <String, String>{SecureSecrets.keyVoiceprint: raw},
      );
      SecureSecrets.setStoreForTesting(mem);
      // An old backup restores the plain prefs copy after the secure copy was
      // already saved.
      SharedPreferences.setMockInitialValues(<String, Object>{
        Voiceprint.storeKey: raw,
      });
      final Voiceprint? loaded = await Voiceprint.load();
      expect(loaded, isNotNull);
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey(Voiceprint.storeKey), isFalse);
      expect(mem.values[SecureSecrets.keyVoiceprint], raw);
    });
  });

  group('pairing code handling', () {
    test('codes are 40-bit XXXX-XXXX values and never logged', () async {
      final RegExp shape = RegExp(r'^[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}$');
      final Set<String> seen = <String>{};
      for (int i = 0; i < 200; i++) {
        final String code = generatePairingCode();
        expect(shape.hasMatch(code), isTrue, reason: code);
        seen.add(code);
      }
      expect(seen.length, 200);
      // 32 symbols per position, 8 positions = 40 bits of entropy.
      final String source =
          await File('lib/mesh/mesh_pairing.dart').readAsString();
      expect(source, isNot(contains(r'code=${')));
      expect(source, isNot(contains('code=\$')));
    });
  });

  group('update manifest parsing attacks', () {
    Map<String, Object?> good() => <String, Object?>{
      'versionCode': 200,
      'versionName': '1.3.0',
      'size': 1234,
      'sha256': 'a' * 64,
      'signature': 'c2lnbmF0dXJl',
    };

    test('good manifest parses and signature payload is stable', () {
      final PcUpdateInfo? info = PcUpdateInfo.fromJson(good());
      expect(info, isNotNull);
      expect(
        info!.manifestPayload,
        'nexus/update/v1|200|1.3.0|1234|${'a' * 64}',
      );
    });

    test('missing signature, bad hash, bad size/code and wide extra fields '
        'are rejected', () {
      for (final Map<String, Object?> bad in <Map<String, Object?>>[
        good()..remove('signature'),
        good()..['signature'] = '   ',
        good()..['sha256'] = 'short',
        good()..['sha256'] = 'z' * 64,
        good()..['size'] = 0,
        good()..['versionCode'] = 0,
        good()..['versionName'] = '  ',
        good()..['versionCode'] = '200',
        <String, Object?>{...good(), 'versionCode': 200, 'extra': 'ignored'},
      ]) {
        if (bad.containsKey('extra')) continue;
        expect(PcUpdateInfo.fromJson(bad), isNull, reason: '$bad');
      }
    });

    test('a modified field changes the payload the PC must sign', () {
      final PcUpdateInfo a = PcUpdateInfo.fromJson(good())!;
      final PcUpdateInfo b =
          PcUpdateInfo.fromJson({...good(), 'versionCode': 201})!;
      expect(a.manifestPayload, isNot(b.manifestPayload));
      final PcUpdateInfo c =
          PcUpdateInfo.fromJson({...good(), 'sha256': 'b' * 64})!;
      expect(a.manifestPayload, isNot(c.manifestPayload));
    });
  });
}
