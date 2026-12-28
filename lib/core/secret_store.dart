// Secrets that must not sit in plain JSON or SharedPreferences.
//
// Android backs this with Keystore-encrypted preferences in the shared `nexus`
// namespace (the same namespace the offline-pairing seed already uses). The
// plain legacy copies are migrated once: a value is written to the secure store
// and read back before the old copy is deleted.
library;

import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'store.dart';

/// A tiny string key/value secret store, injectable for tests.
abstract class SecretStore {
  Future<String?> read(String key);

  Future<void> write(String key, String value);

  Future<void> delete(String key);
}

/// In-memory store for unit tests. Never used in production.
class MemorySecretStore implements SecretStore {
  MemorySecretStore([Map<String, String>? initial])
    : values = <String, String>{...?initial};

  final Map<String, String> values;

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

/// The platform secret store: Android Keystore, Keychain, libsecret, etc.
class PlatformSecretStore implements SecretStore {
  static const String storageNamespace = 'nexus';

  final FlutterSecureStorage _storage;

  PlatformSecretStore([FlutterSecureStorage? storage])
    : _storage =
          storage ??
          FlutterSecureStorage(
            aOptions: const AndroidOptions(storageNamespace: storageNamespace),
          );

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// App-wide secret storage and the one-time migration from the old plain files.
class SecureSecrets {
  SecureSecrets._();

  static const String _prefix = 'nexus.secret.v1.';
  static const String keyPairToken = '${_prefix}pair_transfer_token';
  static const String keyBridgeToken = '${_prefix}bridge_token';
  static const String keyVoiceprint = '${_prefix}voiceprint';
  static const String keyPeerTransferTokens = '${_prefix}peer_transfer_tokens';
  static const String keyPeerPairingSecrets = '${_prefix}peer_pairing_secrets';

  static SecretStore _store = PlatformSecretStore();

  /// Per-peer transfer tokens, loaded from the secure store once at startup.
  /// They are never read back from state.json after startup migration.
  static Map<String, String> _peerTokens = <String, String>{};

  /// Per-peer pairing secrets, moved out of plain state.json. Read only from
  /// here after startup migration; there is no plain JSON fallback.
  static Map<String, String> _peerPairingSecrets = <String, String>{};

  static SecretStore get store => _store;

  /// Tests use [MemorySecretStore] here so no platform plugin is needed.
  @visibleForTesting
  static void setStoreForTesting(SecretStore? store) {
    _store = store ?? PlatformSecretStore();
    _peerTokens = <String, String>{};
    _peerPairingSecrets = <String, String>{};
  }

  /// Removes every secret this app owns: keys, tokens, voiceprint and
  /// paired-peer secrets. Used by the full uninstall/erase path so no key
  /// stays behind in the platform store.
  static Future<void> eraseAll() async {
    for (final String key in const <String>[
      keyPairToken,
      keyBridgeToken,
      keyVoiceprint,
      keyPeerTransferTokens,
      keyPeerPairingSecrets,
    ]) {
      try {
        await _store.delete(key);
      } catch (_) {}
    }
    _peerTokens = <String, String>{};
    _peerPairingSecrets = <String, String>{};
  }

  @visibleForTesting
  static void resetPeerTokensForTesting() {
    _peerTokens = <String, String>{};
    _peerPairingSecrets = <String, String>{};
  }

  /// The secure copy of [peerId]'s transfer token, or empty when absent.
  /// There is deliberately no plain JSON fallback here.
  static String peerTransferToken(String peerId) =>
      _peerTokens[peerId.trim()] ?? '';

  /// The secure copy of [peerId]'s pairing secret, or empty when absent.
  /// There is deliberately no plain state.json fallback here.
  static String peerPairingSecret(String peerId) =>
      _peerPairingSecrets[peerId.trim()] ?? '';

  static bool _sameTokenMap(Map<String, String> a, Map<String, String> b) {
    if (a.length != b.length) return false;
    for (final MapEntry<String, String> e in a.entries) {
      if (b[e.key] != e.value) return false;
    }
    return true;
  }

