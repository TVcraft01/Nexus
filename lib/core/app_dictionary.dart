// The real names of apps on this phone and the paired PC, cached for the
// sound-alike command matcher.
//
// The phone's list comes from Android's launcher query through `installedApps`
// and refreshes on package add/remove events. The PC side consumes the app list
// the PC agent reports (see [reportPcApps]); tests inject both loaders.
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart'
    show EventChannel, MethodChannel, MissingPluginException;

/// One launchable app, with the side of the connection it lives on.
class InstalledApp {
  const InstalledApp({
    required this.name,
    this.package = '',
    this.source = 'phone',
  });

  final String name;
  final String package;

  /// `phone` or `pc`.
  final String source;

  @override
  String toString() => 'InstalledApp($name, $package, $source)';
}

/// The shared cache of installed apps.
class AppDictionary {
  AppDictionary._();

  static const MethodChannel _channel = MethodChannel('dev.nexus.nexus/device');
  static const EventChannel _events = EventChannel(
    'dev.nexus.nexus/apps_events',
  );

  static List<InstalledApp> _phone = <InstalledApp>[];
  static List<InstalledApp> _pc = <InstalledApp>[];
  static bool _loaded = false;
  static bool _installed = false;
  static StreamSubscription<dynamic>? _subscription;

  /// Test seam: replaces the phone list request.
  @visibleForTesting
  static Future<List<InstalledApp>> Function()? phoneLoader;

  /// Test seam: replaces the PC agent's reported list request.
  @visibleForTesting
  static Future<List<InstalledApp>> Function()? pcLoader;

  static List<InstalledApp> get phoneApps =>
      List<InstalledApp>.unmodifiable(_phone);
  static List<InstalledApp> get pcApps => List<InstalledApp>.unmodifiable(_pc);
  static List<InstalledApp> get apps =>
      List<InstalledApp>.unmodifiable(<InstalledApp>[..._phone, ..._pc]);

  /// True once either side has at least one real app name.
  static bool get hasApps => _phone.isNotEmpty || _pc.isNotEmpty;

  /// Listens for Android's package add/remove notifications.
  static void install() {
    if (_installed) return;
    _installed = true;
    try {
      _subscription = _events.receiveBroadcastStream().listen((dynamic event) {
        final List<InstalledApp> parsed = parseApps(event, source: 'phone');
        if (parsed.isNotEmpty) _phone = parsed;
      }, onError: (_) {});
    } catch (_) {
      // No native event stream (desktop/test): the method call still works.
    }
  }

  /// Loads the lists on first use.
  static Future<void> ensureLoaded() async {
    if (_loaded) return;
    await refresh();
  }

  /// Re-reads the phone list and the PC agent's reported list.
  static Future<void> refresh() async {
    try {
      _phone = await (phoneLoader ?? _loadPhoneApps)();
    } catch (_) {
      // Keep the previous cache when the platform cannot answer.
    }
    try {
      _pc = await (pcLoader ?? _loadPcApps)();
    } catch (_) {
      // Same on the PC side.
    }
    _loaded = true;
  }

  /// The PC agent's report, as a list of app names or `{name, package}` maps.
  static void reportPcApps(Object? raw) {
    final List<InstalledApp> parsed = parseApps(raw, source: 'pc');
    if (parsed.isNotEmpty) _pc = parsed;
  }

  static Future<List<InstalledApp>> _loadPhoneApps() async {
    try {
      final Object? raw = await _channel.invokeMethod<Object?>('installedApps');
      final List<InstalledApp> parsed = parseApps(raw, source: 'phone');
      if (parsed.isNotEmpty) return parsed;
    } on MissingPluginException {
      // Desktop or a test without the channel.
    } catch (_) {
      // Fall through to the cache.
    }
    return _phone;
  }

  static Future<List<InstalledApp>> _loadPcApps() async => _pc;

  static List<InstalledApp> parseApps(Object? raw, {required String source}) {
    if (raw is! List) return <InstalledApp>[];
    final List<InstalledApp> out = <InstalledApp>[];
    final Set<String> seen = <String>{};
    for (final Object? item in raw) {
      String name = '';
      String package = '';
      if (item is String) {
        name = item.trim();
      } else if (item is Map) {
        name = (item['name'] ?? item['label'] ?? '').toString().trim();
        package = (item['package'] ?? item['id'] ?? '').toString().trim();
      }
      if (name.isEmpty) continue;
      final String key = name.toLowerCase();
      if (!seen.add(key)) continue;
      out.add(InstalledApp(name: name, package: package, source: source));
    }
    out.sort(
      (InstalledApp a, InstalledApp b) =>
          a.name.toLowerCase().compareTo(b.name.toLowerCase()),
    );
    return out;
  }

  /// Forgets the cache. Tests only.
  @visibleForTesting
  static void resetForTest() {
    _phone = <InstalledApp>[];
    _pc = <InstalledApp>[];
    _loaded = false;
    phoneLoader = null;
    pcLoader = null;
  }
}
