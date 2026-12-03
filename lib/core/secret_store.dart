// Where a short-lived secret lives when it must outlive the process.
//
// This is the one place pairing secrets are allowed to touch storage, and it
// is deliberately not SharedPreferences: that file is world-readable by the
// app's own backup rules until they say otherwise, and on Android it was being
// copied into a cloud backup with the pairing token inside.
//
// The platform store is the mechanism: Android Keystore (through a namespaced
// secure preference), the Keychain on iOS/macOS, libsecret on Linux, the
// Credential Manager on Windows. The namespace and the pinned package version
// are the ones the offline identity seed already ships with — the v11
// crash-loop was a namespace collision, and changing either here would bring it
// back.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import 'identity_seed_store.dart';

/// One short secret, by name.
abstract class SecretStore {
  Future<String?> read(String key);

  Future<void> write(String key, String value);

  Future<void> delete(String key);
}

/// In memory only — tests, and any platform whose store is unavailable. A
/// value written here is gone at the next launch, which is honest: nothing was
/// persisted, so nothing is claimed to be.
class MemorySecretStore implements SecretStore {
  MemorySecretStore([Map<String, String>? initial])
    : values = <String, String>{...?initial};

  final Map<String, String> values;

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

/// The platform's own secret store.
///
/// On Linux, where libsecret may be installed without a keyring daemon, it
/// falls back to a 0600 file beside the state — the same fallback (and the same
/// warning) as the offline identity seed. Every other platform gets its own
/// secure store and nothing else: a silent downgrade to a file on Android is
/// exactly what this work exists to prevent.
class PlatformSecretStore implements SecretStore {
  /// The Android secure-storage namespace. Also the preference file the OS
  /// backs up unless the backup rules exclude it (and they do).
  static const String namespace = 'nexus';

  final Map<String, IdentitySeedStore> _stores = <String, IdentitySeedStore>{};
  final FlutterSecureStorage _storage;

  PlatformSecretStore([FlutterSecureStorage? storage])
    : _storage =
          storage ??
          FlutterSecureStorage(
            aOptions: const AndroidOptions(storageNamespace: namespace),
          );

  Future<IdentitySeedStore> _storeFor(String key) async {
    final IdentitySeedStore primary = _SecureStrings(_storage, key);
    if (!Platform.isLinux) return primary;
    final Directory dir = await getApplicationSupportDirectory();
    final String safe = key.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    return FallbackIdentitySeedStore(
      primary: primary,
      fallback: FileIdentitySeedStore(
        explicitPath: '${dir.path}${Platform.pathSeparator}nexus'
            '${Platform.pathSeparator}$safe.secret',
      ),
    );
  }

  @override
  Future<String?> read(String key) async {
    try {
      final IdentitySeedStore store = _stores[key] ??= await _storeFor(key);
      final Map<String, dynamic>? value = await store.read();
      final Object? raw = value?['v'];
      return raw is String ? raw : null;
    } catch (e) {
      // No value, and no copy anywhere: never fall back to a weaker store
      // here. The runtime type is enough to diagnose a missing plugin.
      debugPrint('SECRETS: store unavailable (${e.runtimeType})');
      return null;
    }
  }

  @override
  Future<void> write(String key, String value) async {
    try {
      final IdentitySeedStore store = _stores[key] ??= await _storeFor(key);
      await store.write(<String, dynamic>{'v': value});
    } catch (e) {
      debugPrint('SECRETS: could not store a value (${e.runtimeType})');
    }
  }

  @override
  Future<void> delete(String key) async {
    try {
      final IdentitySeedStore store = _stores[key] ??= await _storeFor(key);
      await store.delete();
    } catch (e) {
      debugPrint('SECRETS: could not delete a value (${e.runtimeType})');
    }
  }
}

/// The abstract store already speaks this shape; this only names it by key.
class _SecureStrings implements IdentitySeedStore {
  _SecureStrings(this._storage, this._key);

  final FlutterSecureStorage _storage;
  final String _key;

  @override
  Future<Map<String, dynamic>?> read() async {
    final String? raw = await _storage.read(key: _key);
    if (raw == null) return null;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
    } on FormatException {
      // A value this build cannot read is not a secret it can use.
    }
    return null;
  }

  @override
  Future<void> write(Map<String, dynamic> value) =>
      _storage.write(key: _key, value: jsonEncode(value));

  @override
  Future<void> delete() => _storage.delete(key: _key);
}

/// The store the app uses. Tests replace it with [MemorySecretStore].
SecretStore? _override;

SecretStore get secretStore => _override ??= PlatformSecretStore();

/// Points the app at [store] for the rest of the run; `null` restores the
/// platform store. Tests only.
@visibleForTesting
set debugSecretStore(SecretStore? store) => _override = store;
