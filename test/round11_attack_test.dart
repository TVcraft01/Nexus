// Round-eleven attacks: strict voice challenge edge cases, open-window command
// injection, private speech in logs/debugPrint/wake reasons, clipboard
// fail-closed clearing, private text in location fence intents, reminder
// fire/cancel ids, and Android backup exclusions for native private stores.
import 'dart:async';
import 'dart:io';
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
import 'package:nexus/core/open_listen_window.dart';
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
        channel: const MethodChannel('round11_wake'),
        audio: const EventChannel('round11_wake_audio'),
      );
  @override
  Stream<dynamic> audioStream() => const Stream<dynamic>.empty();
  @override
  Future<bool> start() async => true;
  @override
  Future<void> stop() async {}
}

class _FakeIo implements WakeBackgroundIo {
  final List<String?> listenQueue = <String?>[];
  final List<String> events = <String>[];
  @override
  Future<void> configure(String language) async {}
  @override
  Future<void> playCue() async {}
  @override
  Future<String?> listen() async =>
      listenQueue.isEmpty ? null : listenQueue.removeAt(0);
  @override
  Future<bool> speak(String text) async {
    events.add('speak:$text');
    return true;
  }

  @override
  Future<bool> showOnScreen(String reason) async {
    events.add('ui:$reason');
    return true;
  }

