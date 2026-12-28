// Round-ten attacks: strict voice challenge, open-window challenge bypass,
// log/PC-log redaction, clipboard fail-closed hardening, reminder cancel and
// no-private-text alarm intents, and the exported-component surface.
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/services.dart'
    show
        EventChannel,
        MethodCall,
        MethodChannel,
        PlatformException,
        SystemChannels;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/device_actions.dart';
import 'package:nexus/core/nexus_clipboard.dart';
import 'package:nexus/core/nexus_log.dart';
import 'package:nexus/core/reminder_alarms.dart';
import 'package:nexus/core/reminders.dart';
import 'package:nexus/core/system_actions.dart';
import 'package:nexus/core/voice_challenge.dart';
import 'package:nexus/core/wake_background_handler.dart';
import 'package:nexus/mesh/wake_background.dart';
import 'package:nexus/mesh/wake_word.dart';

class _FakeEngine implements WakeWordEngine {
  @override
  Future<bool> init() async => true;
  @override
  void processAudio(Int16List chunk) {}
  @override
  bool get isActivated => false;
  @override
  void destroy() {}
}

class _FakePlatform extends WakeWordPlatform {
  _FakePlatform()
    : super(
        channel: const MethodChannel('round10_wake'),
        audio: const EventChannel('round10_wake_audio'),
      );
  final StreamController<dynamic> incoming =
      StreamController<dynamic>.broadcast();
  @override
  Stream<dynamic> audioStream() => incoming.stream;
  @override
  Future<bool> start() async => true;
  @override
  Future<void> stop() async {}
}

class _FakeIo implements WakeBackgroundIo {
  final List<String> events = <String>[];
  final List<String?> listenQueue = <String?>[];
  @override
  Future<void> configure(String language) async {}
  @override
  Future<void> playCue() async => events.add('cue');
  @override
  Future<String?> listen() async {
    events.add('listen');
    return listenQueue.isEmpty ? null : listenQueue.removeAt(0);
  }

  @override
  Future<bool> speak(String text) async {
    events.add('speak:$text');
    return true;
  }

  @override
  Future<bool> showOnScreen(String reason) async => true;
  @override
  Future<ActionResult> deviceAction(String action, Map<String, dynamic> a) async {
    events.add('device:$action');
    if (action == 'battery') {
      return const ActionResult(true, 'Battery at 82%.');
    }
    return const ActionResult(true, 'Done.');
  }
}

class _FakeBackend extends DeviceActionBackend {
  final List<String> calls = <String>[];
  @override
  Future<ActionResult> run(String action, Map<String, dynamic> args) async {
    calls.add(action);
    return const ActionResult(true, 'Done.');
  }
}

class _Harness {
  _Harness._(
    this.coordinator,
    this.controller,
    this.io,
    this.backend,
    this.logs,
    this.platform,
  );
  final BackgroundWakeCoordinator coordinator;
  final WakeWordController controller;
  final _FakeIo io;
  final _FakeBackend backend;
  final List<String> logs;
  final _FakePlatform platform;

  static Future<_Harness> start({
    required List<String?> answers,
    String Function()? challengeGenerator,
    Duration openWindowDuration = const Duration(minutes: 2),
    DateTime Function()? clock,
    Future<void> Function(Duration)? pause,
    Duration openIdlePause = const Duration(milliseconds: 10),
  }) async {
    final _FakePlatform platform = _FakePlatform();
    final WakeWordController controller = WakeWordController(
      engine: _FakeEngine(),
      platform: platform,
      cooldown: Duration.zero,
    );
    final _FakeIo io = _FakeIo()..listenQueue.addAll(answers);
    final _FakeBackend backend = _FakeBackend();
    final List<String> logs = <String>[];
    final BackgroundWakeCoordinator coordinator = BackgroundWakeCoordinator(
      controller: controller,
      io: io,
      handler: WakeBackgroundHandler(
        io: io,
        actions: DeviceSystemActions(
          backend: backend,
          clock: () => DateTime(2026, 12, 24, 10),
        ),
      ),
      settle: Duration.zero,
      challengeGenerator: challengeGenerator,
      log: logs.add,
      openWindowDuration: openWindowDuration,
      clock: clock,
      pause: pause,
      openIdlePause: openIdlePause,
    );
    addTearDown(() async {
      await coordinator.stop();
      await platform.incoming.close();
    });
    expect(await coordinator.start(), isTrue);
    return _Harness._(
      coordinator,
      controller,
      io,
      backend,
      logs,
      platform,
    );
  }
}

