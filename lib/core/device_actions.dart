import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/services.dart' show MethodChannel;

import 'agent_contract.dart';
import 'jev/jev_timers.dart' show jevDurationText;
import 'screen_capture.dart';
import 'system_command.dart';

/// The outcome of one device-local action.
class ActionResult {
  final bool ok;
  final String message;

  /// Whether the action failed because something the *user* has to supply was
  /// missing — a contact, a query, a duration. "Who should I call?" is a
  /// question about the request, not a verdict on it, so it must be reported
  /// as one; everything else that fails here really could not run.
  final bool needsDetail;

  /// Closest contact names when a call couldn't be placed — the assistant
  /// offers them as "who did you mean?" and learns from the answer.
  final List<String> candidates;

  /// Structured payload from the native side (e.g. calendar events) that the
  /// executor formats into the answer. Null when the action has no payload.
  final Map<String, dynamic>? data;

  const ActionResult(
    this.ok,
    this.message, {
    this.needsDetail = false,
    this.candidates = const [],
    this.data,
  });
}

/// The system the user is actually on, in the words they would use for it.
///
/// "Platform" is developer wording, and a dead end that blames "this platform"
/// leaves the user nothing to act on. The user is on Windows, or on their
/// phone, and the answer should say so.
String platformName([TargetPlatform? platform]) {
  return switch (platform ?? defaultTargetPlatform) {
    TargetPlatform.android => 'your phone',
    TargetPlatform.iOS => 'your iPhone',
    TargetPlatform.windows => 'Windows',
    TargetPlatform.macOS => 'macOS',
    TargetPlatform.linux => 'Linux',
    TargetPlatform.fuchsia => 'this device',
  };
}

/// What each action does, in the user's words, and the systems that have it.
///
/// The single owner of the wording for "Nexus can't do this here": the entry
/// says *what* was asked for and *where* it does work, both checked against the
/// backends below and the executor's own branches rather than guessed. Keeping
/// it in one table is what stops the answers drifting into a bare verdict —
/// "not available on this device" says neither what was missing nor what to do
/// about it.
///
/// Only actions that can actually hit a gap need an entry. An action without
/// one still gets no bare verdict, but it also gets no invented claim about
/// which systems can do it — see [notOnThisSystem].
const _gapWords = <String, (String what, String where)>{
  AgentActions.appOpen: ('open apps by name', 'Linux and your phone'),
  AgentActions.appClose: ('close apps for you', 'your phone'),
  AgentActions.screenshot: (
    'take a screenshot',
    'Windows, Linux and your phone',
  ),
  AgentActions.batteryGet: ('read the battery', 'Linux and your phone'),
  AgentActions.brightnessSet: (
    'change the brightness',
    'Linux and your phone',
  ),
  AgentActions.flashlightToggle: ('use the flashlight', 'your phone'),
  AgentActions.wifiToggle: (
    'switch Wi-Fi',
    'Linux and your phone',
  ),
  AgentActions.bluetoothToggle: (
    'switch Bluetooth',
    'Linux and your phone',
  ),
  AgentActions.airplaneModeSet: (
    'change airplane mode',
    'your phone',
  ),
  AgentActions.lockScreen: (
    'lock the screen for you',
    'Windows, Linux and your phone',
  ),
  AgentActions.mediaPlay: ('control your music', 'Linux and your phone'),
  AgentActions.musicPlay: ('open your music player', 'your phone'),
  AgentActions.alarmSet: ('set an alarm', 'Linux and your phone'),
  AgentActions.alarmDismiss: ('cancel alarms', 'Linux and your phone'),
  AgentActions.timerSet: ('set a timer', 'Linux and your phone'),
  AgentActions.timerCancel: ('cancel timers', 'Linux and your phone'),
  AgentActions.volumeSet: ('change the volume', 'Linux and your phone'),
  AgentActions.ringerSet: ('change the ringer', 'your phone'),
  AgentActions.dndSet: ('change Do Not Disturb', 'your phone'),
  AgentActions.calendarRead: ('read your calendar', 'your phone'),
};

/// What the user asked for, in their words — never empty, so an answer that
/// says Nexus could not do something always names the something.
String capabilityWord(String action) => _gapWords[action]?.$1 ?? 'do that';