  @override
  Future<ActionResult> deviceAction(
    String action,
    Map<String, dynamic> args,
  ) async {
    events.add('device:$action');
    return const ActionResult(true, 'Battery at 82%.');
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    NexusLog.resetForTest();
    NexusClipboard.debugUseNativeChannel = false;
    Reminders.nowOverride = null;
  });

  tearDown(() {
    NexusClipboard.debugUseNativeChannel = false;
    Reminders.nowOverride = null;
  });

  group('1. voice challenge: look-alikes, split frames, open window', () {
    test('homophones, split words, unicode look-alikes, zero-width and long '
        'text all fail', () {
      for (final String wanted in kVoiceChallengeWords) {
        expect(voiceChallengeMatches(wanted, wanted), isTrue);
        expect(voiceChallengeMatches('  ${wanted.toUpperCase()}! ', wanted),
            isTrue);
        expect(voiceChallengeMatches('$wanted.', wanted), isTrue);
        expect(voiceChallengeMatches('$wanted\u200b', wanted), isFalse,
            reason: 'zero-width suffix');
        expect(voiceChallengeMatches('$wanted😀', wanted), isFalse,
            reason: 'emoji suffix');
        expect(voiceChallengeMatches('$wanted\u00a0', wanted), isTrue);
        expect(voiceChallengeMatches('ámber', wanted), isFalse);
        expect(voiceChallengeMatches('аmber', wanted), isFalse,
            reason: 'Cyrillic a look-alike');
        expect(voiceChallengeMatches('ａｍｂｅｒ', wanted), isFalse,
            reason: 'full-width letters');
        expect(voiceChallengeMatches('am ber', wanted), isFalse);
        expect(voiceChallengeMatches('$wanted $wanted', wanted), isFalse);
        expect(voiceChallengeMatches('$wanted ${'x' * 90}', wanted), isFalse);
        expect(voiceChallengeMatches('', wanted), isFalse);
        expect(voiceChallengeMatches(null, wanted), isFalse);
        expect(voiceChallengeMatches(wanted, ''), isFalse);
      }
      expect(voiceChallengeMatches('amber', 'silver'), isFalse);
      expect(voiceChallengeMatches('AmBeR', 'amber'), isTrue);
    });

    test('direct follow-up commands starting with Nexus are refused in the '
        'open window, never run', () async {
      for (final String phrase in <String>[
        'Nexus open camera',
        'Nexus, open camera',
        'NEXUS\nopen camera',
        'nexus: open camera',
        'nexus\topen camera',
      ]) {
        final _FakePlatform platform = _FakePlatform();
        final WakeWordController controller = WakeWordController(
          engine: _FakeEngine(),
          platform: platform,
          cooldown: Duration.zero,
        );
        final _FakeIo io = _FakeIo()..listenQueue.add(phrase);
        final _FakeBackend backend = _FakeBackend();
        final BackgroundWakeCoordinator coordinator = BackgroundWakeCoordinator(
          controller: controller,
          io: io,
          handler: WakeBackgroundHandler(
            io: io,
            actions: DeviceSystemActions(backend: backend),
          ),
        );
        final OpenListenReply? reply = await coordinator.handleFollowUpNow();
        expect(reply?.blocked, isTrue, reason: phrase);
        expect(backend.calls, isEmpty, reason: phrase);
        expect(coordinator.openWindow.isOpen, isFalse, reason: phrase);
        expect(io.events, contains('speak:Say Nexus first for that.'));
      }
      final OpenListenReply amber =
          await OpenListenWindow().answer('amber');
      expect(amber.blocked, isTrue);
    });

    test('private wake reasons are not sent to native logs or the screen',
        () async {
      final String handler =
          File('lib/core/wake_background_handler.dart').readAsStringSync();
      expect(handler, isNot(contains(r'Send "$pcText" to your PC')));
      expect(handler, isNot(contains(r'Answer "${plan.phrase}"')));
      expect(handler, contains("'Send to PC'"));
      expect(handler, contains("'Answer chat'"));

      final String service = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/WakeWordService.kt',
      ).readAsStringSync();
      expect(service, contains('Log.i(TAG, "wake: screen brought up")'));
      expect(service, isNot(contains('wake: screen brought up — \$reason')));
      final String activity = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/MainActivity.kt',
      ).readAsStringSync();
      expect(
        activity,
        contains('Log.i(TAG, "wake: screen on, app waits for unlock")'),
      );
      expect(
        activity,
        isNot(contains('wake: screen on, app waits for unlock — \$reason')),
      );
    });
  });

  group('2. logs: routine, listen and error-detail leaks close', () {
    test('NexusLog redacts routine names, open-window phrases and error '
        'details', () {
      for (final String line in <String>[
        'NEXUS routine: offer "private doctor appointment routine"',
        'NEXUS routine: run "private doctor appointment routine" steps=2',
        'NEXUS listen: open window answer "private question words" kind=time',
        'NEXUS listen: window action blocked "private command words"',
        'NEXUS chat: error kind=http detail=path /secret/diary.pdf text',
      ]) {
        NexusLog.line(line);
      }
      final String all = NexusLog.lines.join('\n');
      for (final String secret in <String>[
        'doctor appointment',
        'private question',
        'private command',
        'secret/diary.pdf',
      ]) {
        expect(all, isNot(contains(secret)), reason: secret);
      }
      expect(all, contains('NEXUS routine: offer "[redacted]"'));
      expect(all, contains('NEXUS routine: run "[redacted]" steps=2'));
      expect(all, contains('NEXUS chat: error kind=http detail=[redacted]'));
      expect(all, contains('NEXUS listen: window action blocked "[redacted]"'));
    });

    test('debugPrint path/name leaks are removed in file, attachment, vision '
        'and reminder fast paths', () {
      final String home = File('lib/ui/home_tab.dart').readAsStringSync();
      expect(home, contains("'FAST: reminder \${split == null ? 'needs time' : 'set'} in '"));
      expect(home, isNot(contains("split == null ? 'needs time' : split.\$1")));
      expect(
        home,
        isNot(contains('could not remove the discarded file (\$error)')),
      );

      final String main = File('lib/main_ui.dart').readAsStringSync();
      expect(main, isNot(contains("FILES: share failed (\$error)")));
      expect(main, isNot(contains("FILES: delete failed (\$error)")));
      expect(main, isNot(contains("FILES: AI sort failed (\$error)")));
      expect(main, contains('FILES: delete failed (\${error.runtimeType})'));

      final String vision =
          File('lib/core/vision_ai_service.dart').readAsStringSync();
      expect(vision, isNot(contains('could not prepare \$source')));
      expect(vision, contains('could not prepare the photo'));

      final String attachments =
          File('lib/core/attachments.dart').readAsStringSync();
      expect(attachments, isNot(contains('could not keep the \${kind.noun} (\$error)')));
      expect(attachments, isNot(contains('could not clear attachments (\$error)')));
      expect(attachments, contains('error.runtimeType'));
    });
  });

  group('3. clipboard: failure clears old content without a plain secret', () {
    Future<({bool result, List<String> methods, int platformCalls})> runCase(
      Future<Object?> Function(MethodCall call)? handler,
      String text,
    ) async {
      NexusClipboard.debugUseNativeChannel = true;
      final List<String> methods = <String>[];
      int platformCalls = 0;
      final TestDefaultBinaryMessenger messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(NexusClipboard.debugChannel, (
        MethodCall call,
      ) async {
        methods.add(call.method);
        if (call.method == 'clearClipboard') return true;
        return handler == null ? null : handler(call);
      });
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
      return (result: result, methods: methods, platformCalls: platformCalls);
    }

    test('wrong type, false, null, throw and huge payload call clearClipboard '
        'and never touch plain Clipboard', () async {
      final List<({bool result, List<String> methods, int platformCalls})>
          cases = <({bool result, List<String> methods, int platformCalls})>[
        await runCase((MethodCall c) async => false, 'PRIVATE-1234'),
        await runCase((MethodCall c) async => null, 'PRIVATE-1234'),
        await runCase((MethodCall c) async => 1, 'PRIVATE-1234'),
        await runCase(
          (MethodCall c) async =>
              throw PlatformException(code: 'failed', message: 'binder'),
          'x' * 2000000,
        ),
      ];
      for (final c in cases) {
        expect(c.result, isFalse);
        expect(c.methods, contains('clearClipboard'));
        expect(c.platformCalls, 0, reason: 'no plain secret fallback');
      }
      final native = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/MainActivity.kt',
      ).readAsStringSync();
      expect(native, contains('raw !is String || raw.length > 200_000'));
      expect(native, contains('clearPrimaryClip'));
      expect(native, contains('call.method == "clearClipboard"'));
      expect(native, contains('clearClip()'));
      expect(native, isNot(contains('clipboard: sensitive write failed: \${e.message}')));
    });

    test('successful write does not clear', () async {
      final TestDefaultBinaryMessenger messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final List<String> methods = <String>[];
      NexusClipboard.debugUseNativeChannel = true;
      messenger.setMockMethodCallHandler(NexusClipboard.debugChannel, (
        MethodCall call,
      ) async {
        methods.add(call.method);
        return true;
      });
      addTearDown(() {
        NexusClipboard.debugUseNativeChannel = false;
        messenger.setMockMethodCallHandler(NexusClipboard.debugChannel, null);
      });
      expect(await NexusClipboard.setSensitiveText('PRIVATE-1234'), isTrue);
      expect(methods, <String>['setSensitiveText']);
    });
  });

  group('4. reminders: two at one minute, ids, private fence text', () {
    test('two reminders at the same minute both fire once in the engine', () {
      final DateTime due = DateTime(2026, 12, 25, 9, 30);
      Reminders.nowOverride = () => due;
      final ReminderEngine engine = ReminderEngine();
      engine.seed(<String>[
        '{"id":"r-one","text":"first private note","dueAt":"2026-12-25T09:30:00.000"}',
        '{"id":"r-two","text":"second private note","dueAt":"2026-12-25T09:30:00.000"}',
      ]);
      final List<String> fired = <String>[];
      engine.onFired = (Reminder r) => fired.add(r.id);
      engine.check();
      expect(fired, <String>['r-one', 'r-two']);
      expect(engine.reminders.every((Reminder r) => r.fired), isTrue);
      fired.clear();
      engine.check();
      expect(fired, isEmpty, reason: 'spent reminders never fire twice');
    });

    test('notification ids are pinned DJB2, not runtime String.hashCode', () {
      final String source =
          File('lib/core/reminder_alarms.dart').readAsStringSync();
      expect(source, contains('var hash = 5381;'));
      expect(source, isNot(contains('id.hashCode & 0x7fffffff')));
      for (final Reminder r in <Reminder>[
        Reminder(
          id: 'r-cancel-1',
          text: 'take medicine',
          dueAt: DateTime(2026, 12, 25, 9),
        ),
        Reminder(
          id: 'r-cancel-2',
          text: 'take medicine',
          dueAt: DateTime(2026, 12, 25, 9),
        ),
      ]) {
        expect(ReminderAlarms.notificationId(r.id), isNonNegative);
      }
      expect(
        ReminderAlarms.notificationId('r-cancel-1'),
        ReminderAlarms.notificationId('r-cancel-1'),
      );
    });

    test('location fence intents carry no private text and read it from app '
        'storage at fire time', () {
      final String location = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/LocationReminders.kt',
      ).readAsStringSync();
      expect(location, contains('KEY_FENCE_PREFIX'));
      expect(location, contains('fun rememberFence'));
      expect(location, contains('fun loadFence'));
      expect(location, contains('fun forgetFence'));
      expect(location, contains('LocationReminders.loadFence(context, id)'));
      expect(location, contains('LocationReminders.forgetFence(context, id)'));
      expect(location, isNot(contains('putExtra("what"')));
      expect(location, isNot(contains('putExtra("placeName"')));
      expect(location, contains('fence.notificationId'));
      expect(location, contains('ReminderReceiver.showNotification('));
      expect(location, isNot(contains('intent.getStringExtra("what")')));
      expect(location, isNot(contains('intent.getStringExtra("placeName")')));
    });

    test('stale notification tap carries only the id; notification content '
        'stays generic', () {
      final String alarms = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/ReminderAlarms.kt',
      ).readAsStringSync();
      expect(alarms, contains('putExtra("nexus_reminder_id", reminderId)'));
      expect(alarms, isNot(contains('putExtra("text"')));
      expect(alarms, contains('val generic = "You have a reminder."'));
      expect(alarms, contains('.setContentText(generic)'));
      expect(alarms, isNot(contains('setContentText(text)')));
    });
  });

  group('5. weakest untouched area: Android backup of private native data', () {
    test('both backup rule files exclude native reminder stores, log and '
        'attachments', () {
      for (final String path in <String>[
        'android/app/src/main/res/xml/backup_rules.xml',
        'android/app/src/main/res/xml/data_extraction_rules.xml',
      ]) {
        final String rules = File(path).readAsStringSync();
        for (final String tag in <String>[
          '<exclude domain="sharedpref" path="nexus_reminders.xml" />',
          '<exclude domain="sharedpref" path="nexus_location_reminders.xml" />',
          '<exclude domain="sharedpref" path="nexus_reminders_shown.xml" />',
          '<exclude domain="external" path="nexus.log" />',
          '<exclude domain="file" path="attachments" />',
          '<exclude domain="file" path="app_flutter/attachments" />',
        ]) {
          expect(rules, contains(tag), reason: '$path missing $tag');
        }
      }
      final String location = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/LocationReminders.kt',
      ).readAsStringSync();
      expect(location, contains('const val PREFS = "nexus_location_reminders"'));
    });
  });
}