  /// Moves every plain `paired[].transferToken` from state.json into the
  /// Keystore-backed map, then removes all plain copies. A secure failure
  /// clears the plain copies and leaves tokens unavailable rather than
  /// falling back to JSON. Runs on every launch so a restored old backup is
  /// cleaned again too.
  static Future<void> migratePeerTransferTokens(NexusStore store) async {
    Map<String, String> secure = <String, String>{};
    bool secureOk = true;
    try {
      final String? raw = await _store.read(keyPeerTransferTokens);
      if (raw != null && raw.trim().isNotEmpty) {
        final Object? decoded = jsonDecode(raw);
        if (decoded is Map) {
          for (final MapEntry<Object?, Object?> e in decoded.entries) {
            if (e.key is String &&
                e.value is String &&
                (e.value as String).trim().isNotEmpty) {
              secure[e.key as String] = (e.value as String).trim();
            }
          }
        } else {
          secureOk = false;
        }
      }
    } catch (error) {
      secureOk = false;
      debugPrint(
        'NEXUS secrets: peer token store unavailable (${error.runtimeType})',
      );
    }

    final Map<String, String> merged = Map<String, String>.of(secure);
    bool hadLegacy = false;
    for (final Map<String, dynamic> row in store.pairedDevices) {
      final Object? id = row['id'];
      final Object? legacy = row['transferToken'];
      if (legacy is String && legacy.trim().isNotEmpty) {
        hadLegacy = true;
        final String key = id is String ? id.trim() : '';
        // The secure copy wins if an old backup carries a stale plain token.
        if (key.isNotEmpty && !merged.containsKey(key)) {
          merged[key] = legacy.trim();
        }
      }
    }

    if (secureOk && !_sameTokenMap(merged, secure)) {
      try {
        await writeVerified(keyPeerTransferTokens, jsonEncode(merged));
      } catch (error) {
        secureOk = false;
        debugPrint(
          'NEXUS secrets: could not move peer transfer tokens '
          '(${error.runtimeType})',
        );
      }
    }
    _peerTokens = secureOk ? merged : <String, String>{};

    if (hadLegacy) {
      store.scrubPairedTransferTokens();
      try {
        await store.save();
      } catch (error) {
        debugPrint(
          'NEXUS secrets: could not save state after clearing peer tokens '
          '(${error.runtimeType})',
        );
      }
    }
  }

  /// Stores or clears one peer's transfer token in the secure map. If the
  /// secure write fails the in-memory copy is dropped too: no plain fallback.
  static Future<void> setPeerTransferToken(
    String peerId,
    String token,
  ) async {
    final String id = peerId.trim();
    if (id.isEmpty) return;
    final Map<String, String> next = Map<String, String>.of(_peerTokens);
    final String clean = token.trim();
    if (clean.isEmpty) {
      next.remove(id);
    } else {
      next[id] = clean;
    }
    try {
      await writeVerified(keyPeerTransferTokens, jsonEncode(next));
      _peerTokens = next;
    } catch (error) {
      debugPrint(
        'NEXUS secrets: could not store peer transfer token '
        '(${error.runtimeType})',
      );
      _peerTokens.remove(id);
    }
  }

  static Future<void> removePeerTransferToken(String peerId) async {
    await setPeerTransferToken(peerId, '');
  }

  /// Moves every remaining plain `paired[].pairingSecret` from state.json into
  /// the Keystore-backed map, then removes all plain copies. If secure storage
  /// is unavailable the plain copies are still scrubbed and none are read as a
  /// fallback. Runs on every launch so a restored old backup is cleaned too.
  static Future<void> migratePeerPairingSecrets(NexusStore store) async {
    Map<String, String> secure = <String, String>{};
    bool secureOk = true;
    try {
      final String? raw = await _store.read(keyPeerPairingSecrets);
      if (raw != null && raw.trim().isNotEmpty) {
        final Object? decoded = jsonDecode(raw);
        if (decoded is Map) {
          for (final MapEntry<Object?, Object?> e in decoded.entries) {
            if (e.key is String &&
                e.value is String &&
                (e.value as String).trim().isNotEmpty) {
              secure[e.key as String] = (e.value as String).trim();
            }
          }
        } else {
          secureOk = false;
        }
      }
    } catch (error) {
      secureOk = false;
      debugPrint(
        'NEXUS secrets: pairing secret store unavailable '
        '(${error.runtimeType})',
      );
    }

    final Map<String, String> merged = Map<String, String>.of(secure);
    bool hadLegacy = false;
    for (final Map<String, dynamic> row in store.pairedDevices) {
      final Object? id = row['id'];
      final Object? legacy = row['pairingSecret'];
      if (legacy is String && legacy.trim().isNotEmpty) {
        hadLegacy = true;
        final String key = id is String ? id.trim() : '';
        // The secure copy wins if an old backup carries a stale plain secret.
        if (key.isNotEmpty && !merged.containsKey(key)) {
          merged[key] = legacy.trim();
        }
      }
    }

    if (secureOk && !_sameTokenMap(merged, secure)) {
      try {
        await writeVerified(keyPeerPairingSecrets, jsonEncode(merged));
      } catch (error) {
        secureOk = false;
        debugPrint(
          'NEXUS secrets: could not move peer pairing secrets '
          '(${error.runtimeType})',
        );
      }
    }
    _peerPairingSecrets = secureOk ? merged : <String, String>{};

    if (hadLegacy) {
      store.scrubPairedPairingSecrets();
      try {
        await store.save();
      } catch (error) {
        debugPrint(
          'NEXUS secrets: could not save state after clearing pairing secrets '
          '(${error.runtimeType})',
        );
      }
    }
  }