/// The sentence itself: what Nexus could not do, which system the user is on,
/// and the systems that *do* have it. One shape for every gap answer, so none
/// of them can drift back into a verdict with nothing behind it.
///
/// It promises no more than that. Routing the work to a paired device is not
/// something Nexus can do for these actions today, so the sentence never
/// offers it.
String gapAnswer(String what, String where) =>
    "I can't $what on ${platformName()} — Nexus does that on $where.";

/// The same answer, for an action Nexus knows by name.
///
/// An action with no entry still gets no bare verdict — but it also gets no
/// invented claim about which systems can do it, because that would be a
/// guess dressed up as an answer.
String notOnThisSystem(String action) {
  final words = _gapWords[action];
  if (words == null) {
    return "I can't do that on ${platformName()} — Nexus hasn't got that one "
        'here.';
  }
  return gapAnswer(words.$1, words.$2);
}

/// Runs the small device-local actions the assistant can execute natively.
abstract class DeviceActionBackend {
  Future<ActionResult> run(String action, Map<String, dynamic> args);

  /// One-shot location fix (lat, lon) for "what is the weather" without a
  /// city. Null when the platform can't provide one — the weather fetch
  /// then falls back to IP detection, never a dead end.
  Future<(double, double)?> currentLocation() async => null;

  /// Opens [url] through the system app chooser so the user picks the app
  /// (music player, browser, …). False when this platform has no chooser —
  /// the caller then falls back to the default app.
  Future<bool> openLinkChooser(String url, String title) async => false;
}

/// Returns the platform-appropriate backend.
DeviceActionBackend deviceActionBackend() {
  if (defaultTargetPlatform == TargetPlatform.android) {
    return RealDeviceActionBackend();
  }
  if (defaultTargetPlatform == TargetPlatform.linux) {
    return DesktopDeviceActionBackend(localCommands: true);
  }
  return const UnavailableDeviceActionBackend();
}

class RealDeviceActionBackend implements DeviceActionBackend {
  static const _channel = MethodChannel('dev.nexus.nexus/device');

