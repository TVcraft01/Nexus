// A peer that has once signed must sign forever.
//
// The file link refuses every unsigned control request now, but the rule that
// has to survive a restart is narrower and more important: a device that has
// proved a signature may never be accepted unsigned again, even if it is a
// device this shell knows and even if the process restarted between the two
// requests. Memory alone answered the first half of that and lost the second.
//
// The record is a set of device ids — not a secret, and not pairing material,
// so it belongs in the ordinary preference store rather than the secret store.
library;

import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

/// The ids of devices that have proved a signature to this install.
class SignedControlPeers {
  SignedControlPeers({Future<SharedPreferences>? preferences})
    : _prefs = preferences;

  /// The preference key the set is stored under.
  static const String key = 'signed_control_peers';

  static SignedControlPeers? _instance;

  /// The app-wide set, so the file link and any later caller agree.
  static SignedControlPeers get instance => _instance ??= SignedControlPeers();

  /// Forgets the in-memory copy (the stored set stays). A test uses this to
  /// stand in for a restart.
  @visibleForTesting
  static void debugReset() => _instance = null;

  final Future<SharedPreferences>? _prefs;
  final Set<String> _ids = <String>{};
  bool _loaded = false;

  /// The ids loaded so far. Empty until [load] (or the first [add]) finishes;
  /// the file link always awaits one of them before deciding.
  Set<String> get ids => Set<String>.unmodifiable(_ids);

  Future<SharedPreferences?> _instancePrefs() async {
    try {
      return await (_prefs ?? SharedPreferences.getInstance());
    } catch (error) {
      debugPrint('CONTROL: no preferences store (${error.runtimeType})');
      return null;
    }
  }

  /// Reads the stored set once. Safe to call repeatedly and safe when there is
  /// no preference store at all (the ids simply start empty).
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final SharedPreferences? prefs = await _instancePrefs();
    final String? raw = prefs?.getString(key);
    if (raw == null) return;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is List) {
        for (final Object? entry in decoded) {
          if (entry is String && entry.isNotEmpty) _ids.add(entry);
        }
      }
    } catch (_) {
      // A value this build cannot read is not a set it can trust.
    }
  }

  /// Whether [id] has proved a signature on this install.
  Future<bool> contains(String id) async {
    await load();
    return _ids.contains(id);
  }

  /// Records [id] as a signer, in memory and on disk.
  Future<void> add(String id) async {
    if (id.isEmpty) return;
    await load();
    if (!_ids.add(id)) return;
    final SharedPreferences? prefs = await _instancePrefs();
    try {
      await prefs?.setString(key, jsonEncode(_ids.toList()));
    } catch (error) {
      debugPrint('CONTROL: could not store the signer set '
          '(${error.runtimeType})');
    }
  }
}
