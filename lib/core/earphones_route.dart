// When the phone's sound goes to earphones the user is wearing, Nexus switches
// to talking mode: they just talk, with no wake word. With nothing connected
// the wake word stays as it is.
//
// Android reports the phone's audio output route as plain names; this file
// holds the rule for which names count as earphones, so that rule can be
// tested without an audio stack.
import 'dart:async';

import 'package:flutter/foundation.dart'
    show ChangeNotifier, debugPrint, visibleForTesting;
import 'package:flutter/services.dart' show EventChannel, MethodChannel;

/// Output-route names that mean the sound is going to earphones the user
/// wears: wired, USB-C, or Bluetooth (classic or LE).
const Set<String> kEarphonesRoutes = <String>{
  'wired_headset',
  'wired_headphones',
  'usb_headset',
  'bluetooth_sco',
  'bluetooth_a2dp',
  'ble_headset',
};

/// Whether any of the phone's current output routes is earphones.
bool earphonesOnRoute(Iterable<String> routes) =>
    routes.any(kEarphonesRoutes.contains);

/// The platform seam: what the phone's audio output route is, and a stream of
/// changes to it. A fake in tests, the method and event channel on Android.
abstract class EarphonesPlatform {
  Future<List<String>> route();
  Stream<List<String>> changes();
}

/// The real Android seam. A device with no channel (or another platform)
/// answers "no earphones", which keeps the wake word as it is everywhere else.
class MethodChannelEarphones implements EarphonesPlatform {
  const MethodChannelEarphones();

  static const MethodChannel _channel = MethodChannel(
    'dev.nexus.nexus/earphones',
  );
  static const EventChannel _events = EventChannel(
    'dev.nexus.nexus/earphones_events',
  );

  @override
  Future<List<String>> route() async {
    try {
      final List<Object?>? raw = await _channel.invokeMethod<List<Object?>>(
        'route',
      );
      return raw?.whereType<String>().toList() ?? const <String>[];
    } catch (_) {
      return const <String>[];
    }
  }

  @override
  Stream<List<String>> changes() {
    return _events
        .receiveBroadcastStream()
        .map<List<String>>((dynamic event) {
          if (event is List) return event.whereType<String>().toList();
          return const <String>[];
        })
        .handleError((Object _) {});
  }
}

/// Whether earphones are connected right now, kept up to date from the audio
/// route. Listeners hear about it only when the answer flips.
class EarphonesRoute extends ChangeNotifier {
  EarphonesRoute({EarphonesPlatform? platform})
    : _platform = platform ?? const MethodChannelEarphones();

  static EarphonesRoute? _instance;

  static EarphonesRoute get instance => _instance ??= EarphonesRoute();

  @visibleForTesting
  static void debugReset() {
    _instance?.dispose();
    _instance = null;
  }

  final EarphonesPlatform _platform;
  StreamSubscription<List<String>>? _sub;
  bool _connected = false;
  bool _started = false;

  bool get connected => _connected;

  /// Starts watching the route. Safe to call more than once.
  Future<void> start() async {
    if (_started) return;
    _started = true;
    try {
      _sub = _platform.changes().listen(_apply, onError: (Object _) {});
    } catch (_) {
      // No event channel: the one-off route query below still answers.
    }
    await refresh();
  }

  /// Reads the route once and updates [connected].
  Future<void> refresh() async {
    try {
      final List<String> routes = await _platform.route();
      // Logged on every query (start, resume, recheck), so a device run shows
      // what route Android reported even when nothing is plugged in.
      debugPrint('NEXUS earphones: route [${routes.join(',')}]');
      _apply(routes);
    } catch (_) {}
  }

  /// Re-reads the route and tells listeners even when it did not change, so a
  /// page that also depends on another setting can be asked to look again.
  Future<void> recheck() async {
    await refresh();
    notifyListeners();
  }

  void _apply(List<String> routes) {
    final bool on = earphonesOnRoute(routes);
    if (on == _connected) return;
    _connected = on;
    debugPrint(
      'NEXUS earphones: ${on ? 'connected' : 'disconnected'} '
      '(${routes.join(',')})',
    );
    notifyListeners();
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    _sub = null;
    _started = false;
    super.dispose();
  }
}
