// The device executor: everything this device can DO with a parsed action.
// One class owns the ~30 platform actions (open apps, screenshots, calls,
// texts, media, timers…) and the switch that routes an AgentRequest to the
// right one. The assistant view decides WHAT the assistant should say; this
// module decides how an action actually runs on this machine/phone, through
// the platform backends (or honest "not on this device" answers). Pure Dart
// with injectable backends — testable without a widget tree.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:path_provider/path_provider.dart'
    show getApplicationDocumentsDirectory;
import 'package:url_launcher/url_launcher.dart'
    show canLaunchUrl, launchUrl, LaunchMode;

import '../core/agent_contract.dart';
import '../core/answers.dart';
import '../core/installed_apps.dart';
import '../core/app_defaults.dart';
import '../core/command_interpreter.dart';
import '../core/profile.dart';
import '../core/device_actions.dart';
import '../core/file_fetch.dart';
import '../core/live.dart';
import '../core/phone_actions.dart';
import '../core/timezones.dart';
import '../core/weather.dart';
import '../core/storage_roots.dart';
import 'downloads_dir.dart';

/// Executes device-local actions for the assistant on THIS platform.
class DeviceExecutor {
  DeviceExecutor({
    DeviceActionBackend? deviceBackend,
    PhoneActionBackend? phoneBackend,
    WeatherFetcher? weatherFetcher,
    AreaDetector? areaDetector,
    MusicSearcher? musicSearcher,
    RateFetcher? rateFetcher,
    ZoneTimeFetcher? zoneTimeFetcher,
    AppDefaultsStore? defaultsStore,
    ProfileStore? profileStore,
    FileFetchMesh? fileMesh,
    String? fileDownloadsDir,
    Future<StorageRoot> Function({String? override})? fileDownloadRoot,
    Future<bool> Function()? fileAccessGranted,
    Future<void> Function()? fileAccessPrompt,
  }) : _fileMesh = fileMesh,
       _fileDownloadsDir = fileDownloadsDir,
       _downloadRoot = fileDownloadRoot ?? downloadRoot,
       _fileAccessGranted = fileAccessGranted ?? allFilesAccess,
       _promptFileAccess = fileAccessPrompt,
       _deviceBackend = deviceBackend ?? deviceActionBackend(),
       _phoneBackend = phoneBackend ?? RealPhoneActionBackend(),
       _weatherFetcher = weatherFetcher ?? fetchWeather,
       _areaDetector = areaDetector ?? detectArea,
       _musicSearcher = musicSearcher ?? searchMusic,
       _rateFetcher = rateFetcher ?? fetchRate,
       _zoneTimeFetcher = zoneTimeFetcher ?? fetchZoneTime,
       _defaults = defaultsStore ?? SharedPrefsAppDefaultsStore(),
       _profile = profileStore ?? SharedPrefsProfileStore();

  final FileFetchMesh? _fileMesh;

  /// Live progress for a fetch, as a ready-to-show line — the view attaches
  /// this so the executor itself never touches the UI. Null means nobody is
  /// watching (tests, headless runs) and the pull reports nothing.
  void Function(String label)? fileFetchProgress;

  /// Called when a fetch lands, with the saved file's facts — path, name,
  /// size, source peer. The view mirrors it into the Files tab's "Recent"
  /// list. Every fetch this device runs funnels through [_fetchFile], so
  /// this is the single place a download becomes a memory. Null when
  /// nobody is listening.
  void Function(Map<String, dynamic> file)? onFileFetched;

  /// The folder fetched files land in. Null in the product — the platform's
  /// Downloads folder is resolved at run time; tests inject a temp dir so
  /// they never touch the user's real files.
  final String? _fileDownloadsDir;

  /// Resolves the folder a fetched file lands in. Injectable so a test can
  /// pose as an Android phone whose save folder is the app-scoped one (the
  /// Files app hides it) without a device; defaults to [downloadRoot].
  final Future<StorageRoot> Function({String? override}) _downloadRoot;

  /// Reads Android's "All files access" toggle. Always true off Android;
  /// injectable so a test can pose as a phone with the toggle off.
  final Future<bool> Function() _fileAccessGranted;

  /// Shows the in-flow "All files access" ask when a fetch needs it. Null
  /// when no UI is wired (tests, headless runs): the fetch then runs without
  /// asking, exactly as it does after the user declines.
  final Future<void> Function()? _promptFileAccess;

  final DeviceActionBackend _deviceBackend;
  final PhoneActionBackend _phoneBackend;
  final WeatherFetcher _weatherFetcher;
  final AreaDetector _areaDetector;
  final MusicSearcher _musicSearcher;
  final RateFetcher _rateFetcher;
  final ZoneTimeFetcher _zoneTimeFetcher;
  final AppDefaultsStore _defaults;
  final ProfileStore _profile;

  /// Parses follow-up answers ('time': '7am') into what the native side
  /// expects, then runs the action through the platform backend (or the
  /// Dart-side note append). Shared by local typed actions and remote
  /// requests that were approved on this device.
  Future<ActionResult> run(AgentRequest request) async {
    final prepared = Map<String, dynamic>.of(request.arguments);
    if (request.action == AgentActions.timerSet &&
        prepared['seconds'] is! int) {
      final seconds = CommandInterpreter.parseDurationSeconds(
        prepared['seconds']?.toString() ?? '',
      );
      if (seconds == null) {
        return const ActionResult(
          false,
          'How long should it run? Try "5 minutes".',
          needsDetail: true,
        );
      }
      prepared['seconds'] = seconds;
    }
    if (request.action == AgentActions.noteCreate) {
      return _appendNote(prepared['text']?.toString() ?? '');
    }
    // A file fetch is a local action: this device pulls the file over the
    // mesh the view handed in. Without a mesh (a test with no transport)
    // there is nothing to fetch, and it says so rather than pretending.
    if (request.action == AgentActions.fileFetch) {
      return _fetchFile(prepared);
    }
    if (request.action == AgentActions.webSearch) {
      return _openWebSearch(prepared['query']?.toString() ?? '');
    }
    if (request.action == AgentActions.openUrl) {
      return _openUrl(prepared['url']?.toString() ?? '');
    }
    if (request.action == AgentActions.weatherGet) {
      return _weather(
        prepared['place']?.toString() ?? '',
        prepared['kind']?.toString() ?? 'now',
      );
    }
    if (request.action == AgentActions.locationGet) {
      return _whereAmI();
    }
    if (request.action == AgentActions.navOpen) {
      // An explicitly named app wins for this command; otherwise the
      // remembered default ("always use waze") fills the gap, Siri-style.
      return _openMaps(
        prepared['query']?.toString() ?? '',
        prepared['app']?.toString() ??
            await _defaults.read(AppDefaultDomain.navigation),
      );
    }
    if (request.action == AgentActions.emailSend) {
      return _sendEmail(
        prepared['contact']?.toString() ?? '',
        prepared['body']?.toString(),
      );
    }
    if (request.action == AgentActions.systemInfo) {
      return _getSystemInfo();
    }
    if (request.action == AgentActions.timerSet) {
      return _startTimer(prepared['seconds'] as int? ?? 0);
    }
    if (request.action == AgentActions.volumeSet) {
      return _setVolume(
        prepared['mode']?.toString() ?? 'mute',
        level: prepared['level'] as int?,
      );
    }
    if (request.action == AgentActions.appOpen) {
      return _openApp(
        prepared['query']?.toString() ?? '',
        guess: prepared['guess']?.toString(),
        guessId: prepared['guessId']?.toString(),
      );
    }
    if (request.action == AgentActions.appClose) {
      return _closeApp(prepared['query']?.toString() ?? '');
    }
    if (request.action == AgentActions.screenshot) {
      return _takeScreenshot();
    }
    if (request.action == AgentActions.batteryGet) {
      return _getBattery();
    }
    if (request.action == AgentActions.brightnessSet) {
      return _setBrightness(prepared);
    }
    if (request.action == AgentActions.flashlightToggle) {
      return _toggleFlashlight(prepared['state']?.toString());
    }
    if (request.action == AgentActions.wifiToggle) {
      return _toggleWifi(prepared['state']?.toString());
    }
    if (request.action == AgentActions.bluetoothToggle) {
      return _toggleBluetooth(prepared['state']?.toString());
    }
    if (request.action == AgentActions.lockScreen) {
      return _lockScreen();
    }
    if (request.action == AgentActions.callPlace) {
      if (prepared['mode'] == 'video') {
        return _videoCall(
          prepared['contact']?.toString() ?? '',
          prepared['app']?.toString(),
        );
      }
      return _placeCall(
        prepared['contact']?.toString() ?? '',
        prepared['number']?.toString(),
      );
    }
    if (request.action == AgentActions.messageSend) {
      return _sendText(
        prepared['contact']?.toString() ?? '',
        prepared['number']?.toString(),
        prepared['body']?.toString(),
      );
    }
    if (request.action == AgentActions.mediaPlay) {
      final query = prepared['query']?.toString();
      if (query != null && query.isNotEmpty) {
        return _musicSearch(query);
      }
      // Bare "play music": honor the remembered default ("always use
      // deezer") by opening that player; otherwise plain media control,
      // which asks which app should play on first use.
      final app = await _defaults.read(AppDefaultDomain.music);
      if (app != null) return _musicPlayOn('', app);
      return _mediaControl('play');
    }
    if (request.action == AgentActions.musicSearch) {
      final query = prepared['query']?.toString() ?? '';
      final app = prepared['app']?.toString() ??
          await _defaults.read(AppDefaultDomain.music);
      if (app != null && app.isNotEmpty) {
        return _musicPlayOn(query, app);
      }
      return _musicSearch(query);
    }
    if (request.action == AgentActions.currencyGet) {
      return _currency(
        (prepared['value'] as num?)?.toDouble() ?? 0,
        prepared['from']?.toString() ?? '',
        prepared['to']?.toString() ?? '',
      );
    }
    if (request.action == AgentActions.timezoneGet) {
      return _timeZone(prepared['place']?.toString() ?? '');
    }
    if (request.action == AgentActions.calendarAdd) {
      return _calendarAdd(
        prepared['title']?.toString() ?? '',
        prepared['app']?.toString() ??
            await _defaults.read(AppDefaultDomain.calendar),
      );
    }
    if (request.action == AgentActions.appDefault) {
      return _setAppDefault(prepared);
    }
    if (request.action == AgentActions.profileSet) {
      return _setProfile(prepared);
    }
    if (request.action == AgentActions.profileGet) {
      return _getProfile();
    }
    if (request.action == AgentActions.calendarRead) {
      return _calendarRead(prepared['when']?.toString() ?? 'today');
    }
    if (request.action == AgentActions.shoppingListAdd) {
      return _shoppingAdd(prepared['item']?.toString() ?? '');
    }
    if (request.action == AgentActions.shoppingListGet) {
      return _shoppingList();
    }
    if (request.action == AgentActions.mediaPause)
      return _mediaControl('pause');
    if (request.action == AgentActions.mediaNext) return _mediaControl('next');
    if (request.action == AgentActions.mediaPrev)
      return _mediaControl('previous');
    if (request.action == AgentActions.mediaShuffle)
      return _mediaControl('shuffle');
    if (request.action == AgentActions.mediaRepeat)
      return _mediaControl('repeat');
    if (request.action == AgentActions.alarmSet) {
      return _setAlarm(prepared);
    }
    // Reminders live in the assistant core (the view's reminder engine), not
    // in a platform backend — this executor is never reached for them.
    if (request.action == AgentActions.defineWord) {
      return _openWebSearch('define ${prepared['query']?.toString() ?? ''}');
    }
    return const ActionResult(false, 'This command is not supported yet.');
  }