Future<void> _clipCase(
  Future<Object?> Function(MethodCall call)? handler,
  bool expected, {
  String text = 'PRIVATE-1234',
}) async {
  NexusClipboard.debugUseNativeChannel = true;
  int platformCalls = 0;
  final TestDefaultBinaryMessenger messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(NexusClipboard.debugChannel, handler);
  messenger.setMockMethodCallHandler(SystemChannels.platform, (
    MethodCall call,
  ) async {
    if (call.method.startsWith('Clipboard.')) platformCalls++;
    return null;
  });
  addTearDown(() {
    NexusClipboard.debugUseNativeChannel = false;
    messenger.setMockMethodCallHandler(NexusClipboard.debugChannel, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });
  final bool result = await NexusClipboard.setSensitiveText(text);
  expect(result, expected);
  expect(platformCalls, 0, reason: 'no plain clipboard fallback');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    NexusLog.resetForTest();
    NexusClipboard.debugUseNativeChannel = false;
  });

  tearDown(() {
    NexusClipboard.debugUseNativeChannel = false;
  });

  group('1. voice challenge: strict, fresh, one answer only', () {
    test('hidden phrase, two words, repeat and huge transcript all fail', () {
      for (final String wanted in kVoiceChallengeWords) {
        expect(voiceChallengeMatches(wanted, wanted), isTrue);
        expect(voiceChallengeMatches('  ${wanted.toUpperCase()}! ', wanted),
            isTrue);
        expect(voiceChallengeMatches('say $wanted please', wanted), isFalse);
        expect(voiceChallengeMatches('the $wanted alert', wanted), isFalse);
        expect(voiceChallengeMatches('$wanted $wanted', wanted), isFalse);
        expect(voiceChallengeMatches('$wanted copper', wanted), isFalse);
        expect(
          voiceChallengeMatches(kVoiceChallengeWords.join(' '), wanted),
          isFalse,
        );
        expect(
          voiceChallengeMatches('$wanted ${'x' * 10000}', wanted),
          isFalse,
        );
        expect(voiceChallengeMatches(wanted, wanted), isTrue);
      }
      expect(voiceChallengeMatches('', 'amber'), isFalse);
      expect(voiceChallengeMatches(null, 'amber'), isFalse);
      expect(voiceChallengeMatches('amber', ''), isFalse);
      expect(voiceChallengeMatches('amberjack', 'amber'), isFalse);
      expect(voiceChallengeMatches('amber', 'silver'), isFalse);
    });

    test('deck never repeats a word in a row and never reuses the last of a '
        'round as the first of the next', () {
      final VoiceChallengeDeck deck = VoiceChallengeDeck(Random(11));
      String? previous;
      for (int round = 0; round < 25; round++) {
        final Set<String> seen = <String>{};
        for (int i = 0; i < kVoiceChallengeWords.length; i++) {
          final String word = deck.next();
          expect(word, isNot(previous));
          expect(seen.add(word), isTrue);
          previous = word;
        }
        expect(seen, kVoiceChallengeWords.toSet());
      }
    });

    test('hidden phrase, long answer and whole deck are refused by wake', () async {
      for (final String answer in <String>[
        'please say amber',
        'amber copper',
        'amber amber',
        'amber ${'x' * 10000}',
        kVoiceChallengeWords.join(' '),
      ]) {
        final _Harness h = await _Harness.start(
          answers: <String?>[answer, 'set an alarm for 7am'],
          challengeGenerator: () => 'amber',
        );
        await h.coordinator.handleWakeNow();
        expect(h.logs.join('\n'), contains('challenge not answered'));
        expect(h.logs.join('\n'), isNot(contains('background transcript')));
        expect(h.backend.calls, isEmpty, reason: answer);
      }
    });

    test('answering twice in one wake does not add a second command slot',
        () async {
      final _Harness h = await _Harness.start(
        answers: <String?>['amber', 'amber', 'open camera'],
        challengeGenerator: () => 'amber',
      );
      await h.coordinator.handleWakeNow();
      expect(h.backend.calls, isEmpty);
      expect(
        h.logs.where((String l) => l.contains('background transcript')).length,
        1,
      );
    });

    test('an answer from an aborted wake cannot be reused on the next wake',
        () async {
      final Iterator<String> generator = <String>[
        'silver',
        'amber',
        'amber',
      ].iterator;
      final _Harness h = await _Harness.start(
        answers: <String?>[
          null, // aborted first wake
          'silver', // previous answer on the amber wake
          'amber', // right answer on the next amber wake
          'set an alarm for 7am',
        ],
        challengeGenerator: () {
          generator.moveNext();
          return generator.current;
        },
      );
      await h.coordinator.handleWakeNow();
      expect(h.logs.join('\n'), contains('challenge not answered'));
      await h.coordinator.handleWakeNow();
      expect(h.backend.calls, isEmpty);
      expect(h.logs.join('\n'), contains('challenge not answered'));
      await h.coordinator.handleWakeNow();
      expect(h.backend.calls, <String>['alarm.set']);
      final String all = h.logs.join('\n');
      expect(all, contains('background transcript [redacted]'));
      expect(all, isNot(contains('set an alarm')));
    });

    test('home and assistant screens take a fresh deck word and clear it on '
        'refusal/abort', () {
      final String home = File('lib/ui/home_tab.dart').readAsStringSync();
      expect(home, contains('_wakeChallenges.next()'));
      expect(home, contains('_wakeChallenge = null'));
      expect(home, contains('wake.requiresVoiceChallenge'));
      final String assistant =
          File('lib/ui/assistant_view.dart').readAsStringSync();
      expect(assistant, contains('_wakeChallenges.next()'));
      expect(assistant, contains('_wakeChallenge = null'));
      expect(assistant, contains('wake.requiresVoiceChallenge'));
    });
  });

  group('2. logs: every spoken/chat/command line is redacted', () {
    test('NexusLog redacts quoted speech, chat previews, partials and secrets',
        () {
      final List<String> lines = <String>[
        'NEXUS command: answer "yes" picked=Chrome',
        'NEXUS command: "open my private diary" -> phone action open_app',
        'NEXUS clarify: cancelled by "no"',
        'NEXUS clarify: dropped "secret reply" by reply guard',
        'NEXUS clarify: voice answer "private words" -> "answer"',
        'NEXUS chat: request "my private chat text" model=m endpoint=local '
            'surface=chat',
        'NEXUS chat: text my private chat reply',
        'NEXUS training: speech check "line" heard "secret words" matched=1/2 ok',
        'NEXUS wake: background transcript "open camera"',
        'mic:partial secret answer',
      ];
      for (final String line in lines) {
        NexusLog.line(line);
      }
      final String all = NexusLog.lines.join('\n');
      for (final String secret in <String>[
        'yes',
        'private diary',
        'secret reply',
        'private words',
        'my private chat text',
        'my private chat reply',
        'secret words',
        'open camera',
        'secret answer',
      ]) {
        expect(all, isNot(contains(secret)), reason: secret);
      }
      expect(all, contains('answer "[redacted]" picked=Chrome'));
      expect(all, contains('NEXUS chat: text [redacted]'));
      expect(all, contains('mic:partial [redacted]'));
      expect(
        NexusLog.lines.where((String l) => l.contains('[redacted]')).length,
        lines.length,
      );

      NexusLog.line('NEXUS voice: voiceprint=0.123 token=abc Bearer xyz');
      final String last = NexusLog.lines.last;
      expect(last, isNot(contains('0.123')));
      expect(last, isNot(contains('abc')));
      expect(last, isNot(contains('xyz')));
      expect(last, isNot(contains('Bearer xyz')));
    });

    test('open-window, training and PC log paths do not print spoken words', () {
      final String open = File('lib/core/open_listen_window.dart')
          .readAsStringSync();
      expect(open, isNot(contains(r'"$said"'.replaceAll(r'\"', '"'))));
      expect(open, contains('window action blocked [redacted]'));
      expect(open, contains('open window answer [redacted] kind='));

      final String settings =
          File('lib/ui/settings_tab.dart').readAsStringSync();
      expect(settings, isNot(contains(r'heard "${heard ?? '.replaceAll(r'\"', '"'))));
      expect(settings, isNot(contains(r'"$phrase"'.replaceAll(r'\"', '"'))));

      final String pc = File('nexus_rust_ui/src/pc_voice.rs').readAsStringSync();
      expect(pc, contains('pub fn redact_spoken_text'));
      expect(pc, contains('redact_spoken_text(line)'));
      expect(pc, isNot(contains('println!("SPOKEN: {text}")')));
      expect(pc, isNot(contains('println!("SPOKEN: {spoken}")')));
      final String app = File('nexus_rust_ui/src/app.rs').readAsStringSync();
      expect(app, contains('pc_voice::redact_spoken_text(line)'));
      expect(app, isNot(contains('question \\"{}\\" listening=')));
      expect(app, isNot(contains('NEXUS proactive: offer \\"{line}\\"')));
    });
  });

  group('3. clipboard stays fail-closed on hostile payloads', () {
    test('missing, throwing, false, null, wrong types and huge payload fail',
        () async {
      await _clipCase(null, false);
      await _clipCase(
        (MethodCall call) async =>
            throw PlatformException(code: 'failed', message: 'no channel'),
        false,
      );
      for (final Object? reply in <Object?>[
        false,
        null,
        'true',
        1,
        <String, Object?>{},
      ]) {
        await _clipCase((MethodCall call) async => reply, false);
      }
      await _clipCase(
        (MethodCall call) async =>
            throw PlatformException(code: 'too_large', message: 'binder'),
        false,
        text: 'x' * 2000000,
      );
      await _clipCase(
        (MethodCall call) async => false,
        false,
        text: 'x' * 2000000,
      );
    });

    test('no code writes a plain clipboard outside NexusClipboard, and no '
        'Copied snackbar is shown on failure', () {
      final List<File> dartFiles = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((File f) => f.path.endsWith('.dart'))
          .toList();
      for (final File file in dartFiles) {
        if (file.path.endsWith('nexus_clipboard.dart')) continue;
        final String source = file.readAsStringSync();
        expect(
          source,
          isNot(contains('Clipboard.setData')),
          reason: file.path,
        );
      }
      final String mainActivity = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/MainActivity.kt',
      ).readAsStringSync();
      expect(mainActivity, contains('raw !is String || raw.length > 200_000'));
      expect(mainActivity, contains('result.success(false)'));
      final String home = File('lib/ui/home_tab.dart').readAsStringSync();
      expect(home, contains("'Could not copy.'"));
      expect(home, contains('ok ? context.tr(kNexusCopied)'));
      expect(home, contains("ok\n"));
    });
  });

  group('4. reminders: cancel uses the real id and alarm intents carry no text',
      () {
    test('sync cancel sends both id and notificationId; notifyNow sends both',
        () async {
      final List<MethodCall> calls = <MethodCall>[];
      const MethodChannel channel = MethodChannel('dev.nexus.nexus/reminders');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        calls.add(call);
        return null;
      });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final ReminderAlarms alarms = ReminderAlarms();
      final Reminder pending = Reminder(
        id: 'r-cancel-1',
        text: 'take medicine',
        dueAt: DateTime(2026, 12, 25, 9),
      );
      await alarms.sync(<Reminder>[pending]);
      expect(calls.last.method, 'scheduleReminder');
      final Map<dynamic, dynamic> schedule =
          calls.last.arguments as Map<dynamic, dynamic>;
      expect(schedule['id'], 'r-cancel-1');
      expect(
        schedule['notificationId'],
        ReminderAlarms.notificationId('r-cancel-1'),
      );
      expect(schedule['text'], 'take medicine');

      final Reminder spent = Reminder(
        id: 'r-cancel-1',
        text: 'take medicine',
        dueAt: pending.dueAt,
        fired: true,
      );
      await alarms.sync(<Reminder>[spent]);
      expect(calls.last.method, 'cancelReminder');
      final Map<dynamic, dynamic> cancel =
          calls.last.arguments as Map<dynamic, dynamic>;
      expect(cancel['id'], 'r-cancel-1');
      expect(
        cancel['notificationId'],
        ReminderAlarms.notificationId('r-cancel-1'),
        reason: 'native cancel needs the real notification id, not 0',
      );

      calls.clear();
      await alarms.notifyNow(pending);
      expect(calls.single.method, 'showReminderNotification');
      final Map<dynamic, dynamic> fired =
          calls.single.arguments as Map<dynamic, dynamic>;
      expect(fired['id'], 'r-cancel-1');
      expect(
        fired['notificationId'],
        ReminderAlarms.notificationId('r-cancel-1'),
      );
    });

    test('native reminder alarm intent has no private text, cancel checks the '
        'saved id too, and firing cancels the pending alarm', () {
      final String alarms = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/ReminderAlarms.kt',
      ).readAsStringSync();
      expect(alarms, isNot(contains('putExtra("text"')));
      expect(alarms, contains('fun loadReminder('));
      expect(alarms, contains('ReminderAlarms.loadReminder(context, intentId, notificationId)'));
      expect(alarms, contains('cancelAlarm(activity, notificationId, id)'));
      expect(alarms, contains('if (savedId == id)'));
      expect(alarms, contains('for (target in targets)'));
      expect(alarms, isNot(contains('ReminderReceiver.dismiss(activity, target)')));
      expect(alarms, isNot(contains('ReminderReceiver.dismiss(activity, notificationId)')));
      expect(alarms, contains('fun rescheduleAll(context: Context)'));
      expect(alarms, contains('SHOWN_PREFS = "nexus_reminders_shown"'));
      expect(alarms, contains('if (!isShown(activity, id, notificationId))'));
      expect(
        alarms,
        contains('triggerAtMillis <= System.currentTimeMillis() + 500L'),
      );
      expect(alarms, contains('"You have a reminder."'));
      expect(alarms, isNot(contains('setContentText(text)')));

      final String service = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/WakeWordService.kt',
      ).readAsStringSync();
      expect(service, contains('ReminderAlarms.rescheduleAll(context)'));
      expect(
        service.contains('action != Intent.ACTION_BOOT_COMPLETED'),
        isTrue,
      );
      expect(
        service.contains('action != Intent.ACTION_MY_PACKAGE_REPLACED'),
        isTrue,
      );
    });
  });

  group('5. exported components stay closed', () {
    test('manifest keeps internal receivers/services/provider unexported and '
        'only the documented components exported', () {
      final String manifest =
          File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      expect(manifest, isNot(contains('android:scheme="nexus"')));
      for (final String receiver in <String>[
        'WakeWordSilenceReceiver',
        'ReminderReceiver',
        'LocationFenceReceiver',
      ]) {
        final RegExp entry = RegExp(
          '<receiver\\s+android:name="\\.$receiver"[^>]*>',
          dotAll: true,
        );
        expect(entry.hasMatch(manifest), isTrue, reason: receiver);
        expect(entry.firstMatch(manifest)!.group(0), contains('exported="false"'));
      }
      for (final String service in <String>[
        'NexusSyncService',
        'ScreenCaptureService',
        'WakeWordService',
      ]) {
        final RegExp entry = RegExp(
          '<service\\s+android:name="\\.$service"[^>]*>',
          dotAll: true,
        );
        expect(entry.hasMatch(manifest), isTrue, reason: service);
        expect(entry.firstMatch(manifest)!.group(0), contains('exported="false"'));
      }
      expect(
        RegExp(
          r'<provider\s+[^>]*android:authorities="\$\{applicationId\}\.updater"'
          r'[^>]*>',
          dotAll: true,
        ).firstMatch(manifest)!.group(0),
        contains('exported="false"'),
      );
      expect(
        RegExp(
          '<service\\s+android:name="\\.NexusAccessibilityService"[^>]*>',
          dotAll: true,
        ).firstMatch(manifest)!.group(0),
        contains('BIND_ACCESSIBILITY_SERVICE'),
      );
      // The boot receiver is exported so Android delivers boot/update, but
      // its code ignores every other action.
      final RegExp boot = RegExp(
        '<receiver\\s+android:name="\\.WakeWordBootReceiver"[^>]*>',
        dotAll: true,
      );
      expect(boot.hasMatch(manifest), isTrue);
      expect(manifest, contains('BOOT_COMPLETED'));
      expect(manifest, contains('MY_PACKAGE_REPLACED'));
      expect(manifest, contains('USE_EXACT_ALARM'));
    });
  });

  group('6. weakest area: open follow-up window cannot skip the challenge', () {
    test('a wake-prefixed command in the open window is blocked and closes it',
        () async {
      DateTime now = DateTime(2026, 12, 24, 10);
      final _Harness h = await _Harness.start(
        answers: <String?>[
          'amber',
          'what time is it',
          'what is the battery',
          'Nexus open camera',
        ],
        challengeGenerator: () => 'amber',
        clock: () => now,
        pause: (Duration d) async {
          now = now.add(d);
        },
        openIdlePause: const Duration(seconds: 30),
      );
      await h.coordinator.handleWakeNow();
      final Stopwatch watch = Stopwatch()..start();
      while (h.coordinator.openWindow.isOpen &&
          watch.elapsed < const Duration(seconds: 2)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(h.backend.calls, isEmpty,
          reason: 'open camera in the open window must not run');
      expect(
        h.io.events.where((String e) => e.startsWith('speak:Opening')),
        isEmpty,
      );
      expect(
        h.io.events,
        contains('speak:Battery at 82%.'),
        reason: 'normal open-window questions still work',
      );
      expect(
        h.io.events,
        contains('speak:Say Nexus first for that.'),
        reason: 'wake-prefixed command is refused without the challenge',
      );
      expect(h.coordinator.openWindow.isOpen, isFalse);
      expect(h.logs.join('\n'), isNot(contains('open camera')));
      expect(h.controller.running, isTrue, reason: 're-armed for a real wake');
    });

    test('a wake-prefixed command via handleFollowUpNow is also blocked',
        () async {
      final _Harness h = await _Harness.start(
        answers: <String?>['Nexus open camera'],
        challengeGenerator: () => 'amber',
      );
      final reply = await h.coordinator.handleFollowUpNow();
      expect(reply?.blocked, isTrue);
      expect(h.backend.calls, isEmpty);
      expect(h.coordinator.openWindow.isOpen, isFalse);
      expect(h.io.events, contains('speak:Say Nexus first for that.'));
    });
  });
}