  @override
  Future<(double, double)?> currentLocation() async {
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('location');
      final lat = (raw?['lat'] as num?)?.toDouble();
      final lon = (raw?['lon'] as num?)?.toDouble();
      if (raw?['ok'] == true && lat != null && lon != null) {
        return (lat, lon);
      }
    } catch (_) {
      // fall through: null → IP detection
    }
    return null;
  }

  @override
  Future<bool> openLinkChooser(String url, String title) async {
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'openChooser',
        {'url': url, 'title': title},
      );
      return raw?['ok'] == true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<ActionResult> run(String action, Map<String, dynamic> args) async {
    // A screenshot is not a method on the device channel: it needs Android's
    // MediaProjection dialog and a foreground service, which the screen
    // channel already owns for the composer's button. Answering here means
    // "take a screenshot" and the button are the same capture, with the same
    // grant — never a second, subtly different implementation.
    if (action == AgentActions.screenshot) {
      if (!Platform.isAndroid) {
        return ActionResult(false, notOnThisSystem(action));
      }
      final ScreenCaptureResult shot = await ScreenCapture.capture();
      if (!shot.ok) {
        return ActionResult(
          false,
          shot.message ?? 'Could not take screenshot.',
        );
      }
      final String name = shot.path!.split(Platform.pathSeparator).last;
      return ActionResult(true, 'Screenshot saved as $name.');
    }
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        switch (action) {
          AgentActions.timerSet => 'setTimer',
          AgentActions.alarmDismiss => 'dismissAlarm',
          AgentActions.timerCancel => 'dismissTimer',
          AgentActions.alarmShow => 'showAlarms',
          AgentActions.webSearch => 'webSearch',
          AgentActions.volumeSet => 'volume',
          AgentActions.batteryGet => 'battery',
          AgentActions.flashlightToggle => 'torch',
          AgentActions.lockScreen => 'lock',
          AgentActions.wifiToggle => 'wifi',
          AgentActions.bluetoothToggle => 'bluetooth',
          AgentActions.airplaneModeSet => 'airplane',
          AgentActions.openSettingsPage => 'openSettingsPage',
          AgentActions.alarmSet => 'setAlarm',
          AgentActions.brightnessSet => 'brightness',
          AgentActions.appOpen => 'openApp',
          AgentActions.appClose => 'closeApp',
          AgentActions.ringerSet => 'ringer',
          AgentActions.dndSet => 'dnd',
          AgentActions.musicPlay => 'playMusic',
          AgentActions.callPlace => 'callNumber',
          AgentActions.messageSend => 'sendText',
          AgentActions.emailSend => 'sendEmail',
          AgentActions.navOpen => 'navigateTo',
          AgentActions.calendarAdd => 'calendarEvent',
          AgentActions.mediaPlay ||
          AgentActions.mediaPause ||
          AgentActions.mediaNext ||
          AgentActions.mediaPrev ||
          AgentActions.mediaShuffle ||
          AgentActions.mediaRepeat => 'mediaControl',
          AgentActions.calendarRead => 'calendarRead',
          // Not an agent action — a Kotlin-side playback method for the
          // in-app 30s Deezer preview ("play hotline bling" actually plays).
          'mediaPreview' => 'mediaPreview',
          // A real media key rather than the player's launch intent. The
          // system-actions layer sends this for "play" and "pause" — see
          // MainActivity.mediaKey — because opening a player is not playback.
          'mediaKey' => 'mediaKey',
          _ => 'unknown',
        },
        args,
      );
      if (raw == null) {
        // The Android side is there but said nothing back. That is a failure
        // of this action, not a system that lacks the feature, so it says so
        // instead of blaming "this device".
        return const ActionResult(
          false,
          "Your phone didn't answer that one — it needs Android to reply, "
          "and it didn't. Try again, and check Nexus's permissions.",
        );
      }
      final Map<String, dynamic>? data =
          raw['events'] is List ||
              raw['state'] is String ||
              raw['offer'] is String
          ? <String, dynamic>{
              if (raw['events'] is List) 'events': raw['events'],
              if (raw['state'] is String) 'state': raw['state'],
              if (raw['offer'] is String) 'offer': raw['offer'],
            }
          : null;
      return ActionResult(
        raw['ok'] == true,
        raw['message']?.toString() ?? 'Done.',
        candidates: (raw['candidates'] as List<dynamic>? ?? const [])
            .map((c) => c.toString())
            .toList(),
        data: data,
      );
    } catch (_) {
      // The channel itself threw: a missing permission or an unwired method on
      // the phone. Same honesty rule — name the action, then what to try.
      return ActionResult(
        false,
        "Your phone couldn't ${capabilityWord(action)} just now — check "
        "Nexus's permissions in Android settings and try again.",
      );
    }
  }
}

/// The backend for systems Nexus has no device integration on at all (Windows
/// and macOS ship no native channel; the executor answers for them).
class UnavailableDeviceActionBackend implements DeviceActionBackend {
  const UnavailableDeviceActionBackend();

  @override
  Future<ActionResult> run(String action, Map<String, dynamic> args) async =>
      ActionResult(false, notOnThisSystem(action));

  @override
  Future<(double, double)?> currentLocation() async => null;

  @override
  Future<bool> openLinkChooser(String url, String title) async => false;
}

/// The desktop executor: timers via notify-send, web search via xdg-open.
class DesktopDeviceActionBackend implements DeviceActionBackend {
  /// [run] is how a program is launched. The product leaves it null and uses
  /// the system runner; a test passes a recorder so the suite can assert what
  /// would have run without opening a browser or popping a notification.
  ///
  /// [localCommands] turns on the Linux PC command set (alarms, battery,
  /// brightness, volume, Wi-Fi, Bluetooth, media, apps). Direct construction
  /// keeps the older limited surface so existing callers and tests keep their
  /// behaviour; [deviceActionBackend] enables the full set on Linux.
  DesktopDeviceActionBackend({CommandRunner? run, this.localCommands = false})
    : _run = run ?? systemCommandRunner;

  final CommandRunner _run;
  final bool localCommands;

  final List<Timer> _timers = <Timer>[];
  final List<Timer> _alarms = <Timer>[];

  @override
  Future<(double, double)?> currentLocation() async => null;

  @override
  Future<bool> openLinkChooser(String url, String title) async => false;