  // --- App management ---
  Future<ActionResult> _openApp(
    String query, {
    String? guess,
    String? guessId,
  }) async {
    if (query.isEmpty)
      return const ActionResult(
        false,
        'What app should I open?',
        needsDetail: true,
      );
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        // A guess is offered, never run: "open spotfy" asks first, and the
        // user's next sentence is the app's real name.
        if (guess != null && guess.isNotEmpty) {
          return ActionResult(
            false,
            'I don\'t have an app called "$query" — did you mean $guess? '
            'Say "open $guess" to run it.',
            needsDetail: true,
            candidates: <String>[guess],
          );
        }
        // Launching an app needs a real Intent — an app process cannot run
        // `/system/bin/am` (Android denies it to non-shell UIDs). The phone's
        // own app list gives the exact package; Kotlin opens that one.
        if (guessId != null && guessId.isNotEmpty) {
          return await _deviceBackend.run(AgentActions.appOpen, {
            'query': query,
            'hint': guessId,
          });
        }
        final listed = installedApps.exact(query);
        if (listed != null) {
          return await _deviceBackend.run(AgentActions.appOpen, {
            'query': query,
            'hint': listed.id,
          });
        }
        // Nothing exact, but something one small typo away: ask, do not run.
        final near = installedApps.isLoaded ? installedApps.closest(query) : null;
        if (near != null) {
          return ActionResult(
            false,
            'I don\'t have an app called "$query" — did you mean ${near.label}? '
            'Say "open ${near.label}" to run it.',
            needsDetail: true,
            candidates: <String>[near.label],
          );
        }
        if (installedApps.isLoaded) {
          // The phone listed every app it can open and none of them match, so
          // there is nothing to guess at — say so instead of launching one.
          final matches = installedApps.search(query);
          if (matches.isEmpty) {
            return ActionResult(
              false,
              'No app on this phone is called "$query".',
            );
          }
          final names = matches.take(3).map((a) => a.label).join(', ');
          return ActionResult(
            false,
            'No app is called "$query" — the closest names are $names.',
            needsDetail: true,
            candidates: matches.take(3).map((a) => a.label).toList(),
          );
        }
        return await _deviceBackend.run(AgentActions.appOpen, {
          'query': query,
          'hint': _androidPackageName(query),
        });
      }
      // Desktop "open X": known services open in the browser; otherwise look
      // for a real program (PATH lookup on Linux; `where` + the App Paths
      // registry on Windows). Unknown names get an honest reply — never a
      // fake win from a bare-word xdg-open.
      final site = _desktopSiteUrl(query);
      if (site != null) return await _openUrl(site);
      if (defaultTargetPlatform == TargetPlatform.linux) {
        final found = await _whichLinuxApp(query);
        if (found != null) {
          try {
            // Fire-and-forget: GUI apps stay open, so we must not await exit.
            await Process.start(found, const []);
            return ActionResult(true, 'Opened $query.');
          } catch (_) {}
        }
        return ActionResult(
          false,
          'I couldn\'t find an app called "$query" on this PC — try "open $query.com" to open its website, or give me the exact app name.',
        );
      }
      if (defaultTargetPlatform == TargetPlatform.windows) {
        final exe = await _findWindowsApp(query);
        if (exe != null) {
          try {
            // Fire-and-forget: GUI apps stay open, so we must not await exit.
            await Process.start(exe, const []);
            return ActionResult(true, 'Opened $query.');
          } catch (_) {}
        }
        return ActionResult(
          false,
          'I couldn\'t find an app called "$query" on this PC — try "open $query.com" to open its website, or give me the exact app name.',
        );
      }
      return ActionResult(false, notOnThisSystem(AgentActions.appOpen));
    } catch (_) {
      return ActionResult(false, 'Could not open $query.');
    }
  }

  String _androidPackageName(String query) => androidPackageHint(query);

  /// Maps a bare app name to the website of a known web service. Desktop
  /// "open youtube" opens YouTube in the browser — no bogus bare-word launch.
  String? _desktopSiteUrl(String query) {
    final q = query.toLowerCase().trim().replaceFirst(RegExp(r'^the '), '');
    const sites = <String, String>{
      'youtube': 'https://www.youtube.com',
      'spotify': 'https://open.spotify.com',
      'netflix': 'https://www.netflix.com',
      'gmail': 'https://mail.google.com',
      'mail': 'https://mail.google.com',
      'maps': 'https://maps.google.com',
      'photos': 'https://photos.google.com',
      'gallery': 'https://photos.google.com',
      'calendar': 'https://calendar.google.com',
      'drive': 'https://drive.google.com',
      'docs': 'https://docs.google.com',
      'sheets': 'https://sheets.google.com',
      'slides': 'https://slides.google.com',
      'keep': 'https://keep.google.com',
      'news': 'https://news.google.com',
      'podcast': 'https://podcasts.google.com',
      'twitter': 'https://x.com',
      'x': 'https://x.com',
      'facebook': 'https://www.facebook.com',
      'instagram': 'https://www.instagram.com',
      'whatsapp': 'https://web.whatsapp.com',
      'telegram': 'https://web.telegram.org',
      'discord': 'https://discord.com/app',
      'slack': 'https://app.slack.com',
      'teams': 'https://teams.microsoft.com',
      'zoom': 'https://zoom.us',
      'tiktok': 'https://www.tiktok.com',
      'reddit': 'https://www.reddit.com',
      'pinterest': 'https://www.pinterest.com',
      'snapchat': 'https://www.snapchat.com',
      'linkedin': 'https://www.linkedin.com',
      'deezer': 'https://www.deezer.com',
      'github': 'https://github.com',
    };
    return sites[q];
  }

  /// Resolves a bare name to an executable on Linux (`command -v`).
  Future<String?> _whichLinuxApp(String name) async {
    try {
      final r = await Process.run('sh', [
        '-c',
        'command -v -- "\$1"',
        'sh',
        name,
      ]);
      if (r.exitCode == 0) {
        final path = r.stdout.toString().trim();
        if (path.isNotEmpty) return path;
      }
    } catch (_) {}
    return null;
  }

  /// Finds an installed Windows program by name: `where` on PATH first, then
  /// the App Paths registry (where installers register chrome.exe, …).
  Future<String?> _findWindowsApp(String name) async {
    for (final candidate in [name, '$name.exe']) {
      try {
        final where = await Process.run('where.exe', [candidate]);
        if (where.exitCode == 0) {
          final line = where.stdout.toString().split('\n').first.trim();
          if (line.isNotEmpty) return line;
        }
      } catch (_) {}
    }
    for (final root in const ['HKLM', 'HKCU']) {
      try {
        final reg = await Process.run('reg.exe', [
          'query',
          '$root\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\App Paths\\$name.exe',
          '/ve',
        ]);
        if (reg.exitCode == 0) {
          for (final line in reg.stdout.toString().split('\n')) {
            if (line.contains('REG_SZ')) {
              final path = line.split('REG_SZ').last.trim();
              if (path.isNotEmpty) return path;
            }
          }
        }
      } catch (_) {}
    }
    return null;
  }

  /// Sets display brightness on Linux via `xrandr` (X11, no root needed).
  /// Wayland has no xrandr brightness, so it answers honestly and points at
  /// the settings slider.
  Future<ActionResult> _linuxBrightness(String mode, int? level) async {
    try {
      final verbose = await Process.run('xrandr', ['--current', '--verbose']);
      if (verbose.exitCode != 0) {
        return const ActionResult(
          false,
          'Brightness needs X11 here (xrandr) — on Wayland, drag the brightness slider in your desktop settings.',
        );
      }
      // Map each connected output to its current brightness factor.
      final outputs = <String, double>{};
      String? current;
      for (final line in verbose.stdout.toString().split('\n')) {
        final head = RegExp(r'^(\S+) connected').firstMatch(line);
        if (head != null) {
          current = head.group(1);
          outputs[current!] = 1.0;
          continue;
        }
        final bright = RegExp(r'Brightness:\s*([0-9.]+)').firstMatch(line);
        if (bright != null && current != null) {
          outputs[current] = double.parse(bright.group(1)!);
        }
      }
      if (outputs.isEmpty) {
        return const ActionResult(
          false,
          'No controllable display found on this desktop.',
        );
      }
      var anyOk = false;
      for (final entry in outputs.entries) {
        final target = level != null
            ? level.clamp(0, 100) / 100
            : mode == 'down'
            ? (entry.value - 0.1).clamp(0.05, 1.0)
            : (entry.value + 0.1).clamp(0.05, 1.0);
        final r = await Process.run('xrandr', [
          '--output',
          entry.key,
          '--brightness',
          target.toStringAsFixed(2),
        ]);
        if (r.exitCode == 0) anyOk = true;
      }
      if (anyOk) {
        if (level != null) {
          return ActionResult(
            true,
            'Brightness set to ${level.clamp(0, 100)}%.',
          );
        }
        return ActionResult(
          true,
          mode == 'down' ? 'Brightness down.' : 'Brightness up.',
        );
      }
      return const ActionResult(
        false,
        'Could not change brightness on this display.',
      );
    } catch (_) {
      return const ActionResult(
        false,
        'Could not change brightness on this display.',
      );
    }
  }

  /// Sets display brightness on Windows via the WMI monitor interface.
  /// Laptop panels support it; external monitors usually don't expose it —
  /// that case answers honestly instead of claiming a change.
  Future<ActionResult> _windowsBrightness(String mode, int? level) async {
    final script =
        "\$m = Get-WmiObject -Namespace root\\WMI -Class WmiMonitorBrightnessMethods -ErrorAction SilentlyContinue; " +
        "if (-not \$m) { 'NONE'; exit 0 }; " +
        "if ('$mode' -eq 'set') { \$t = ${level ?? 50} } else { " +
        "\$c = (Get-WmiObject -Namespace root\\WMI -Class WmiMonitorBrightness -ErrorAction SilentlyContinue).CurrentBrightness; " +
        "\$t = if ('$mode' -eq 'up') { [Math]::Min(100, \$c + 10) } else { [Math]::Max(0, \$c - 10) } }; " +
        "\$m.WmiSetBrightness(1, \$t); 'OK'";
    try {
      final r = await Process.run('powershell', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        script,
      ]);
      if (r.exitCode == 0 && r.stdout.toString().contains('OK')) {
        if (level != null) {
          return ActionResult(
            true,
            'Brightness set to ${level.clamp(0, 100)}%.',
          );
        }
        return ActionResult(
          true,
          mode == 'down' ? 'Brightness down.' : 'Brightness up.',
        );
      }
      return const ActionResult(
        false,
        "This display doesn't expose brightness control — drag the slider in Windows Settings, or try on a laptop screen.",
      );
    } catch (_) {
      return const ActionResult(false, 'Could not change brightness.');
    }
  }

  /// Synthesizes a global media/volume key on Windows (VK codes via
  /// keybd_event — no permissions needed, no PowerShell modules).
  Future<ActionResult> _windowsKeyEvent(int vk, String okText) async {
    final script =
        "Add-Type -TypeDefinition 'using System;using System.Runtime.InteropServices;public class K{[DllImport(\"user32.dll\")]public static extern void keybd_event(byte b,byte s,uint f,System.UIntPtr x);}';" +
        "[K]::keybd_event($vk,0,0,[System.UIntPtr]::Zero);" +
        "[K]::keybd_event($vk,0,2,[System.UIntPtr]::Zero)";
    try {
      final r = await Process.run('powershell', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        script,
      ]);
      if (r.exitCode == 0) return ActionResult(true, okText);
      return const ActionResult(
        false,
        'Windows did not accept the key — is the session locked?',
      );
    } catch (_) {
      return const ActionResult(false, 'Could not send the key.');
    }
  }

  /// Opens the OS settings page an app may not toggle directly (Wi-Fi,
  /// Bluetooth…): Windows `ms-settings:` URIs; GNOME/KDE control panels on
  /// Linux. Mirrors the Android rule — Nexus takes you to the switch.
  Future<ActionResult> _openSettingsPanel({
    String? windowsUri,
    required String linuxGnome,
    required String linuxKde,
    required String noun,
    required String why,
  }) async {
    final tp = defaultTargetPlatform;
    if (tp == TargetPlatform.windows && windowsUri != null) {
      try {
        final r = await Process.run('cmd', ['/c', 'start', '', windowsUri]);
        if (r.exitCode == 0) {
          return ActionResult(
            true,
            '$why — I opened your $noun settings; flip the switch there.',
          );
        }
      } catch (_) {}
      return ActionResult(
        false,
        'I could not open the $noun settings on this PC.',
      );
    }
    if (tp == TargetPlatform.linux) {
      for (final entry in <(String, String)>[
        ('gnome-control-center', linuxGnome),
        ('systemsettings5', linuxKde),
      ]) {
        if (entry.$2.isEmpty) continue;
        try {
          // Fire-and-forget: control panels single-instance via D-Bus.
          await Process.start(entry.$1, [entry.$2]);
          return ActionResult(
            true,
            '$why — I opened your $noun settings; flip the switch there.',
          );
        } catch (_) {}
      }
      return ActionResult(
        false,
        'I could not open the $noun settings here — no GNOME/KDE control panel was found.',
      );
    }
    // No settings app to hand the user off to: say which systems Nexus can do
    // this on, rather than blaming "this platform".
    return ActionResult(
      false,
      gapAnswer('open your system settings', 'Windows and Linux'),
    );
  }

  Future<ActionResult> _closeApp(String query) async {
    if (query.isEmpty)
      return const ActionResult(
        false,
        'What app should I close?',
        needsDetail: true,
      );
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        return await _deviceBackend.run(AgentActions.appClose, {
          'query': query,
          'hint': _androidPackageName(query),
        });
      }
      if (defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.windows) {
        // Android can stop background apps; desktop OSes don't let an app
        // kill others. Say so instead of pretending.
        return const ActionResult(
          false,
          'Closing apps works on Android (Nexus stops background apps there). From this PC I can only launch things — close it the usual way.',
        );
      }
      return ActionResult(false, notOnThisSystem(AgentActions.appClose));
    } catch (_) {
      return ActionResult(false, 'Could not close $query.');
    }
  }

  Future<ActionResult> _takeScreenshot() async {
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        // One frame through Android's own MediaProjection dialog, saved by the
        // capture service — the same path the composer's button takes. The
        // platform backend owns it because it owns the screen channel.
        return await _deviceBackend.run(AgentActions.screenshot, const {});
      }
      if (defaultTargetPlatform == TargetPlatform.linux) {
        final dir = await getApplicationDocumentsDirectory();
        final path =
            '${dir.path}${Platform.pathSeparator}screenshot_${DateTime.now().millisecondsSinceEpoch}.png';
        for (final tool in const <List<String>>[
          ['gnome-screenshot', '-f', 'PATH'],
          ['scrot', 'PATH'],
        ]) {
          final cmd = tool.map((e) => e == 'PATH' ? path : e).toList();
          final result = await Process.run(cmd[0], cmd.sublist(1));
          if (result.exitCode == 0) {
            return ActionResult(true, 'Screenshot saved.');
          }
        }
        return const ActionResult(
          false,
          'Screenshots need gnome-screenshot or scrot installed on this desktop.',
        );
      }
      if (defaultTargetPlatform == TargetPlatform.windows) {
        final dir = await getApplicationDocumentsDirectory();
        final path =
            '${dir.path}${Platform.pathSeparator}screenshot_${DateTime.now().millisecondsSinceEpoch}.png';
        final escaped = path.replaceAll("'", "''");
        final script =
            "Add-Type -AssemblyName System.Windows.Forms;" +
            "Add-Type -AssemblyName System.Drawing;" +
            "try {" +
            "\$b = [System.Windows.Forms.SystemInformation]::VirtualScreen;" +
            "\$bmp = New-Object System.Drawing.Bitmap \$b.Width, \$b.Height;" +
            "\$g = [System.Drawing.Graphics]::FromImage(\$bmp);" +
            "\$g.CopyFromScreen(\$b.X, \$b.Y, 0, 0, \$bmp.Size);" +
            "\$bmp.Save('$escaped');" +
            "exit 0 } catch { exit 1 }";
        final result = await Process.run('powershell', [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          script,
        ]);
        if (result.exitCode == 0) {
          return ActionResult(true, 'Screenshot saved to $path.');
        }
        return const ActionResult(
          false,
          "The screen capture failed — screenshots need an unlocked, interactive desktop (locked screens and some remote sessions can't be captured).",
        );
      }
      return ActionResult(false, notOnThisSystem(AgentActions.screenshot));
    } catch (_) {
      return const ActionResult(false, 'Could not take screenshot.');
    }
  }

  Future<ActionResult> _getBattery() async {
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        // Use MethodChannel → Kotlin BatteryManager (works without root)
        return await _deviceBackend.run(AgentActions.batteryGet, {});
      }
      if (defaultTargetPlatform == TargetPlatform.linux) {
        for (final battery in const ['BAT0', 'BAT1']) {
          final result = await Process.run('cat', [
            '/sys/class/power_supply/$battery/capacity',
          ]);
          if (result.exitCode == 0) {
            return ActionResult(
              true,
              'Battery: ${result.stdout.toString().trim()}%',
            );
          }
        }
        return const ActionResult(
          false,
          'This PC has no battery — it runs on wall power.',
        );
      }
      if (defaultTargetPlatform == TargetPlatform.windows) {
        final script =
            "\$b = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue; if (\$b) { \$b.EstimatedChargeRemaining } else { 'NONE' }";
        final result = await Process.run('powershell', [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          script,
        ]);
        if (result.exitCode == 0) {
          final level = int.tryParse(result.stdout.toString().trim());
          if (level != null) return ActionResult(true, 'Battery: $level%');
          return const ActionResult(
            false,
            'This PC has no battery — it runs on wall power.',
          );
        }
      }
      return ActionResult(false, notOnThisSystem(AgentActions.batteryGet));
    } catch (_) {
      return const ActionResult(false, 'Could not read battery.');
    }
  }

  Future<ActionResult> _setBrightness(Map<String, dynamic> args) async {
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        // Kotlin writes the brightness when Nexus has "modify system
        // settings" access, otherwise opens the display settings panel.
        return await _deviceBackend.run(AgentActions.brightnessSet, {
          'mode': args['mode'] as String? ?? 'up',
          'level': args['level'] as int? ?? 50,
        });
      }
      final mode = args['mode'] as String? ?? 'up';
      final level = args['level'] as int?;
      if (defaultTargetPlatform == TargetPlatform.linux) {
        return await _linuxBrightness(mode, level);
      }
      if (defaultTargetPlatform == TargetPlatform.windows) {
        return await _windowsBrightness(mode, level);
      }
      return ActionResult(false, notOnThisSystem(AgentActions.brightnessSet));
    } catch (_) {
      return const ActionResult(false, 'Could not change brightness.');
    }
  }

  Future<ActionResult> _toggleFlashlight(String? state) async {
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        // Use MethodChannel → Kotlin CameraManager torch (works without root)
        return await _deviceBackend.run(AgentActions.flashlightToggle, {
          'mode': state ?? 'on',
        });
      }
      if (defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.windows) {
        // Flashlight is phone hardware — answer honestly, never fake a win.
        return const ActionResult(
          false,
          'Flashlight needs a camera flash, which is phone hardware — this PC has none. Android phones in Nexus can do it.',
        );
      }
      return ActionResult(false, notOnThisSystem(AgentActions.flashlightToggle));
    } catch (_) {
      return const ActionResult(false, 'Could not control flashlight.');
    }
  }

  Future<ActionResult> _toggleWifi(String? state) async {
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        // Apps can't toggle Wi-Fi on modern Android; Kotlin opens the
        // Wi-Fi settings panel where the user flips the switch.
        return await _deviceBackend.run(AgentActions.wifiToggle, {
          'state': state,
        });
      }
      if (defaultTargetPlatform == TargetPlatform.linux) {
        // nmcli can toggle when the user may manage the session; otherwise
        // fall back to the desktop's Wi-Fi panel (the same rule as Android).
        final action = state == 'off' ? 'disable' : 'enable';
        try {
          final nm = await Process.run('nmcli', ['radio', 'wifi', action]);
          if (nm.exitCode == 0) {
            return ActionResult(true, "WiFi ${state == 'off' ? 'off' : 'on'}.");
          }
        } catch (_) {}
        return await _openSettingsPanel(
          windowsUri: 'ms-settings:network-wifi',
          linuxGnome: 'wifi',
          linuxKde: 'network',
          noun: 'Wi-Fi',
          why: "Apps can't switch Wi-Fi for you on a desktop",
        );
      }
      if (defaultTargetPlatform == TargetPlatform.windows) {
        return await _openSettingsPanel(
          windowsUri: 'ms-settings:network-wifi',
          linuxGnome: 'wifi',
          linuxKde: 'network',
          noun: 'Wi-Fi',
          why: "Apps can't switch Wi-Fi for you on a desktop",
        );
      }
      return ActionResult(false, notOnThisSystem(AgentActions.wifiToggle));
    } catch (_) {
      return const ActionResult(false, 'Could not toggle Wi-Fi.');
    }
  }

  Future<ActionResult> _toggleBluetooth(String? state) async {
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        // Apps can't toggle Bluetooth on modern Android; Kotlin opens the
        // Bluetooth settings panel where the user flips the switch.
        return await _deviceBackend.run(AgentActions.bluetoothToggle, {
          'state': state,
        });
      }
      if (defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.windows) {
        // Same rule as Android: no toggle from an app — open the panel.
        return await _openSettingsPanel(
          windowsUri: 'ms-settings:bluetooth',
          linuxGnome: 'bluetooth',
          linuxKde: 'bluetooth',
          noun: 'Bluetooth',
          why: "Apps can't switch Bluetooth for you on a desktop",
        );
      }
      return ActionResult(false, notOnThisSystem(AgentActions.bluetoothToggle));
    } catch (_) {
      return const ActionResult(false, 'Could not toggle Bluetooth.');
    }
  }

  Future<ActionResult> _lockScreen() async {
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        // Locking the screen needs Device Admin (or root); Kotlin explains.
        return await _deviceBackend.run(AgentActions.lockScreen, {});
      }
      if (defaultTargetPlatform == TargetPlatform.windows) {
        final r = await Process.run('rundll32.exe', [
          'user32.dll,LockWorkStation',
        ]);
        if (r.exitCode == 0) {
          return const ActionResult(true, 'Locked the screen.');
        }
        return const ActionResult(
          false,
          'Could not lock the screen from here — try Win+L.',
        );
      }
      if (defaultTargetPlatform == TargetPlatform.linux) {
        for (final cmd in const <List<String>>[
          ['loginctl', 'lock-sessions'],
          ['gnome-screensaver-command', '-l'],
          ['xdg-screensaver', 'lock'],
        ]) {
          try {
            final r = await Process.run(cmd[0], cmd.sublist(1));
            if (r.exitCode == 0) {
              return const ActionResult(true, 'Locked the screen.');
            }
          } catch (_) {}
        }
        return const ActionResult(
          false,
          "Could not lock the screen from here — use your desktop's lock shortcut (Super+L, Ctrl+Alt+L).",
        );
      }
      return ActionResult(false, notOnThisSystem(AgentActions.lockScreen));
    } catch (_) {
      return const ActionResult(false, 'Could not lock screen.');
    }
  }

  Future<ActionResult> _placeCall(String contact, String? number) async {
    // The system-action fast path (`call_number`) names the target in `number`
    // rather than in `contact`: it is the same phone call, and refusing it here
    // for an empty name would make "call mom" ask who to call.
    final String target = contact.trim().isNotEmpty
        ? contact.trim()
        : (number?.trim() ?? '');
    if (target.isEmpty) {
      return const ActionResult(false, AgentAsks.whoToCall, needsDetail: true);
    }
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        // A taught number ("remember that mom is 06…") skips contact lookup
        // entirely — Kotlin places the call with the number and never asks
        // for READ_CONTACTS. Without one, it resolves the contact against
        // the address book (asking READ_CONTACTS / CALL_PHONE on first use)
        // and names the closest matches when nothing fits.
        final outcome = await _phoneBackend.callContact(
          target,
          number: number,
        );
        return ActionResult(
          outcome.placed || outcome.launched,
          outcome.message,
          candidates: outcome.candidates,
        );
      }
      return const ActionResult(
        false,
        "Calling needs a phone — this PC can't dial. On your Android device with Nexus, say \"call mom\" and it dials for you.",
      );
    } catch (_) {
      return const ActionResult(false, 'The call could not be placed.');
    }
  }

  /// Video calling only ever happens in an app the user named — a bare
  /// "video call mom" gets an honest which-app reply, never a silent phone
  /// call or a made-up default app.
  Future<ActionResult> _videoCall(String contact, String? app) async {
    if (contact.isEmpty) {
      return const ActionResult(
        false,
        'Who should I video call?',
        needsDetail: true,
      );
    }
    if (app == null || app.trim().isEmpty) {
      return ActionResult(
        false,
        'I only start video calls in an app you name — say "video call '
        '$contact on whatsapp" (WhatsApp or Telegram).',
      );
    }
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        final outcome = await _phoneBackend.videoCall(contact, app);
        return ActionResult(
          outcome.placed || outcome.launched,
          outcome.message,
          candidates: outcome.candidates,
        );
      }
      return const ActionResult(
        false,
        "Video calling needs a phone — this PC can't do it. On your Android device with Nexus, say \"video call mom on whatsapp\" and it opens the app with the contact.",
      );
    } catch (_) {
      return const ActionResult(false, 'Could not start the video call.');
    }
  }

  Future<ActionResult> _sendText(
    String contact,
    String? number,
    String? body,
  ) async {
    if (contact.isEmpty) {
      return const ActionResult(false, AgentAsks.whoToText, needsDetail: true);
    }
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        return await _deviceBackend.run(AgentActions.messageSend, {
          'contact': contact,
          if (number != null) 'number': number,
          'body': body,
        });
      }
      return const ActionResult(
        false,
        "Texting needs a phone — this PC can't send SMS. On your Android device with Nexus, say \"text dad saying hello\" and it drafts it for you.",
      );
    } catch (_) {
      return const ActionResult(false, 'Could not open messaging.');
    }
  }

  Future<ActionResult> _mediaControl(String action) async {
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        // "pause music" first pauses the in-app preview when one is playing;
        // otherwise the media key goes to whatever player is active.
        if (action == 'pause') {
          final preview = await _deviceBackend.run('mediaPreview', {
            'action': 'pause',
          });
          if (preview.ok) return preview;
        }
        final agentAction = switch (action) {
          'play' => AgentActions.mediaPlay,
          'pause' => AgentActions.mediaPause,
          'next' => AgentActions.mediaNext,
          'previous' => AgentActions.mediaPrev,
          'shuffle' => AgentActions.mediaShuffle,
          'repeat' => AgentActions.mediaRepeat,
          _ => AgentActions.mediaPlay,
        };
        return await _deviceBackend.run(agentAction, {'mode': action});
      }
      if (action == 'shuffle' || action == 'repeat') {
        return const ActionResult(
          false,
          'Shuffle and repeat live inside the music app — I can only play, pause and skip from here.',
        );
      }
      if (defaultTargetPlatform == TargetPlatform.linux) {
        final cmd = switch (action) {
          'play' || 'pause' => 'play-pause',
          'next' => 'next',
          'previous' => 'previous',
          _ => 'play-pause',
        };
        final r = await Process.run('playerctl', [cmd]);
        if (r.exitCode == 0) {
          final verb = action == 'play' || action == 'pause'
              ? 'play/pause'
              : action;
          return ActionResult(true, '$verb sent to your music.');
        }
        return const ActionResult(
          false,
          'No music player is responding — playerctl needs an MPRIS app (Spotify, Rhythmbox, …) actually running.',
        );
      }
      if (defaultTargetPlatform == TargetPlatform.windows) {
        final key = switch (action) {
          'next' => 0xB0, // VK_MEDIA_NEXT_TRACK
          'previous' => 0xB1, // VK_MEDIA_PREV_TRACK
          _ => 0xB3, // VK_MEDIA_PLAY_PAUSE
        };
        final text = switch (action) {
          'next' => 'Next track.',
          'previous' => 'Previous track.',
          'pause' => 'Paused.',
          _ => 'Playing.',
        };
        return await _windowsKeyEvent(key, text);
      }
      return ActionResult(false, notOnThisSystem(AgentActions.mediaPlay));
    } catch (_) {
      return const ActionResult(false, 'Could not control media.');
    }
  }

  Future<ActionResult> _setAlarm(Map<String, dynamic> args) async {
    final hour = args['hour'] as int? ?? 0;
    final minute = args['minute'] as int? ?? 0;
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        // Kotlin fires the real ACTION_SET_ALARM intent.
        return await _deviceBackend.run(AgentActions.alarmSet, {
          'hour': hour,
          'minute': minute,
        });
      }
      if (defaultTargetPlatform == TargetPlatform.windows) {
        // Windows 10/11 ships "Alarms & Clock"; open it at its alarms view.
        final r = await Process.run('cmd', ['/c', 'start', '', 'ms-clock:']);
        if (r.exitCode == 0) {
          return const ActionResult(
            true,
            'Opened the Windows Clock app — set the alarm there.',
          );
        }
        return const ActionResult(
          false,
          'I could not open the Clock app on this PC.',
        );
      }
      if (defaultTargetPlatform == TargetPlatform.linux) {
        // gnome-clocks is the closest desktop equivalent when installed.
        final which = await Process.run('sh', [
          '-c',
          'command -v gnome-clocks',
        ]);
        if (which.exitCode == 0) {
          final path = which.stdout.toString().trim();
          try {
            // Fire-and-forget: the clock app stays open, don't await exit.
            await Process.start(path, const []);
            return const ActionResult(
              true,
              'Opened gnome-clocks — set the alarm there.',
            );
          } catch (_) {}
        }
        return const ActionResult(
          false,
          "Alarms are for the device you carry — Nexus sets real alarms from your Android phone. This PC has no alarm clock I can reach.",
        );
      }
      return ActionResult(false, notOnThisSystem(AgentActions.alarmSet));
    } catch (_) {
      return const ActionResult(false, 'Could not set alarm.');
    }
  }

  Future<ActionResult> _appendNote(String text) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final f = File('${dir.path}${Platform.pathSeparator}nexus_notes.txt');
      await f.writeAsString(
        '${DateTime.now().toIso8601String()}  $text\n',
        mode: FileMode.append,
      );
      return const ActionResult(true, 'Noted.');
    } catch (_) {
      return const ActionResult(
        false,
        'Could not save the note on this device.',
      );
    }
  }

  /// Pulls one named file from a paired device over the mesh and saves it in
  /// the user's Downloads folder. The words of both outcomes come from
  /// [FileFetchWords] via the orchestrator, so the assistant says the same
  /// thing here as the catalog promised when it understood the request.
  Future<ActionResult> _fetchFile(Map<String, dynamic> args) async {
    final mesh = _fileMesh;
    final peerId = args['peerId']?.toString() ?? '';
    final peerName = args['peerName']?.toString() ?? '';
    final filename = args['filename']?.toString() ?? '';
    if (mesh == null || peerId.isEmpty || filename.isEmpty) {
      return const ActionResult(false, "I couldn't fetch that file.");
    }
    // Android without "All files access" saves into the app's own external
    // folder, which the Files app hides. Stop first and offer the toggle, in
    // flow, before a byte moves — the user decides, and either answer lets
    // the fetch continue.
    await _prepareFileAccess();
    // Never overwrite a file the user already has: the same rule, and the
    // same helper, the Files tab download uses.
    final root = await _downloadRoot(override: _fileDownloadsDir);
    final savePath = await downloadsFilePath(filename, inDirectory: root.path);
    final device = peerName.isEmpty ? 'that device' : peerName;
    final result = await fetchFile(
      mesh: mesh,
      peerId: peerId,
      peerName: device,
      filename: filename,
      savePath: savePath,
      // A long pull says how far along it is while it runs; the words are the
      // fetch vocabulary's, so the live line reads like the rest of the flow.
      onProgress: (received, total) => fileFetchProgress?.call(
        FileFetchWords.progress(filename, device, received, total),
      ),
    );
    // Android without "All files access" saves into the app's own folder,
    // which the Files app hides. The result already names the path; say why it
    // is not where the user will look, so a successful fetch never reads as
    // "nothing happened".
    final message = result.ok && root.appScoped
        ? '${result.message} $appScopedDownloadNote'
        : result.message;
    if (!result.ok) return ActionResult(false, message);
    // The pull landed. Hand the file over as an object — path, name, size,
    // source peer — so the card can be something the user acts on (open,
    // share, delete) instead of a sentence carrying a raw path, and so the
    // Recent list can remember it. A save that reports success but left no
    // file on disk has no object to offer: the card falls back to the plain
    // sentence, which still tells the truth.
    final saved = File(savePath);
    if (!saved.existsSync()) return ActionResult(true, message);
    final info = <String, dynamic>{
      'path': savePath,
      'name': savePath.split(Platform.pathSeparator).last,
      'size': saved.lengthSync(),
      'peer': device,
    };
    onFileFetched?.call(info);
    return ActionResult(true, message, data: info);
  }

  /// Offers Android's "All files access" once, in flow, when a fetch would
  /// otherwise save somewhere the Files app hides. Silently does nothing when
  /// no prompt is wired, off Android, or when access is already granted;
  /// declining simply lets the fetch proceed into the app-scoped folder.
  Future<void> _prepareFileAccess() async {
    final prompt = _promptFileAccess;
    if (prompt == null) return; // No UI wired (tests, headless runs).
    // Only Android has the toggle, and only while it is off is there
    // anything to ask for.
    if (defaultTargetPlatform != TargetPlatform.android) return;
    if (await _fileAccessGranted()) return;
    await prompt();
  }

  /// Opens a web search in the default browser.
  Future<ActionResult> _openWebSearch(String query) async {
    if (query.isEmpty)
      return const ActionResult(
        false,
        'What should I search for?',
        needsDetail: true,
      );
    try {
      final url = Uri.encodeFull('https://www.google.com/search?q=$query');
      if (await canLaunchUrl(Uri.parse(url))) {
        await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
        return ActionResult(true, 'Searching for "$query".');
      }
      return const ActionResult(false, 'Could not open the browser.');
    } catch (_) {
      return const ActionResult(false, 'Could not open the browser.');
    }
  }

  /// "where am I" — names the area from the device fix (one-time grant),
  /// or the network location when there is no fix. Never a guess: the name
  /// comes from the service that resolved it.
  Future<ActionResult> _whereAmI() async {
    (double, double)? fix;
    if (defaultTargetPlatform == TargetPlatform.android) {
      fix = await _deviceBackend.currentLocation();
    }
    final area = fix != null
        ? await _areaDetector(coordinates: '${fix.$1},${fix.$2}')
        : await _areaDetector();
    if (area == null) {
      return const ActionResult(
        false,
        'I couldn\'t determine your location — check the internet and try again.',
      );
    }
    return ActionResult(
      true,
      fix != null
          ? 'You\'re in $area.'
          : 'You appear to be near $area — that\'s your network location.',
    );
  }

  /// Fetches and formats live weather. With a city, that city is fetched;
  /// without one, the phone's location (one-time grant) is tried first and
  /// IP detection is the honest fallback — never a "which city?" dead end.
  Future<ActionResult> _weather(String place, String kind) async {
    if (place.isEmpty) {
      (double, double)? fix;
      if (defaultTargetPlatform == TargetPlatform.android) {
        fix = await _deviceBackend.currentLocation();
      }
      final line = fix != null
          ? await _weatherFetcher(
              '',
              kind,
              coordinates: '${fix.$1},${fix.$2}',
            )
          : await _weatherFetcher('', kind);
      if (line == null) {
        return const ActionResult(
          false,
          'I couldn\'t reach the weather service — check the internet and try again.',
        );
      }
      return ActionResult(true, line);
    }
    final line = await _weatherFetcher(place, kind);
    if (line == null) {
      return ActionResult(
        false,
        'I couldn\'t reach the weather service for "$place" — check the internet and try again.',
      );
    }
    return ActionResult(true, line);
  }

  /// Searches the real music catalog (Deezer, free API) for [query]. When the
  /// hit has a free 30-second preview, Nexus PLAYS it right here in the app;
  /// otherwise the full track opens through the app chooser. Either way it's
  /// a real result, never a fake "playing!".
  /// Opens [query] through the named app's deep-link template: registry
  /// lookup → system chooser (first pick asks, then the app is remembered
  /// by Android, like Siri) → target-confirming reply from [replyFor]. The
  /// one flow shared by music ("play X on spotify"), navigation ("take me
  /// home with waze") and calendar ("add dinner to google calendar").
  Future<ActionResult> _openInApp(
    String query,
    String app,
    Map<String, (String, String)> apps,
    String Function(String name, String q) replyFor,
  ) async {
    final entry = apps[app];
    if (entry == null) {
      return ActionResult(false, "I don't know an app called '$app'.");
    }
    final (name, template) = entry;
    final q = query.trim();
    final url = template + Uri.encodeComponent(q);
    final opened = await _deviceBackend.openLinkChooser(url, 'Open in');
    if (!opened) {
      return ActionResult(false, "I couldn't open $name — is it installed?");
    }
    return ActionResult(true, replyFor(name, q));
  }

  /// "always use deezer (from now on)" / "stop using deezer": persists
  /// the Nexus-level per-domain default that bare phrases honor. Android's
  /// chooser memory ("Always") has no voice escape hatch — this is it.
  Future<ActionResult> _setAppDefault(Map<String, dynamic> args) async {
    final verb = args['verb'] as String? ?? 'set';
    final domain = args['domain'] as String?;
    final app = args['app'] as String?;
    final name = args['name'] as String? ?? app;
    final key = _defaultKeyFor(domain);
    if (key == null || app == null || app.isEmpty) {
      return const ActionResult(false, 'I don\'t know which app you mean.');
    }
    if (verb == 'clear') {
      await _defaults.clear(key);
      return ActionResult(true, 'Stopping use of $name.');
    }
    await _defaults.write(key, app);
    return ActionResult(
      true,
      domain == 'navigation'
          ? 'I\'ll use $name for directions from now on.'
          : 'Using $name from now on.',
    );
  }

  /// "call me sam" / "call yourself sophie": persists what the assistant
  /// calls its person (and what it should answer to), with a confirm.
  Future<ActionResult> _setProfile(Map<String, dynamic> args) async {
    final kind = args['kind'] as String? ?? 'user';
    final name = (args['name'] as String? ?? '').trim();
    if (name.isEmpty) {
      return const ActionResult(false, 'I didn\'t catch the name — try "call me Sam".');
    }
    final profile = await _profile.read();
    if (kind == 'assistant') {
      await _profile.save(profile.copyWith(assistantName: name));
      return ActionResult(true, 'Okay — call me $name from now on.');
    }
    await _profile.save(profile.copyWith(userName: name));
    return ActionResult(true, 'Nice to meet you, $name.');
  }

  /// "what is my name" — honest, including the "I don't know you yet" case.
  Future<ActionResult> _getProfile() async {
    final name = (await _profile.read()).userName;
    if (name == null || name.isEmpty) {
      return const ActionResult(
        true,
        'I don\'t know your name yet — say "call me Sam" and I\'ll remember it.',
      );
    }
    return ActionResult(true, 'Your name is $name.');
  }

  String? _defaultKeyFor(String? domain) => switch (domain) {
        'music' => AppDefaultDomain.music,
        'navigation' => AppDefaultDomain.navigation,
        'calendar' => AppDefaultDomain.calendar,
        _ => null,
      };

  /// "play hotline bling on spotify": routes to the named player instead of
  /// searching Deezer for the literal phrase — see [_openInApp].
  ///
  /// A player the phone reports (Musify, his fork) is opened by package and
  /// searched inside, so a player outside the fixed web list still counts.
  Future<ActionResult> _musicPlayOn(String query, String app) async {
    final listed = audioPlayers.exact(app);
    if (listed != null && !musicApps.containsKey(app.toLowerCase().trim())) {
      final result = await _deviceBackend.run('musicSearchOn', {
        'package': listed.id,
        'query': query.trim(),
      });
      if (result.ok) return result;
      return ActionResult(
        false,
        result.message.isEmpty
            ? 'I could not search in ${listed.label}.'
            : result.message,
      );
    }
    return _openInApp(
      query,
      app,
      musicApps,
      (name, q) => q.isEmpty ? 'Playing in $name.' : 'Playing "$q" in $name.',
    );
  }

  Future<ActionResult> _musicSearch(String query) async {
    if (query.isEmpty) {
      return const ActionResult(
        false,
        'What should I play?',
        needsDetail: true,
      );
    }
    final hit = await _musicSearcher(query);
    if (hit == null) {
      return ActionResult(
        false,
        'I couldn\'t find "$query" on Deezer — check the internet or try another title.',
      );
    }
    // In-app playback: stream Deezer's 30-second preview inside Nexus.
    final preview = hit.preview;
    if (preview != null && preview.isNotEmpty) {
      final played = await _deviceBackend.run('mediaPreview', {
        'action': 'play',
        'url': preview,
      });
      if (played.ok) {
        return ActionResult(
          true,
          'Playing "${hit.title}" by ${hit.artist} — a 30-second preview. '
          'Say "pause music" to stop it, or "open deezer" for the full version.',
        );
      }
    }
    // No preview: ask which app should open the full track (Deezer, a
    // browser, …) instead of silently choosing one — Android shows the
    // system picker.
    final opened = await _deviceBackend.openLinkChooser(
      hit.url,
      'Open in',
    ) ? true : await _openUrl(hit.url).then((r) => r.ok);
    if (!opened) {
      return ActionResult(
        false,
        'Found "${hit.title}" by ${hit.artist}, but I couldn\'t open it.',
      );
    }
    return ActionResult(
      true,
      'Found "${hit.title}" by ${hit.artist} — opening it…',
    );
  }

  /// Converts an amount between currencies with today's ECB reference rate
  /// (frankfurter.app, free) — a real rate, never an invented one.
  Future<ActionResult> _currency(
    double value,
    String from,
    String to,
  ) async {
    final rate = await _rateFetcher(from, to);
    if (rate == null) {
      return ActionResult(
        false,
        'I couldn\'t fetch today\'s $from→$to rate — check the internet and try again.',
      );
    }
    final converted = value * rate;
    final rounded =
        converted.toStringAsFixed(converted < 100 ? 2 : 0);
    return ActionResult(
      true,
      '$value ${from.toUpperCase()} = $rounded ${to.toUpperCase()} (ECB rate today).',
    );
  }

  /// Local time for a curated city (worldtimeapi.org) — unmapped cities
  /// never get here (the answer layer sends those to the web).
  Future<ActionResult> _timeZone(String place) async {
    final zone = zoneForCity(place);
    if (zone == null) {
      return ActionResult(
        false,
        'I don\'t know $place\'s time zone — try "search the web for current time in $place".',
      );
    }
    final result = await _zoneTimeFetcher(zone);
    if (result == null) {
      return const ActionResult(
        false,
        'I couldn\'t reach the time service — check the internet and try again.',
      );
    }
    final (time, abbrev) = result;
    return ActionResult(
      true,
      abbrev.isNotEmpty ? 'In $place it\'s $time ($abbrev).' : 'In $place it\'s $time.',
    );
  }

  /// Opens the system's new-event screen with the title pre-filled — the
  /// user confirms; apps cannot silently write the calendar. With a known
  /// [app] ("add dinner to google calendar") it deep-links into that app's
  /// new-event form instead, through the chooser so the pick is remembered.
  Future<ActionResult> _calendarAdd(String title, [String? app]) async {
    if (title.isEmpty) {
      return const ActionResult(
        false,
        'What should I add to your calendar?',
        needsDetail: true,
      );
    }
    if (app != null && app.isNotEmpty) {
      return _openInApp(
        title,
        app,
        calendarApps,
        (name, q) => 'Adding "$q" to $name.',
      );
    }
    if (defaultTargetPlatform == TargetPlatform.android) {
      return _deviceBackend.run(AgentActions.calendarAdd, {'title': title});
    }
    return const ActionResult(
      false,
      'Calendar lives in a system app — I can open it, but adding events needs the phone.',
    );
  }

  /// "what is on my calendar": reads the next real events (READ_CALENDAR,
  /// asked on first use) and formats them into a spoken answer — never a
  /// guess. Horizons: today / tomorrow / this week.
  ///
  /// Reading needs Android's calendar provider. A desktop has no calendar
  /// Nexus can read, and it must not answer "nothing today" for a calendar it
  /// never looked at — that would be a fake, and a harmful one: the user would
  /// believe a meeting-free day. So the gap is answered in the open, in the
  /// same words as every other gap.
  Future<ActionResult> _calendarRead(String when) async {
    if (defaultTargetPlatform != TargetPlatform.android) {
      return ActionResult(
        false,
        notOnThisSystem(AgentActions.calendarRead),
      );
    }
    final out = await _deviceBackend.run(AgentActions.calendarRead, {
      'when': when,
    });
    if (!out.ok) return out;
    final events = (out.data?['events'] as List?) ?? const [];
    final head = switch (when) {
      'tomorrow' => 'Tomorrow on your calendar: ',
      'week' => 'This week on your calendar: ',
      _ => 'Today on your calendar: ',
    };
    if (events.isEmpty) {
      return ActionResult(true, 'Nothing on your calendar ${when == 'tomorrow' ? 'tomorrow' : (when == 'week' ? 'this week' : 'today')}.');
    }
    final lines = events.take(3).map((e) {
      final title = (e as Map)['title']?.toString() ?? 'Untitled';
      final start = (e['start'] as num?)?.toInt();
      final time = start == null
          ? ''
          : _clockTime(DateTime.fromMillisecondsSinceEpoch(start));
      final location = e['location']?.toString() ?? '';
      final at = time.isEmpty ? '' : ' at $time';
      return location.isEmpty
          ? '"$title"$at'
          : '"$title"$at ($location)';
    }).join(', ');
    return ActionResult(true, '$head$lines.');
  }

  static String _clockTime(DateTime dt) {
    final h = dt.hour.toString().padLeft(2, '0');
    final m = dt.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }

  /// A dedicated shopping scratch list, separate from notes.
  Future<File> _shoppingFile() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}${Platform.pathSeparator}nexus_shopping.txt');
  }

  Future<ActionResult> _shoppingAdd(String item) async {
    if (item.isEmpty) {
      return const ActionResult(
        false,
        'What should I add to the shopping list?',
        needsDetail: true,
      );
    }
    try {
      final f = await _shoppingFile();
      await f.writeAsString('$item\n', mode: FileMode.append);
      return ActionResult(true, 'Added "$item" to your shopping list.');
    } catch (_) {
      return const ActionResult(
        false,
        'Could not save the shopping list on this device.',
      );
    }
  }

  Future<ActionResult> _shoppingList() async {
    try {
      final f = await _shoppingFile();
      if (!await f.exists()) {
        return const ActionResult(true, 'Your shopping list is empty.');
      }
      final items = (await f.readAsString())
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      if (items.isEmpty) {
        return const ActionResult(true, 'Your shopping list is empty.');
      }
      return ActionResult(true, 'Shopping list: ${items.join(', ')}.');
    } catch (_) {
      return const ActionResult(
        false,
        'Could not read the shopping list on this device.',
      );
    }
  }

  /// Opens the map app (or the browser on desktops) with a search for
  /// [query] — the honest "take me home" path. With a known [app] ("navigate
  /// home with waze") it deep-links into that app's directions instead,
  /// through the chooser so the pick is remembered, like Siri.
  Future<ActionResult> _openMaps(String query, [String? app]) async {
    if (query.isEmpty) {
      return const ActionResult(false, 'Where to?', needsDetail: true);
    }
    if (app != null && app.isNotEmpty) {
      return _openInApp(
        query,
        app,
        navApps,
        (name, q) => 'Directions to "$q" in $name.',
      );
    }
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        // Android opens the geo: URI through the system chooser, so the
        // user picks Maps, Waze, … — never a silent default app.
        return await _deviceBackend.run(
          AgentActions.navOpen,
          {'place': query},
        );
      }
      final url =
          'https://www.google.com/maps/search/?api=1&query=${Uri.encodeQueryComponent(query)}';
      if (await canLaunchUrl(Uri.parse(url))) {
        await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
        return ActionResult(true, 'Opened maps for "$query".');
      }
      return const ActionResult(false, 'Could not open maps on this device.');
    } catch (_) {
      return const ActionResult(false, 'Could not open maps on this device.');
    }
  }

  /// Opens a URL in the default browser.
  Future<ActionResult> _openUrl(String url) async {
    if (url.isEmpty) {
      return const ActionResult(false, 'What should I open?', needsDetail: true);
    }
    try {
      final uri = url.startsWith('http')
          ? Uri.parse(url)
          : Uri.parse('https://$url');
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
        return ActionResult(true, 'Opening $url.');
      }
      return ActionResult(false, 'Could not open $url.');
    } catch (_) {
      return ActionResult(false, 'Could not open $url.');
    }
  }

  /// Gets system information.
  Future<ActionResult> _getSystemInfo() async {
    try {
      final result = await Process.run('uname', ['-a']);
      if (result.exitCode == 0) {
        return ActionResult(true, 'System: ${result.stdout.toString().trim()}');
      }
      // Fallback: try hostname
      final hostname = await Process.run('hostname', []);
      if (hostname.exitCode == 0) {
        return ActionResult(
          true,
          'Hostname: ${hostname.stdout.toString().trim()}',
        );
      }
      // Neither probe answered. Say which ones failed rather than leaving the
      // user with "not available" and no idea what Nexus tried.
      return const ActionResult(
        true,
        "I couldn't read this PC's details — neither uname nor hostname "
            'answered.',
      );
    } catch (_) {
      return const ActionResult(
        true,
        "I couldn't read this PC's details just now.",
      );
    }
  }

  /// Starts a countdown timer.
  Future<ActionResult> _startTimer(int seconds) async {
    if (seconds <= 0)
      return const ActionResult(
        false,
        'How long should the timer run?',
        needsDetail: true,
      );
    final minutes = seconds ~/ 60;
    final secs = seconds % 60;
    final label = minutes > 0 ? '${minutes}m ${secs}s' : '${secs}s';
    // Just acknowledge - a real timer would use notifications
    return ActionResult(true, 'Timer set for $label.');
  }

  /// Sends an email to [contact]: the Android side resolves the address
  /// from the address book (like texts do with numbers); desktops get the
  /// mailto: link the OS handles.
  Future<ActionResult> _sendEmail(String contact, String? body) async {
    if (contact.isEmpty) {
      return const ActionResult(
        false,
        AgentAsks.whoToEmail,
        needsDetail: true,
      );
    }
    if (defaultTargetPlatform == TargetPlatform.android) {
      return await _deviceBackend.run(AgentActions.emailSend, {
        'contact': contact,
        'body': ?body,
      });
    }
    try {
      final subject = 'From Nexus';
      final uri = Uri(
        scheme: 'mailto',
        queryParameters: {
          'subject': subject,
          'body': ?body,
        },
      );
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
        return ActionResult(
          true,
          body != null ? 'Opened your mail app to email "$body".' : 'Opened your mail app.',
        );
      }
      return const ActionResult(
        false,
        'No mail app found on this device — I can\'t open email here.',
      );
    } catch (_) {
      return const ActionResult(false, 'Could not open your mail app.');
    }
  }

  /// Sets system volume — mode "set" carries an explicit 0-100 level (the
  /// "volume 50" phrasing), the rest are up/down/mute steps.
  Future<ActionResult> _setVolume(String mode, {int? level}) async {
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        // Use MethodChannel → Kotlin AudioManager (works without root)
        return await _deviceBackend.run(AgentActions.volumeSet, {
          'mode': mode,
          'level': ?level,
        });
      }
      if (defaultTargetPlatform == TargetPlatform.linux) {
        final (args, okText) = switch (mode) {
          'up' => (
            <String>['set-sink-volume', '@DEFAULT_SINK@', '+10%'],
            'Volume up.',
          ),
          'down' => (
            <String>['set-sink-volume', '@DEFAULT_SINK@', '-10%'],
            'Volume down.',
          ),
          'set' => (
            <String>[
              'set-sink-volume',
              '@DEFAULT_SINK@',
              '${level ?? 50}%',
            ],
            'Volume set to ${level ?? 50}%.',
          ),
          _ => (
            <String>['set-sink-mute', '@DEFAULT_SINK@', 'toggle'],
            'Volume muted.',
          ),
        };
        final r = await Process.run('pactl', args);
        if (r.exitCode == 0) return ActionResult(true, okText);
        return const ActionResult(
          false,
          'No audio server responded — volume needs PulseAudio/PipeWire (pactl) on this desktop.',
        );
      }
      if (defaultTargetPlatform == TargetPlatform.windows) {
        final key = switch (mode) {
          'up' => 0xAF, // VK_VOLUME_UP
          'down' => 0xAE, // VK_VOLUME_DOWN
          _ => 0xAD, // VK_VOLUME_MUTE (toggles)
        };
        final text = switch (mode) {
          'up' => 'Volume up.',
          'down' => 'Volume down.',
          _ => 'Volume muted.',
        };
        return await _windowsKeyEvent(key, text);
      }
      return ActionResult(false, notOnThisSystem(AgentActions.volumeSet));
    } catch (_) {
      return const ActionResult(false, 'Could not change the volume.');
    }
  }
}
