// The bridge token moves from plain state.json into secure storage and the
// plain key is removed from disk only after the secure write reads back.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';

void main() {
  late Directory tmp;
  late MemorySecretStore secrets;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('nexus_secure_secrets_');
    secrets = MemorySecretStore();
    SecureSecrets.setStoreForTesting(secrets);
  });

  tearDown(() async {
    SecureSecrets.setStoreForTesting(null);
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('legacy bridge token migrates to secure storage and leaves state.json',
      () async {
    final String path = '${tmp.path}/state.json';
    final NexusStore first = NexusStore(explicitPath: path)
      ..bridgeToken = 'legacy-bridge-token-1234567890abcdef';
    await first.save();

    final NexusStore second = NexusStore(explicitPath: path);
    await second.load();
    final String token = await SecureSecrets.bridgeToken(
      second,
      () => 'fresh-token-should-not-be-used',
    );

    expect(token, 'legacy-bridge-token-1234567890abcdef');
    expect(
      secrets.values[SecureSecrets.keyBridgeToken],
      'legacy-bridge-token-1234567890abcdef',
    );
    expect(second.bridgeToken, isEmpty);

    final String onDisk = await File(path).readAsString();
    expect(onDisk, isNot(contains('bridgeToken')));
    expect(onDisk, isNot(contains('legacy-bridge-token')));

    // A restart reads the secure token and never generates a new one.
    final NexusStore third = NexusStore(explicitPath: path);
    await third.load();
    expect(
      await SecureSecrets.bridgeToken(third, () => 'fresh-token-2'),
      'legacy-bridge-token-1234567890abcdef',
    );
  });

  test('a fresh install creates a secure bridge token, not a plain one',
      () async {
    final String path = '${tmp.path}/state.json';
    final NexusStore store = NexusStore(explicitPath: path);
    await store.load();
    final String token = await SecureSecrets.bridgeToken(
      store,
      () => 'generated-bridge-token',
    );
    expect(token, 'generated-bridge-token');
    expect(secrets.values[SecureSecrets.keyBridgeToken], token);
    await store.save();
    final String onDisk = await File(path).readAsString();
    expect(onDisk, isNot(contains('bridgeToken')));
    expect(onDisk, isNot(contains('generated-bridge-token')));
  });
}
