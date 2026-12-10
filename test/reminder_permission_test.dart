// The iPhone's half of a reminder, checked without a phone.
//
// What decides whether a reminder rings with Nexus closed is the notification
// permission, so the four answers iOS gives are checked as the app receives
// them, and the Android side of the same object is checked to call nothing at
// all — a permission ask there would be a change to how reminders already work.
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/reminder_alarms.dart';
import 'package:nexus/core/reminders.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // The one channel both phones answer.
  const MethodChannel channel = MethodChannel('dev.nexus.nexus/reminders');
  late List<MethodCall> calls;

  /// Answers the channel the way the bridge would, and records every call.
  void mockBridge(Object? Function(MethodCall call) answer) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (MethodCall call) async {
          calls.add(call);
          return answer(call);
        });
  }

  setUp(() {
    calls = <MethodCall>[];
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('on the iPhone', () {
    test('the four notification answers become the four states', () async {
      for (final (String word, ReminderPermission expected) in <
        (String, ReminderPermission)
      >[
        ('granted', ReminderPermission.granted),
        ('denied', ReminderPermission.denied),
        ('notDetermined', ReminderPermission.notAsked),
        ('something else', ReminderPermission.unknown),
      ]) {
        calls = <MethodCall>[];
        mockBridge((MethodCall _) => word);
        expect(await ReminderAlarms().permission(), expected, reason: word);
        expect(calls.single.method, 'reminderPermission');
      }
    });

    test('only "granted" counts as able to ring', () {
      expect(ReminderPermission.granted.canRing, isTrue);
      for (final ReminderPermission other in <ReminderPermission>[
        ReminderPermission.denied,
        ReminderPermission.notAsked,
        ReminderPermission.unknown,
      ]) {
        expect(other.canRing, isFalse, reason: '$other');
      }
    });

    test('the ask answers what the phone answered', () async {
      mockBridge((MethodCall _) => true);
      expect(await ReminderAlarms().requestPermission(), isTrue);
      expect(calls.single.method, 'requestReminderPermission');

      calls = <MethodCall>[];
      mockBridge((MethodCall _) => false);
      expect(await ReminderAlarms().requestPermission(), isFalse);
    });

    test('a missing bridge is "unknown", never a silent "yes"', () async {
      // No mock at all: the channel has no handler on this side.
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      final ReminderAlarms alarms = ReminderAlarms();
      expect(await alarms.permission(), ReminderPermission.unknown);
      expect(await alarms.requestPermission(), isFalse);
      // Scheduling stays silent, as it is everywhere without a bridge.
      await alarms.sync(<Reminder>[
        Reminder(id: 'r1', text: 'call Sam', dueAt: DateTime(2026, 12, 10, 8)),
      ]);
    });

    test('the Settings button asks for the Nexus page', () async {
      mockBridge((MethodCall _) => null);
      await ReminderAlarms().openNotificationSettings();
      expect(calls.single.method, 'openNotificationSettings');
    });
  });

  group('everywhere else', () {
    test('Android asks nothing and is never told it cannot ring', () async {
      for (final TargetPlatform platform in <TargetPlatform>[
        TargetPlatform.android,
        TargetPlatform.linux,
      ]) {
        debugDefaultTargetPlatformOverride = platform;
        calls = <MethodCall>[];
        mockBridge((MethodCall call) => fail('${call.method} on $platform'));

        final ReminderAlarms alarms = ReminderAlarms();
        expect(await alarms.permission(), ReminderPermission.granted);
        expect(await alarms.requestPermission(), isTrue);
        await alarms.openNotificationSettings();
        expect(calls, isEmpty, reason: '$platform');
      }
    });
  });

  group('the schedule a phone receives', () {
    test('carries the reminder id, its words and its moment', () async {
      mockBridge((MethodCall _) => null);
      final DateTime due = DateTime(2026, 12, 10, 8);
      final ReminderAlarms alarms = ReminderAlarms();

      await alarms.sync(<Reminder>[
        Reminder(id: 'r-1', text: 'take the bins out', dueAt: due),
      ]);

      final MethodCall call = calls.single;
      expect(call.method, 'scheduleReminder');
      // The id is what iOS cancels by, and what the in-app post reuses, so one
      // reminder can never become two notifications.
      expect(call.arguments['id'], 'r-1');
      expect(call.arguments['text'], 'take the bins out');
      expect(call.arguments['notificationId'], ReminderAlarms.notificationId('r-1'));
      expect(call.arguments['triggerAtMillis'], due.millisecondsSinceEpoch);
    });

    test('a reminder that left the list is cancelled by its id', () async {
      mockBridge((MethodCall _) => null);
      final ReminderAlarms alarms = ReminderAlarms();
      await alarms.sync(<Reminder>[
        Reminder(id: 'r-1', text: 'a', dueAt: DateTime(2026, 12, 10, 8)),
      ]);

      calls = <MethodCall>[];
      await alarms.sync(<Reminder>[]);

      expect(calls.single.method, 'cancelReminder');
      expect(calls.single.arguments['id'], 'r-1');
    });
  });
}