  @override
  Future<ActionResult> run(String action, Map<String, dynamic> args) async {
    if (action == AgentActions.timerSet) return _timer(args);
    if (action == AgentActions.webSearch) return _webSearch(args);
    if (!localCommands) {
      return ActionResult(false, notOnThisSystem(action));
    }
    switch (action) {
      case AgentActions.timerCancel:
        return _cancelTimers(args);
      case AgentActions.alarmSet:
        return _setAlarm(args);
      case AgentActions.alarmDismiss:
        return _dismissAlarm(args['scope']?.toString() ?? 'next');
      case AgentActions.batteryGet:
        return _battery();
      case AgentActions.brightnessSet:
        return _brightness(args);
      case AgentActions.volumeSet:
        return _volume(args);
      case AgentActions.wifiToggle:
        return _radioRadio('wifi', args['mode']?.toString() ?? 'on');
      case AgentActions.bluetoothToggle:
        return _radioRadio('bluetooth', args['mode']?.toString() ?? 'on');
      case AgentActions.mediaPlay ||
          AgentActions.mediaPause ||
          AgentActions.mediaNext ||
          AgentActions.mediaPrev ||
          'mediaKey':
        return _media(action, args);
      case AgentActions.appOpen:
        return _openApp(args['query']?.toString() ?? '');
      default:
        return ActionResult(false, notOnThisSystem(action));
    }
  }

  Future<ActionResult> _timer(Map<String, dynamic> args) async {
    final seconds = args['seconds'];
    if (seconds is! int || seconds <= 0) {
      return const ActionResult(false, 'I need a duration — like "5 minutes".');
    }
    if (localCommands) {
      unawaited(_notify('Nexus · Timer', 'Timer set for $seconds seconds.'));
      late final Timer timer;
      timer = Timer(Duration(seconds: seconds), () {
        _timers.remove(timer);
        unawaited(_notify('Nexus · Timer', 'Timer finished.'));
      });
      _timers.add(timer);
      return ActionResult(true, 'Timer set for ${jevDurationText(seconds)}.');
    }
    unawaited(_notify('Nexus · Timer', 'Timer set for $seconds seconds.'));
    unawaited(
      _run('sh', [
        '-c',
        'sleep $seconds; notify-send "Nexus · Timer" "Timer finished."',
      ]).catchError((_) => ProcessResult(0, 0, '', '')),
    );
    return ActionResult(true, 'Timer set for $seconds seconds.');
  }

  Future<ActionResult> _cancelTimers(Map<String, dynamic> args) async {
    if (_timers.isEmpty) {
      return const ActionResult(false, 'There is no timer running.');
    }
    if (args['scope']?.toString() == 'next') {
      _timers.removeLast().cancel();
      return const ActionResult(true, 'Timer cancelled.');
    }
    final int count = _timers.length;
    for (final Timer timer in _timers) {
      timer.cancel();
    }
    _timers.clear();
    return ActionResult(
      true,
      count == 1 ? 'Timer cancelled.' : 'Timers cancelled.',
    );
  }

  Future<ActionResult> _setAlarm(Map<String, dynamic> args) async {
    final Object? hourArg = args['hour'];
    final Object? minuteArg = args['minute'];
    if (hourArg is! int || minuteArg is! int) {
      return const ActionResult(
        false,
        'I need a time — like "7am" or "14:30".',
        needsDetail: true,
      );
    }
    final DateTime now = DateTime.now();
    DateTime due = DateTime(now.year, now.month, now.day, hourArg, minuteArg);
    if (!due.isAfter(now)) due = due.add(const Duration(days: 1));
    final Duration wait = due.difference(now);
    late final Timer alarm;
    alarm = Timer(wait, () {
      _alarms.remove(alarm);
      unawaited(
        _notify('Nexus · Alarm', 'Alarm for ${_hhmm(hourArg, minuteArg)}.'),
      );
    });
    _alarms.add(alarm);
    return ActionResult(true, 'Alarm set for ${_hhmm(hourArg, minuteArg)}.');
  }

  Future<ActionResult> _dismissAlarm(String scope) async {
    if (_alarms.isEmpty) {
      return ActionResult(
        true,
        scope == 'all'
            ? 'There are no alarms to cancel.'
            : 'There is no alarm to cancel.',
      );
    }
    if (scope == 'all') {
      for (final Timer alarm in _alarms) {
        alarm.cancel();
      }
      _alarms.clear();
      return const ActionResult(true, 'All alarms cancelled.');
    }
    _alarms.removeLast().cancel();
    return const ActionResult(true, 'Alarm cancelled.');
  }

