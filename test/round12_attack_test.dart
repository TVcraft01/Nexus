// Round-twelve attacks: QR/file-path log leaks, Developer Logs redaction,
// NexusLog prefix/case/split/unclosed-quote handling, open-window punctuation
// variants, reminder hash collisions and backup exclusion checks.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart'
    show
        EventChannel,
        MethodCall,
        MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/device_actions.dart';
import 'package:nexus/core/location_reminders.dart';
import 'package:nexus/core/log_service.dart';
import 'package:nexus/core/nexus_log.dart';
import 'package:nexus/core/open_listen_window.dart';
import 'package:nexus/core/reminder_alarms.dart';
import 'package:nexus/core/system_actions.dart';
import 'package:nexus/core/reminders.dart';
import 'package:nexus/core/wake_background_handler.dart';
import 'package:nexus/mesh/wake_background.dart';
import 'package:nexus/mesh/wake_word.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
        channel: MethodChannel('round12_wake'),
        audio: const EventChannel('round12_wake_audio'),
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
  String? phrase;
  @override
  Future<void> configure(String language) async {}
  @override
  Future<void> playCue() async => events.add('cue');
  @override
  Future<String?> listen() async {
    events.add('listen');
    return phrase;
  }

  @override
  Future<bool> speak(String text) async {
    events.add('speak:$text');
    return true;
  }

  @override
  Future<bool> showOnScreen(String reason) async => true;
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
    SharedPreferences.setMockInitialValues(<String, Object>{});
    LogService.debugReset();
  });

  tearDown(LogService.debugReset);

  group('1. native and Dart logs keep secrets and paths out', () {
    test('QR scanner logs never include raw payload, pairing id or code', () {
      final String source =
          File('lib/ui/scan_qr_page.dart').readAsStringSync();
      expect(source, isNot(contains(r'raw=${')));
      expect(source, isNot(contains('qr.pairingId')));
      expect(source, isNot(contains('qr.code')));
      expect(source, contains('NEXUS scan: code seen format='));
      expect(source, contains('NEXUS scan: v2 qr (request only'));
      expect(source, contains(r'NEXUS scan: camera error ${error.runtimeType}'));
      expect(source, isNot(contains(r'camera error $error')));
    });

    test('native chooser, file URI, screenshot path and gesture direction '
        'logs are generic', () {
      final String activity = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/MainActivity.kt',
      ).readAsStringSync();
      expect(activity, contains('Log.i(TAG, "action chooser opened")'));
      expect(activity, isNot(contains(r'Log.i(TAG, "$done ($title)")')));
      expect(
        activity,
        contains(r'localFileUri failed (${e.javaClass.simpleName})'),
      );
      expect(
        activity,
        isNot(contains(r'localFileUri failed for ${file.path}')),
      );
      expect(activity, isNot(contains(r'file.path}: $e')));

      final String capture = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/ScreenCaptureService.kt',
      ).readAsStringSync();
      expect(
        capture,
        contains(r'Log.i(TAG, "screenshot saved (${file.length()} bytes)")'),
      );
      expect(capture, isNot(contains('screenshot saved: ')));

      final String accessibility = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/NexusAccessibilityService.kt',
      ).readAsStringSync();
      expect(
        accessibility,
        contains('Log.i(TAG, "gesture refused — accessibility service is off")'),
      );
      expect(accessibility, isNot(contains(r'gesture $direction refused')));

      final String actions =
          File('lib/core/system_actions.dart').readAsStringSync();
      expect(actions, isNot(contains("args['direction']} requested")));
      expect(actions, isNot(contains("result.message}")));
    });

    test('error debugPrints in file, transfer, AI and agent paths use types, '
        'not exception text or file paths', () {
      final String transfer =
          File('lib/mesh/file_transfer_service.dart').readAsStringSync();
      for (final String forbidden in <String>[
        'FILE LINK: listener error \$error',
        'FILE LINK: send failed (\$error)',
        'FILE LINK: request failed (\$error)',
        'FILE LINK: could not save (\$error)',
        'FILE LINK: no received folder (\$error)',
        'NEXUS ping: \$error',
        'NEXUS action: \$error',
        'File transfer could not start on port \$port — \$error',
      ]) {
        expect(transfer, isNot(contains(forbidden)), reason: forbidden);
      }
      expect(transfer, contains(r'${error.runtimeType}'));

      final String link = File('lib/core/file_link.dart').readAsStringSync();
      expect(link, isNot(contains(r'could not prepare the file ($error)')));
      expect(link, isNot(contains(r'no outbox folder ($error)')));

      final String localAi =
          File('lib/core/local_ai_service.dart').readAsStringSync();
      expect(localAi, isNot(contains(r'AI: PC failed ($error)')));
      expect(localAi, isNot(contains(r'AI: on-device failed ($error)')));
      expect(localAi, contains(r'AI: PC failed (${error.runtimeType})'));

      final String llama =
          File('lib/core/llama_cpp_backend.dart').readAsStringSync();
      expect(llama, isNot(contains('generation failed (\$e)')));
      expect(llama, isNot(contains('streaming failed (\$e)')));

      for (final String path in <String>[
        'lib/core/agent/agent_store.dart',
        'lib/core/agent/run_log.dart',
      ]) {
        final String source = File(path).readAsStringSync();
        expect(source, isNot(contains(r'${file.path}: $error')), reason: path);
      }

      final String main = File('lib/main_ui.dart').readAsStringSync();
      expect(main, isNot(contains(r'DEVICES: picker failed ($error)')));
      expect(main, isNot(contains(r'PAIR scan: camera error $error')));
    });

    test('Developer Logs capture redacts quotes, chat text and unclosed '
        'quotes', () {
      final LogService log = LogService();
      log.log('NEXUS chat: text private reply');
      log.log('debug said "private words" here');
      log.log('open quote "private tail never closes');
      final String all = log.exportText();
      expect(all, isNot(contains('private reply')));
      expect(all, isNot(contains('private words')));
      expect(all, isNot(contains('private tail')));
      expect(all, contains('NEXUS chat: text [redacted]'));
      expect(all, contains('"[redacted]"'));
      expect(all, contains('[redacted]'));
    });
  });

  group('2. NexusLog prefixes, mixed case, split lines and two writes', () {
    test('routine, listen, swipe, wake and unknown prefixes are gated and '
        'redacted in any case', () {
      for (final String line in <String>[
        'nexus routine: run "private routine" steps=1',
        'Nexus Listen: window action blocked "private command"',
        'NEXUS SWIPE: swipe_left requested "private gesture"',
        'nexus wake: background transcript "private phrase"',
        'NEXUS command: transcript "private unclosed tail',
        'NEXUS command: transcript "multi\nline private speech"',
        'NEXUS chat: text private chat reply',
        'NEXUS clarify: dropped "private clarify"',
        'NEXUS training: heard "private training"',
      ]) {
        NexusLog.line(line);
      }
      // A second write without a diagnostic prefix is a continuation and is
      // dropped, not printed or stored.
      NexusLog.line('private continuation words');
      NexusLog.platformLine('private continuation words');
      NexusLog.platformLine('NEXUS bridge: token=secret');

      final String all = NexusLog.lines.join('\n');
      for (final String secret in <String>[
        'private routine',
        'private command',
        'private gesture',
        'private phrase',
        'private unclosed',
        'private speech',
        'private chat',
        'private clarify',
        'private training',
        'private continuation',
      ]) {
        expect(all, isNot(contains(secret)), reason: secret);
      }
      expect(all, contains('nexus routine: run "[redacted]" steps=1'));
      expect(all, contains('Nexus Listen: window action blocked "[redacted]"'));
      expect(all, contains('NEXUS command: transcript "[redacted]"'));
      expect(all, contains('NEXUS chat: text [redacted]'));
      expect(
        NexusLog.lines.where((String l) => l.contains('private')).length,
        0,
      );
    });

    test('platformLine accepts routine/listen/swipe mixed case and still '
        'drops bridge and random lines', () {
      NexusLog.platformLine('NEXUS ROUTINE: offer "private offer"');
      NexusLog.platformLine('nexus listen: open window answer "private ask"');
      NexusLog.platformLine('NEXUS SWIPE: swipe_up ok');
      NexusLog.platformLine('NEXUS bridge: token=secret');
      NexusLog.platformLine('random log line');
      expect(NexusLog.lines, <String>[
        'NEXUS ROUTINE: offer "[redacted]"',
        'nexus listen: open window answer "[redacted]"',
        'NEXUS SWIPE: swipe_up ok',
      ]);
    });

    test('unclosed quotes in existing prefixes never leak the tail', () {
      NexusLog.line('NEXUS voice: heard "private voice tail');
      NexusLog.line('speech: said "private speech tail');
      NexusLog.line('audio: cue "private audio tail');
      final String all = NexusLog.lines.join('\n');
      for (final String secret in <String>[
        'private voice tail',
        'private speech tail',
        'private audio tail',
      ]) {
        expect(all, isNot(contains(secret)), reason: secret);
      }
    });
  });

  group('3. open-window wake prefix closes on punctuation and markdown', () {
    test('markdown, quotes, dashes and Unicode punctuation all block and '
        'close the window', () async {
      for (final String phrase in <String>[
        '**Nexus open camera**',
        '__Nexus__ open camera',
        '"Nexus open camera"',
        '“Nexus open camera”',
        '«Nexus» open camera',
        '—Nexus open camera',
        '...Nexus: open camera',
        '【Nexus】 open camera',
        '🔒 Nexus open camera',
        'Nexus open camera —',
        'Nexus open camera"',
        'Nexus, open camera...',
        '### Nexus open camera',
      ]) {
        final _FakePlatform platform = _FakePlatform();
        final WakeWordController controller = WakeWordController(
          engine: _FakeEngine(),
          platform: platform,
          cooldown: Duration.zero,
        );
        final _FakeIo io = _FakeIo()..phrase = phrase;
        final _FakeBackend backend = _FakeBackend();
        final BackgroundWakeCoordinator coordinator = BackgroundWakeCoordinator(
          controller: controller,
          io: io,
          handler: WakeBackgroundHandler(
            io: io,
            actions: DeviceSystemActions(backend: backend),
          ),
        );
        addTearDown(() async {
          await platform.incoming.close();
        });
        final OpenListenReply? reply = await coordinator.handleFollowUpNow();
        expect(reply?.blocked, isTrue, reason: phrase);
        expect(backend.calls, isEmpty, reason: phrase);
        expect(coordinator.openWindow.isOpen, isFalse, reason: phrase);
        expect(io.events, contains('speak:Say Nexus first for that.'));
      }
    });

  });

  group('4. reminder and fence hash collisions stay separate', () {
    const String collideA = 'r-rnaxfhvwnc';
    const String collideB = 'r-mk3yr7qemu';

    test('known 31-bit DJB2 collision is still detected', () {
      expect(ReminderAlarms.notificationId(collideA), 4483849);
      expect(ReminderAlarms.notificationId(collideB), 4483849);
      expect(LocationGeofences.notificationId(collideA), 4483849);
      expect(LocationGeofences.notificationId(collideB), 4483849);
    });

    test('two colliding reminders both sync, cancel one leaves the other, '
        'cancel then re-add works', () async {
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
      final DateTime due = DateTime(2026, 12, 26, 9);
      final Reminder a = Reminder(id: collideA, text: 'same text', dueAt: due);
      final Reminder b = Reminder(id: collideB, text: 'same text', dueAt: due);
      await alarms.sync(<Reminder>[a, b]);
      expect(calls.length, 2);
      expect(calls[0].method, 'scheduleReminder');
      expect(calls[1].method, 'scheduleReminder');
      final Map<dynamic, dynamic> first =
          calls[0].arguments as Map<dynamic, dynamic>;
      final Map<dynamic, dynamic> second =
          calls[1].arguments as Map<dynamic, dynamic>;
      expect(first['id'], collideA);
      expect(second['id'], collideB);
      expect(first['notificationId'], 4483849);
      expect(second['notificationId'], 4483849);
      expect(first['text'], 'same text');
      expect(second['text'], 'same text');

      calls.clear();
      await alarms.sync(<Reminder>[
        a,
        Reminder(id: collideB, text: 'same text', dueAt: due, fired: true),
      ]);
      final List<MethodCall> cancels = calls
          .where((MethodCall c) => c.method == 'cancelReminder')
          .toList();
      expect(cancels.single.method, 'cancelReminder');
      expect(
        (cancels.single.arguments as Map<dynamic, dynamic>)['id'],
        collideB,
      );
      expect(
        calls.where((MethodCall c) => c.method == 'scheduleReminder').length,
        1,
        reason: 'the colliding sibling stays scheduled',
      );
      expect(
        (calls
                .firstWhere(
                  (MethodCall c) => c.method == 'scheduleReminder',
                )
                .arguments as Map<dynamic, dynamic>)['id'],
        collideA,
      );

      calls.clear();
      await alarms.sync(<Reminder>[
        a,
        Reminder(id: collideB, text: 'same text', dueAt: due),
      ]);
      final Set<dynamic> reScheduled = <dynamic>{
        for (final MethodCall c in calls)
          if (c.method == 'scheduleReminder')
            (c.arguments as Map<dynamic, dynamic>)['id'],
      };
      expect(reScheduled, <String>{collideA, collideB});
    });

    test('many reminders and repeated same-text reminders all stay distinct',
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
      final DateTime due = DateTime(2026, 12, 26, 9);
      final List<Reminder> many = <Reminder>[
        for (int i = 0; i < 150; i++)
          Reminder(id: 'r-many-$i', text: 'take medicine', dueAt: due),
      ];
      await alarms.sync(many);
      expect(calls.length, 150);
      final Set<String> ids = <String>{
        for (final MethodCall call in calls)
          ((call.arguments as Map<dynamic, dynamic>)['id'] as String),
      };
      expect(ids.length, 150);
      final Set<int> notificationIds = <int>{
        for (final MethodCall call in calls)
          ((call.arguments as Map<dynamic, dynamic>)['notificationId'] as int),
      };
      expect(notificationIds.length, greaterThan(140));
    });

    test('place fences with colliding ids sync and remove independently', () async {
      final List<MethodCall> calls = <MethodCall>[];
      const MethodChannel channel = MethodChannel('dev.nexus.nexus/location');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        calls.add(call);
        return null;
      });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final LocationGeofences fences = LocationGeofences();
      final LocationReminder a = LocationReminder(
        id: collideA,
        what: 'buy milk',
        whereQuery: 'store',
        placeName: 'Store',
        lat: 1,
        lng: 2,
      );
      final LocationReminder b = LocationReminder(
        id: collideB,
        what: 'buy milk',
        whereQuery: 'store',
        placeName: 'Store',
        lat: 3,
        lng: 4,
      );
      await fences.sync(<LocationReminder>[a, b]);
      expect(calls.single.method, 'syncLocationGeofences');
      final List<dynamic> synced =
          (calls.single.arguments as Map<dynamic, dynamic>)['fences'] as List<dynamic>;
      expect(synced.length, 2);
      expect((synced[0] as Map<dynamic, dynamic>)['id'], collideA);
      expect((synced[1] as Map<dynamic, dynamic>)['id'], collideB);
      expect((synced[0] as Map<dynamic, dynamic>)['notificationId'], 4483849);
      expect((synced[1] as Map<dynamic, dynamic>)['notificationId'], 4483849);

      calls.clear();
      await fences.sync(<LocationReminder>[a]);
      final MethodCall removed = calls.firstWhere(
        (MethodCall c) => c.method == 'removeLocationGeofences',
      );
      expect(
        (removed.arguments as Map<dynamic, dynamic>)['ids'],
        <String>[collideB],
      );
      final MethodCall kept = calls.firstWhere(
        (MethodCall c) => c.method == 'syncLocationGeofences',
      );
      final List<dynamic> still =
          (kept.arguments as Map<dynamic, dynamic>)['fences'] as List<dynamic>;
      expect(still.length, 1);
      expect((still.single as Map<dynamic, dynamic>)['id'], collideA);
    });

    test('native alarm, notification and fence identity include the reminder '
        'id, not only the hash', () {
      final String alarms = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/ReminderAlarms.kt',
      ).readAsStringSync();
      expect(alarms, contains('ID_KEY_PREFIX = "id:"'));
      expect(alarms, contains('storageKey(id, notificationId)'));
      expect(alarms, contains('shownKey(id, notificationId)'));
      expect(alarms, contains('data = Uri.parse('));
      expect(alarms, contains('nexus://reminder-alarm/'));
      expect(alarms, contains('nexus://reminder-tap/'));
      expect(alarms, contains('manager.notify(tag, notificationId, notification)'));
      expect(alarms, contains('fun loadReminder(\n            context: Context,\n            id: String,\n            notificationId: Int,\n        )'));
      expect(alarms, contains('savedId != id'));
      expect(alarms, contains('savedId != id) continue'));
      expect(alarms, contains('cancelOtherIds(activity, id, notificationId)'));
      expect(alarms, contains('if (savedId == id)'));

      final String location = File(
        'android/app/src/main/kotlin/dev/nexus/nexus/LocationReminders.kt',
      ).readAsStringSync();
      expect(location, contains('nexus://location-fence/'));
      expect(location, contains('data = Uri.parse('));
      expect(location, contains('KEY_FENCE_PREFIX + id'));
    });
  });

  group('5. backup rules still exclude every private native store', () {
    test('all private files and prefs stay out of both backup configs', () {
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
          '<exclude domain="file" path="nexus.log" />',
          '<exclude domain="file" path="attachments" />',
          '<exclude domain="file" path="app_flutter/attachments" />',
          '<exclude domain="file" path="nexus" />',
          '<exclude domain="root" path="app_flutter" />',
          '<exclude domain="sharedpref" path="FlutterSecureStorageConfiguration:nexus.xml" />',
        ]) {
          expect(rules, contains(tag), reason: '$path missing $tag');
        }
      }
    });
  });
}