  /// Stores or clears one peer's pairing secret in the secure map. If the
  /// secure write fails the in-memory copy is dropped too: no plain fallback.
  static Future<void> setPeerPairingSecret(
    String peerId,
    String secret,
  ) async {
    final String id = peerId.trim();
    if (id.isEmpty) return;
    final Map<String, String> next =
        Map<String, String>.of(_peerPairingSecrets);
    final String clean = secret.trim();
    if (clean.isEmpty) {
      next.remove(id);
    } else {
      next[id] = clean;
    }
    try {
      await writeVerified(keyPeerPairingSecrets, jsonEncode(next));
      _peerPairingSecrets = next;
    } catch (error) {
      debugPrint(
        'NEXUS secrets: could not store peer pairing secret '
        '(${error.runtimeType})',
      );
      _peerPairingSecrets.remove(id);
    }
  }

  static Future<void> removePeerPairingSecret(String peerId) async {
    await setPeerPairingSecret(peerId, '');
  }

  /// Writes a secret and reads it back before any legacy copy is deleted.
  static Future<void> writeVerified(String key, String value) async {
    await _store.write(key, value);
    final String? check = await _store.read(key);
    if (check != value) {
      throw StateError('secure store did not keep the secret');
    }
  }

  /// Migrates any old plain `settings.bridgeToken` from state.json into the
  /// secure store without creating a token when none exists. Run on every
  /// launch, including phones where the loopback bridge never starts.
  static Future<String?> migrateLegacyBridgeToken(NexusStore store) async {
    String? saved;
    try {
      saved = await _store.read(keyBridgeToken);
    } catch (error) {
      debugPrint(
        'NEXUS secrets: platform store unavailable (${error.runtimeType})',
      );
    }

    final String legacy = store.bridgeToken;
    if (saved != null && saved.isNotEmpty) {
      if (legacy.isNotEmpty) await _forgetLegacyBridgeToken(store);
      return saved;
    }
    if (legacy.isNotEmpty) {
      try {
        await writeVerified(keyBridgeToken, legacy);
        await _forgetLegacyBridgeToken(store);
        return legacy;
      } catch (error) {
        debugPrint(
          'NEXUS secrets: could not move bridge token (${error.runtimeType})',
        );
        // Never leave the old plain copy behind when secure storage fails.
        // The bridge token is then rotated in memory and the old pairing
        // state fails cleanly instead of falling back to plain JSON.
        await _forgetLegacyBridgeToken(store);
        return null;
      }
    }
    return null;
  }

  /// Loads the bridge token from the secure store, migrating the old
  /// `settings.bridgeToken` plain JSON copy when present. The plain key is
  /// removed from state.json only after the secure write reads back correctly.
  static Future<String> bridgeToken(
    NexusStore store,
    String Function() generate,
  ) async {
    final String? existing = await migrateLegacyBridgeToken(store);
    if (existing != null && existing.isNotEmpty) return existing;

    final String fresh = generate();
    try {
      await writeVerified(keyBridgeToken, fresh);
    } catch (error) {
      debugPrint(
        'NEXUS secrets: could not store bridge token (${error.runtimeType})',
      );
    }
    return fresh;
  }

  static Future<void> _forgetLegacyBridgeToken(NexusStore store) async {
    if (store.bridgeToken.isEmpty) return;
    store.clearLegacyBridgeToken();
    try {
      await store.save();
    } catch (error) {
      debugPrint(
        'NEXUS secrets: could not save state after clearing bridge token '
        '(${error.runtimeType})',
      );
    }
  }
}