  static String _hhmm(int hour, int minute) =>
      '${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}';

  Future<ActionResult> _battery() async {
    try {
      final Directory supply = Directory('/sys/class/power_supply');
      if (!await supply.exists()) {
        return const ActionResult(
          false,
          "I can't read the battery on this PC — it has no battery.",
        );
      }
      for (final FileSystemEntity entity in await supply.list().toList()) {
        if (entity is! Directory) continue;
        final String name = entity.path.split('/').last;
        if (!name.startsWith('BAT') && !name.startsWith('bat')) continue;
        final File capacity = File('${entity.path}/capacity');
        if (!await capacity.exists()) continue;
        final int? level = int.tryParse((await capacity.readAsString()).trim());
        if (level == null) continue;
        return ActionResult(true, 'Battery at $level%.');
      }
    } catch (_) {
      // Fall through to the honest sentence below.
    }
    return const ActionResult(
      false,
      "I can't read the battery on this PC — it has no battery.",
    );
  }

  Future<ActionResult> _brightness(Map<String, dynamic> args) async {
    final String mode = args['mode']?.toString() ?? 'up';
    final Object? levelArg = args['level'];
    try {
      final ProcessResult current = await _run('xrandr', ['--current']);
      if (current.exitCode != 0) {
        return const ActionResult(
          false,
          "I couldn't change the brightness — xrandr did not answer on this PC "
          '(a Wayland session needs its own slider).',
        );
      }
      final String output = '${current.stdout}';
      final RegExpMatch? primary = RegExp(
        r'^(\S+) connected(?: primary)?',
        multiLine: true,
      ).firstMatch(output);
      if (primary == null) {
        return const ActionResult(
          false,
          "I couldn't change the brightness — no display is connected.",
        );
      }
      final String display = primary.group(1)!;
      final RegExpMatch? bright = RegExp(
        r'Brightness:\s*([0-9.]+)',
      ).firstMatch(output);
      final double now = bright == null
          ? 1.0
          : (double.tryParse(bright.group(1)!) ?? 1.0);
      final double target;
      if (mode == 'set' && levelArg is int) {
        target = (levelArg.clamp(1, 100) / 100).toDouble();
      } else if (mode == 'down') {
        target = (now - 0.1).clamp(0.1, 1.0).toDouble();
      } else {
        target = (now + 0.1).clamp(0.1, 1.0).toDouble();
      }
      final ProcessResult set = await _run('xrandr', [
        '--output',
        display,
        '--brightness',
        target.toStringAsFixed(2),
      ]);
      if (set.exitCode != 0) {
        return const ActionResult(
          false,
          "I couldn't change the brightness — xrandr refused the change.",
        );
      }
      final int pct = (target * 100).round();
      if (mode == 'set') {
        return ActionResult(true, 'Brightness set to $pct%.');
      }
      return ActionResult(
        true,
        mode == 'down' ? 'Brightness down.' : 'Brightness up.',
      );
    } catch (_) {
      return const ActionResult(
        false,
        "I couldn't change the brightness — xrandr is not installed on this PC.",
      );
    }
  }

  Future<ActionResult> _volume(Map<String, dynamic> args) async {
    final String mode = args['mode']?.toString() ?? 'up';
    final Object? levelArg = args['level'];
    final String change = mode == 'set' && levelArg is int
        ? '${levelArg.clamp(0, 100)}%'
        : mode == 'down'
        ? '-5%'
        : '+5%';
    try {
      final ProcessResult res = await _run('pactl', [
        'set-sink-volume',
        '@DEFAULT_SINK@',
        change,
      ]);
      if (res.exitCode != 0) {
        return const ActionResult(
          false,
          "I couldn't change the volume — PulseAudio (pactl) did not answer on "
          'this PC.',
        );
      }
      if (mode == 'set' && levelArg is int) {
        return ActionResult(true, 'Volume set to ${levelArg.clamp(0, 100)}%.');
      }
      return ActionResult(
        true,
        mode == 'down' ? 'Volume down.' : 'Volume up.',
      );
    } catch (_) {
      return const ActionResult(
        false,
        "I couldn't change the volume — pactl is not installed on this PC.",
      );
    }
  }

