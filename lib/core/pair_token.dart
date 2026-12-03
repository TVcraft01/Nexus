// The secret this device shows in its pairing QR, and the one it checks when a
// file arrives.
//
// The mesh's pairing codes (XXXX-XXXX) were built for a handshake this front
// end does not run: they are short enough to type, and derived twice from the
// code and a nonce. A file transfer needs a key both sides already have, kept
// across restarts, and never sent over the network — so this is a separate,
// long random token, shown once in the QR and stored by the scanner as the
// device's [PairedDevice.code].
//
// Stable per install on purpose. A token regenerated at launch would make every
// pairing stop authenticating the moment either phone was restarted, and the
// failure would look like a network problem.
//
// Where it lives changed: the token used to sit in SharedPreferences, which
// Android copies into a cloud backup. It is now in the platform secret store
// (see `secret_store.dart`), migrated on first read, and the preference copy is
// removed as soon as the secure one exists.
//
// It is a *device* token rather than a per-pair token for a smaller reason than
// it looks: the shell's pairing is one-way today (the scanner learns the
// shower's code, the shower never learns the scanner's), so the one secret both
// ends can agree on is the one on the displayed QR. A sender proves it saw that
// QR; the receiver checks it knows its own token. A per-pair secret needs the
// handshake that the mesh will bring, not a second store invented here.
library;

import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

import 'secret_store.dart';

/// Key the token is stored under, in the platform secret store. Named here
/// because a test reads it back. Versioned so a future scheme can be read
/// beside this one instead of reinterpreting these bytes.
const String kPairTokenKey = 'nexus.pairing.transfer.v1';

/// The SharedPreferences key this token lived under before the move. Read once
/// so an existing pairing keeps working, then deleted.
const String kLegacyPairTokenPrefsKey = 'pair_transfer_token';

/// 32 random bytes, base64url without padding — 43 characters, which is long
/// enough to be a key and short enough to keep the QR from growing a third row
/// of modules.
String generatePairToken([Random? random]) {
  final Random rng = random ?? Random.secure();
  final List<int> bytes = List<int>.generate(32, (_) => rng.nextInt(256));
  return base64UrlEncode(bytes).replaceAll('=', '');
}

/// This device's transfer token, read once and kept for the process.
class PairToken {
  PairToken._();

  static String? _memo;
  static Future<String>? _loading;

  /// The token, loading or creating it on first use.
  ///
  /// Never fails: a platform with no secret store (a widget test, a desktop
  /// without a keyring) answers a token generated for this run. That token
  /// still authenticates both sides of a transfer made during the same run,
  /// which is exactly what a test needs and all a phone without storage could
  /// honestly offer.
  static Future<String> current() {
    final String? ready = _memo;
    if (ready != null) return Future<String>.value(ready);
    return _loading ??= _load();
  }

  /// The token if it is already in memory — for a synchronous caller that
  /// cannot await (the QR payload builder when it has one).
  static String? get peek => _memo;

  static Future<String> _load() async {
    try {
      final SecretStore secrets = secretStore;
      final String? stored = await secrets.read(kPairTokenKey);
      if (stored != null && stored.length >= 16) {
        _memo = stored;
        await _dropLegacyPreference();
        return stored;
      }
      // First run after the move: the token a pairing already depends on is in
      // the old preference. Move it rather than mint a new one, or every
      // existing pairing stops authenticating at the next restart.
      final String? legacy = await _legacyPreferenceToken();
      if (legacy != null) {
        await secrets.write(kPairTokenKey, legacy);
        await _dropLegacyPreference();
        _memo = legacy;
        return legacy;
      }
      final String fresh = generatePairToken();
      await secrets.write(kPairTokenKey, fresh);
      _memo = fresh;
      return fresh;
    } catch (error) {
      debugPrint('PAIR TOKEN: no secret store (${error.runtimeType})');
      final String fresh = _memo ??= generatePairToken();
      return fresh;
    } finally {
      _loading = null;
    }
  }

  /// The token as the previous build stored it, or null. Only a plausible token
  /// is migrated: a truncated or empty value is not a secret worth keeping.
  static Future<String?> _legacyPreferenceToken() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final String? old = prefs.getString(kLegacyPairTokenPrefsKey);
      if (old != null && old.length >= 16) return old;
    } catch (_) {
      // No preference plugin: there is nothing to migrate.
    }
    return null;
  }

  /// Removes the plaintext copy. Failure is logged without the value and does
  /// not fail the read: the secure copy is already the one in use.
  static Future<void> _dropLegacyPreference() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      if (prefs.containsKey(kLegacyPairTokenPrefsKey)) {
        await prefs.remove(kLegacyPairTokenPrefsKey);
      }
    } catch (error) {
      debugPrint('PAIR TOKEN: could not remove the old preference '
          '(${error.runtimeType})');
    }
  }

  /// Tests only: forget the token, so the next read sees a fresh store.
  @visibleForTesting
  static void debugReset() {
    _memo = null;
    _loading = null;
  }
}
