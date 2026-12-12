/// What the phone itself says it has installed.
///
/// The assistant used to carry a short fixed list of app names, so every app
/// outside that list was invisible: "open musify" was not an app open at all.
/// Android answers both questions directly — `listApps` for every app with a
/// launcher icon, `musicPlayers` for every app that can play audio — and this
/// file is the Dart side of those two answers: load, sort, search, and find the
/// closest name when the typed one has a typo.
///
/// The list is read once per launch and kept in memory. Nothing here writes
/// anything, and nothing here needs a secret.
library;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';

import 'word_match.dart';

/// One app on the device: the id the platform launches and the name it shows.
class InstalledApp {
  const InstalledApp({required this.id, required this.label});

  /// The package name on Android (`dev.nexus.nexus`).
  final String id;

  /// The name under the launcher icon ("Pulse", "Spotify").
  final String label;

  @override
  String toString() => '$label ($id)';
}

/// A list of apps the platform can produce, with lookup and typo matching.
///
/// Two instances exist: [InstalledApps] for everything with a launcher icon
/// and [AudioPlayers] for everything that can play audio. They share this
/// code so a typo behaves the same in both.
class AppDirectory {
  AppDirectory({required this.method, MethodChannel? channel})
    : _channel =
          channel ?? const MethodChannel('dev.nexus.nexus/device');

  /// The method channel name the Kotlin side answers on.
  final String method;

  final MethodChannel _channel;

  List<InstalledApp> _apps = const [];
  bool _loaded = false;
  Future<List<InstalledApp>>? _inFlight;

  /// What was read, in label order. Empty before [load] finishes.
  List<InstalledApp> get apps => _apps;

  /// True once a successful read has happened.
  bool get isLoaded => _loaded;

  /// Reads the list, once, unless [force] is set.
  ///
  /// A platform that cannot answer (not Android, a test with no channel) is
  /// logged and leaves the list empty, which every caller reads as "I have no
  /// list" — never as "there are no apps".
  Future<List<InstalledApp>> load({bool force = false}) {
    if (_loaded && !force) return Future<List<InstalledApp>>.value(_apps);
    final running = _inFlight;
    if (running != null && !force) return running;
    final started = _read();
    _inFlight = started;
    return started;
  }

  Future<List<InstalledApp>> _read() async {
    try {
      final raw = await _channel.invokeListMethod<dynamic>(method);
      final read = <InstalledApp>[];
      for (final entry in raw ?? const <dynamic>[]) {
        if (entry is! Map) continue;
        final id = entry['id']?.toString().trim() ?? '';
        final label = entry['label']?.toString().trim() ?? '';
        if (id.isEmpty) continue;
        read.add(InstalledApp(id: id, label: label.isEmpty ? id : label));
      }
      _apps = sortApps(read);
      _loaded = true;
      // One line per list, so a real phone can be checked from its own log:
      // "NEXUS apps: listApps returned 132 apps". Nothing personal is written
      // — only counts, plus the player labels, which are the point of the
      // music fix.
      debugPrint(
        method == 'musicPlayers'
            ? 'NEXUS apps: $method returned ${_apps.length} players: '
                  '${_apps.map((a) => a.label).join(', ')}'
            : 'NEXUS apps: $method returned ${_apps.length} apps',
      );
    } catch (error) {
      debugPrint('NEXUS apps: $method failed: $error');
      _loaded = false;
    } finally {
      _inFlight = null;
    }
    return _apps;
  }

  /// A-Z by label, then by id, with one entry per package.
  ///
  /// The native side already sorts; sorting again here keeps search results
  /// and tests independent of the order a platform happens to return.
  static List<InstalledApp> sortApps(Iterable<InstalledApp> input) {
    final byId = <String, InstalledApp>{};
    for (final app in input) {
      if (app.id.trim().isEmpty) continue;
      byId.putIfAbsent(app.id, () => app);
    }
    final sorted = byId.values.toList()
      ..sort((a, b) {
        final byLabel = a.label.toLowerCase().compareTo(b.label.toLowerCase());
        return byLabel != 0 ? byLabel : a.id.compareTo(b.id);
      });
    return List<InstalledApp>.unmodifiable(sorted);
  }