  Future<ActionResult> _radioRadio(String radio, String mode) async {
    final String want = mode.toLowerCase() == 'off' ? 'off' : 'on';
    if (radio == 'wifi') {
      try {
        final ProcessResult res = await _run('nmcli', [
          'radio',
          'wifi',
          want,
        ]);
        if (res.exitCode == 0) {
          return ActionResult(true, 'Wi-Fi $want.');
        }
      } catch (_) {}
      return const ActionResult(
        false,
        "I couldn't switch Wi-Fi — NetworkManager (nmcli) did not answer on "
        'this PC.',
      );
    }
    try {
      final ProcessResult res = await _run('bluetoothctl', ['power', want]);
      if (res.exitCode == 0) {
        return ActionResult(true, 'Bluetooth $want.');
      }
    } catch (_) {}
    return const ActionResult(
      false,
      "I couldn't switch Bluetooth — bluetoothctl did not answer on this PC.",
    );
  }

  Future<ActionResult> _media(String action, Map<String, dynamic> args) async {
    final String mode = args['mode']?.toString() ?? '';
    final bool pause = action == AgentActions.mediaPause || mode == 'pause';
    final bool play =
        action == AgentActions.mediaPlay ||
        action == 'mediaKey' && mode == 'play';
    final bool next =
        action == AgentActions.mediaNext &&
        (mode.isEmpty || mode == 'next');
    final bool prev =
        action == AgentActions.mediaPrev &&
        (mode.isEmpty || mode == 'previous');
    final String verb = pause
        ? 'pause'
        : prev
        ? 'previous'
        : next
        ? 'next'
        : play
        ? 'play'
        : '';
    if (verb.isEmpty) {
      return const ActionResult(
        false,
        "I couldn't control the music — playerctl does not have that key.",
      );
    }
    try {
      final ProcessResult res = await _run('playerctl', [verb]);
      if (res.exitCode != 0) {
        return const ActionResult(
          false,
          "I couldn't control the music — playerctl is not installed or no "
          'player is running.',
        );
      }
    } catch (_) {
      return const ActionResult(
        false,
        "I couldn't control the music — playerctl is not installed on this PC.",
      );
    }
    return ActionResult(
      true,
      switch (verb) {
        'pause' => 'Paused.',
        'next' => 'Next track.',
        'previous' => 'Previous track.',
        _ => 'Playing.',
      },
    );
  }

  Future<ActionResult> _openApp(String query) async {
    final String q = query.trim();
    if (q.isEmpty) {
      return const ActionResult(
        false,
        'What app should I open?',
        needsDetail: true,
      );
    }
    final String lower = q.toLowerCase();
    final List<String> candidates = lower == 'music' ||
            lower == 'music player' ||
            lower == 'my music'
        ? const <String>['spotify', 'rhythmbox', 'lollypop', 'audacious', 'vlc']
        : <String>[lower, lower.replaceAll(' ', '-')];
    for (final String name in candidates) {
      try {
        final ProcessResult launch = await _run('gtk-launch', [name]);
        if (launch.exitCode == 0) return ActionResult(true, 'Opened $q.');
      } catch (_) {}
      try {
        final ProcessResult which = await _run('which', [name]);
        if (which.exitCode == 0) {
          await Process.start(
            name,
            const <String>[],
            mode: ProcessStartMode.detached,
          );
          return ActionResult(true, 'Opened $q.');
        }
      } catch (_) {}
    }
    return ActionResult(
      false,
      "I couldn't find an app named \"$q\" on this PC.",
    );
  }

  Future<ActionResult> _webSearch(Map<String, dynamic> args) async {
    final query = args['query']?.toString() ?? '';
    if (query.isEmpty) {
      return const ActionResult(
        false,
        'What should I search for?',
        needsDetail: true,
      );
    }
    final url =
        'https://www.google.com/search?q=${Uri.encodeQueryComponent(query)}';
    try {
      await _run('xdg-open', [url]);
    } catch (_) {
      return const ActionResult(false, 'I could not open a browser here.');
    }
    return ActionResult(true, 'Searching for "$query".');
  }

  Future<void> _notify(String title, String body) async {
    try {
      await _run('notify-send', ['-t', '5000', title, body]);
    } catch (_) {}
  }
}