  /// The app whose label or package id is exactly [name], ignoring case and a
  /// leading "the". Null when there is none.
  InstalledApp? exact(String name) {
    final wanted = _clean(name);
    if (wanted.isEmpty) return null;
    for (final app in _apps) {
      if (_clean(app.label) == wanted) return app;
    }
    for (final app in _apps) {
      if (_clean(app.id) == wanted) return app;
    }
    return null;
  }

  /// True when this device has an app with that exact name.
  bool knows(String name) => exact(name) != null;

  /// The app closest to a mistyped [name], or null when nothing is close.
  ///
  /// The label and each word of the label are compared, so "puls" finds
  /// "Pulse" and "spotfy" finds "Spotify". Distances stay inside
  /// [typoTolerance], so this never turns an unrelated word into an app.
  InstalledApp? closest(String name, {int? maxDistance}) {
    final wanted = _clean(name);
    if (wanted.isEmpty) return null;
    final allowed = maxDistance ?? typoTolerance(wanted);
    if (allowed <= 0) return null;
    InstalledApp? best;
    var bestDistance = allowed + 1;
    for (final app in _apps) {
      for (final form in <String>{
        _clean(app.label),
        _clean(app.id),
        ...app.label.toLowerCase().split(RegExp(r'[^a-z0-9]+')),
      }) {
        if (form.isEmpty) continue;
        final distance = wordDistance(wanted, form);
        if (distance < bestDistance && distance <= allowed) {
          bestDistance = distance;
          best = app;
        }
      }
    }
    return best;
  }

  /// Apps matching [query]: exact name first, then names that start with it,
  /// then names that contain it, then names one small typo away. Sorted, so
  /// the list a user sees never jumps around.
  List<InstalledApp> search(String query) {
    final wanted = _clean(query);
    if (wanted.isEmpty) return _apps;
    final scored = <(int, InstalledApp)>[];
    for (final app in _apps) {
      final label = _clean(app.label);
      final id = _clean(app.id);
      final score = switch (true) {
        _ when label == wanted || id == wanted => 0,
        _ when label.startsWith(wanted) => 1,
        _ when label.contains(wanted) => 2,
        _ when id.contains(wanted) && wanted.length >= 2 => 3,
        _ when wordDistance(wanted, label) <= typoTolerance(wanted) => 4,
        _ => 99,
      };
      if (score < 99) scored.add((score, app));
    }
    scored.sort((a, b) {
      final byScore = a.$1.compareTo(b.$1);
      if (byScore != 0) return byScore;
      return a.$2.label.toLowerCase().compareTo(b.$2.label.toLowerCase());
    });
    return List<InstalledApp>.unmodifiable([for (final s in scored) s.$2]);
  }

  /// Replaces the list for a test, without a platform channel.
  void seedForTest(Iterable<InstalledApp> input) {
    _apps = sortApps(input);
    _loaded = true;
    _inFlight = null;
  }

  /// Puts the directory back to its empty, unloaded state after a test.
  void resetForTest() {
    _apps = const [];
    _loaded = false;
    _inFlight = null;
  }

  static String _clean(String value) {
    var text = value.toLowerCase().trim();
    if (text.startsWith('the ')) text = text.substring(4).trim();
    if (text.endsWith(' app')) text = text.substring(0, text.length - 4).trim();
    return text;
  }
}

/// Every app with a launcher icon on this phone.
final AppDirectory installedApps = AppDirectory(method: 'listApps');

/// Every app on this phone that can play audio — any player, not a fixed list.
final AppDirectory audioPlayers = AppDirectory(method: 'musicPlayers');
