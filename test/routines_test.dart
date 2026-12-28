// Routines: noticing repeated actions, naming them, offering once, running
// only on request, answering "last time" honestly, and surviving a restart.
import 'dart:io';

import 'package:flutter/services.dart'
    show MethodCall, MethodChannel, TestDefaultBinaryMessengerBinding;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/nexus_log.dart';
import 'package:nexus/core/reminder_alarms.dart';
import 'package:nexus/core/reminders.dart';
import 'package:nexus/core/routines.dart';
import 'package:nexus/core/store.dart';

Future<({Routines routines, NexusStore store})> openRoutines(
  String path, {
  DateTime Function()? clock,
  RoutineAlarmScheduler? scheduler,
}) async {
  final NexusStore store = NexusStore(explicitPath: path);
  await store.load();
  final Routines routines = Routines(
    store: store,
    clock: clock,
    alarmScheduler: scheduler,
  );
  await routines.ensureLoaded();
  return (routines: routines, store: store);
}

Future<void> recordDay(
  Routines routines, {
  required DateTime day,
  int alarmHour = 7,
  int alarmMinute = 10,
  int leaveMinute = 38,
  int busMinute = 50,
  int shiftMinutes = 0,
}) async {
  final DateTime start = DateTime(
    day.year,
    day.month,
    day.day,
    7,
    alarmMinute + shiftMinutes,
  );
  await routines.recordAction(
    'set_alarm',
    <String, dynamic>{'hour': alarmHour, 'minute': alarmMinute},
    at: start,
    label: 'Alarm set.',
  );
  await routines.recordAction(
    'leave',
    <String, dynamic>{'for': 'ski'},
    at: DateTime(day.year, day.month, day.day, 7, leaveMinute + shiftMinutes),
    label: 'Left for ski.',
  );
  await routines.recordAction(
    'open_app',
    <String, dynamic>{'app_name': 'Bus'},
    at: DateTime(day.year, day.month, day.day, 7, busMinute + shiftMinutes),
    label: 'Opened Bus.',
  );
}

class _FakeAlarmScheduler implements RoutineAlarmScheduler {
  _FakeAlarmScheduler({this.events});
  final List<(int, int)> scheduled = <(int, int)>[];
  final List<String>? events;

  @override
  Future<bool> schedule({
    required int hour,
    required int minute,
    required DateTime now,
    String? label,
  }) async {
    scheduled.add((hour, minute));
    events?.add('alarm');
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('detecting routines', () {
    late Directory dir;
    late String path;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('nexus_routines');
      path = '${dir.path}/state.json';
      NexusLog.resetForTest();
      Routines.resetForTest();
    });
    tearDown(() {
      Routines.resetForTest();
      NexusLog.resetForTest();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    test('same sequence on fewer than 3 days is not a routine', () async {
      final data = await openRoutines(path);
      final Routines routines = data.routines;
      // Two Mondays with the same ski morning.
      await recordDay(routines, day: DateTime(2026, 12, 7));
      await recordDay(routines, day: DateTime(2026, 12, 14));
      expect(routines.routines, isEmpty);
    });

    test('start times 20 minutes apart still match across 3 days', () async {
      final data = await openRoutines(path);
      final Routines routines = data.routines;
      await recordDay(routines, day: DateTime(2026, 12, 7), shiftMinutes: 0);
      await recordDay(routines, day: DateTime(2026, 12, 14), shiftMinutes: 20);
      await recordDay(routines, day: DateTime(2026, 12, 21), shiftMinutes: 0);
      expect(routines.routines, hasLength(1));
      expect(routines.routines.single.steps, hasLength(3));
    });

    test('start times 1 hour apart do not match', () async {
      final data = await openRoutines(path);
      final Routines routines = data.routines;
      await recordDay(routines, day: DateTime(2026, 12, 7), shiftMinutes: 0);
      await recordDay(routines, day: DateTime(2026, 12, 14), shiftMinutes: 60);
      await recordDay(routines, day: DateTime(2026, 12, 21), shiftMinutes: 120);
      expect(routines.routines, isEmpty);
    });

    test('naming uses the content: ski morning, school morning, sleep alarm', () async {
      final data = await openRoutines(path);
      final Routines routines = data.routines;
      for (final DateTime day in <DateTime>[
        DateTime(2026, 12, 7),
        DateTime(2026, 12, 14),
        DateTime(2026, 12, 21),
      ]) {
        await recordDay(routines, day: day);
      }
      expect(routines.routines.single.name, 'ski morning');

      final List<RoutineStep> school = <RoutineStep>[
        const RoutineStep(
          action: 'alarm_set',
          params: <String, dynamic>{'hour': 6, 'minute': 30},
        ),
        const RoutineStep(
          action: 'app_open',
          params: <String, dynamic>{'app_name': 'School Bus'},
          label: 'school',
        ),
      ];
      expect(
        routineNameFrom(school, <DateTime>[DateTime(2026, 12, 7, 6, 30)]),
        'school morning',
      );

      const RoutineStep sleep = RoutineStep(
        action: 'alarm_set',
        params: <String, dynamic>{'hour': 22, 'minute': 30},
      );
      expect(
        routineNameFrom(<RoutineStep>[sleep], <DateTime>[
          DateTime(2026, 12, 7, 22, 30),
        ]),
        'sleep alarm',
      );
    });

    test('offer line names the leave time, weekday, and steps', () async {
      final data = await openRoutines(path);
      final Routines routines = data.routines;
      for (final DateTime day in <DateTime>[
        DateTime(2026, 12, 7),
        DateTime(2026, 12, 14),
        DateTime(2026, 12, 21),
      ]) {
        await recordDay(routines, day: day);
      }
      final Routine routine = routines.routines.single;
      expect(
        routine.offerLine(),
        'You leave for ski at 7:38 on Mondays. '
        'Want me to do your alarm and bus again?',
      );
    });

    test('a no or never is stored and not offered again', () async {
      final data = await openRoutines(path);
      final Routines routines = data.routines;
      for (final DateTime day in <DateTime>[
        DateTime(2026, 12, 7),
        DateTime(2026, 12, 14),
        DateTime(2026, 12, 21),
      ]) {
        await recordDay(routines, day: day);
      }
      expect(routines.routines.single.decision, RoutineDecision.none);
      final String? line = await routines.offerDue(
        now: DateTime(2026, 12, 28, 7, 10),
      );
      expect(line, contains('Want me to do your alarm and bus again?'));
      expect(
        NexusLog.lines,
        contains('NEXUS routine: offer "[redacted]"'),
      );
      final RoutineReply? never = await routines.answerOffer(
        'never',
        now: DateTime(2026, 12, 28, 7, 10),
      );
      expect(never?.decision, RoutineDecision.never);
      expect(
        routines.routines.single.decision,
        RoutineDecision.never,
      );
      expect(
        await routines.offerDue(now: DateTime(2027, 1, 4, 7, 10)),
        isNull,
        reason: 'never is stored and not asked again',
      );

      // Restart: the decision is still never.
      final data2 = await openRoutines(path);
      expect(
        data2.routines.routines.single.decision,
        RoutineDecision.never,
      );
      expect(
        await data2.routines.offerDue(now: DateTime(2027, 1, 11, 7, 10)),
        isNull,
      );
    });

    test('later asks again; no also stops asking', () async {
      final data = await openRoutines(path);
      final Routines routines = data.routines;
      for (final DateTime day in <DateTime>[
        DateTime(2026, 12, 7),
        DateTime(2026, 12, 14),
        DateTime(2026, 12, 21),
      ]) {
        await recordDay(routines, day: day);
      }
      await routines.offerDue(now: DateTime(2026, 12, 28, 7, 10));
      final RoutineReply? later = await routines.answerOffer(
        'later',
        now: DateTime(2026, 12, 28, 7, 10),
      );
      expect(later?.decision, RoutineDecision.later);
      expect(
        await routines.offerDue(now: DateTime(2027, 1, 4, 7, 10)),
        isNotNull,
        reason: 'later allows the next offer',
      );
      final RoutineReply? no = await routines.answerOffer(
        'no',
        now: DateTime(2027, 1, 4, 7, 10),
      );
      expect(no?.decision, RoutineDecision.declined);
      expect(
        await routines.offerDue(now: DateTime(2027, 1, 11, 7, 10)),
        isNull,
      );
    });
  });

  group('running and answering', () {
    late Directory dir;
    late String path;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('nexus_routines_run');
      path = '${dir.path}/state.json';
      NexusLog.resetForTest();
      Routines.resetForTest();
    });
    tearDown(() {
      Routines.resetForTest();
      NexusLog.resetForTest();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    Future<({Routines routines, NexusStore store})> withSkiRoutine({
      RoutineAlarmScheduler? scheduler,
    }) async {
      final data = await openRoutines(path, scheduler: scheduler);
      for (final DateTime day in <DateTime>[
        DateTime(2026, 12, 7),
        DateTime(2026, 12, 14),
        DateTime(2026, 12, 21),
      ]) {
        await recordDay(data.routines, day: day);
      }
      return data;
    }

    test('spoken run executes steps in order and logs it; detection runs nothing', () async {
      final List<String> events = <String>[];
      final _FakeAlarmScheduler scheduler = _FakeAlarmScheduler(events: events);
      final data = await withSkiRoutine(scheduler: scheduler);
      final Routines routines = data.routines;
      routines.stepRunner = (RoutineStep step) async {
        events.add(step.action);
        if (step.action == 'leave') {
          return RoutineStepResult(true, step.label ?? 'leave');
        }
        return const RoutineStepResult(true, 'bus opened');
      };
      expect(routines.routines, hasLength(1));
      expect(scheduler.scheduled, isEmpty, reason: 'detection never runs');
      expect(events, isEmpty);

      final RoutineReply? reply = await routines.handleUtterance(
        'do my ski morning again',
        now: DateTime(2026, 12, 28, 7, 10),
      );
      expect(reply?.ran, isTrue);
      expect(reply?.text, contains('Done:'));
      expect(reply?.text, contains('alarm 07:10'));
      expect(reply?.text, contains('Left for ski'));
      expect(reply?.text, contains('bus opened'));
      expect(scheduler.scheduled, hasLength(1));
      expect(scheduler.scheduled.single, (7, 10));
      expect(events, <String>['alarm', 'leave', 'app_open']);
      expect(routines.routines.single.decision, RoutineDecision.none);
      expect(
        NexusLog.lines,
        contains('NEXUS routine: run "[redacted]" steps=3'),
      );
    });

    test('yes to an offer runs the routine; no offer runs on its own', () async {
      final _FakeAlarmScheduler scheduler = _FakeAlarmScheduler();
      final data = await withSkiRoutine(scheduler: scheduler);
      final Routines routines = data.routines;
      routines.stepRunner = (RoutineStep step) async =>
          const RoutineStepResult(true, 'bus opened');
      await routines.offerDue(now: DateTime(2026, 12, 28, 7, 10));
      expect(scheduler.scheduled, isEmpty, reason: 'offer itself runs nothing');
      final RoutineReply? yes = await routines.answerOffer(
        'yes',
        now: DateTime(2026, 12, 28, 7, 10),
      );
      expect(yes?.ran, isTrue);
      expect(scheduler.scheduled, hasLength(1));
      expect(routines.routines.single.decision, RoutineDecision.accepted);
    });

    test('stale or abandoned offer cannot run on a later unrelated yes', () async {
      final _FakeAlarmScheduler scheduler = _FakeAlarmScheduler();
      final data = await withSkiRoutine(scheduler: scheduler);
      final Routines routines = data.routines;
      routines.stepRunner = (RoutineStep step) async =>
          const RoutineStepResult(true, 'bus opened');

      // Offer expires after two minutes: a yes five minutes later runs nothing.
      await routines.offerDue(now: DateTime(2026, 12, 28, 7, 10));
      final RoutineReply? stale = await routines.answerOffer(
        'yes',
        now: DateTime(2026, 12, 28, 7, 15),
      );
      expect(stale, isNull);
      expect(routines.routines.single.decision, RoutineDecision.none);
      expect(scheduler.scheduled, isEmpty);

      // A different request abandons the offer: the next yes is not a routine yes.
      await routines.offerDue(now: DateTime(2027, 1, 4, 7, 10));
      expect(
        await routines.handleUtterance(
          'open chrome',
          now: DateTime(2027, 1, 4, 7, 10),
        ),
        isNull,
      );
      expect(routines.pendingOfferId, isNull);
      final RoutineReply? abandoned = await routines.answerOffer(
        'yes',
        now: DateTime(2027, 1, 4, 7, 10),
      );
      expect(abandoned, isNull);
      expect(scheduler.scheduled, isEmpty);
    });

    test('alarm step uses Nexus own alarm scheduler, not an external alarm', () async {
      final List<MethodCall> reminderCalls = <MethodCall>[];
      final List<MethodCall> deviceCalls = <MethodCall>[];
      const MethodChannel reminders = MethodChannel(
        'dev.nexus.nexus/reminders',
      );
      const MethodChannel device = MethodChannel('dev.nexus.nexus/device');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(reminders, (MethodCall call) async {
            reminderCalls.add(call);
            return null;
          });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(device, (MethodCall call) async {
            deviceCalls.add(call);
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(reminders, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(device, null);
      });
      const NexusRoutineAlarmScheduler scheduler =
          NexusRoutineAlarmScheduler();
      final DateTime now = DateTime(2026, 12, 28, 7, 0);
      expect(
        await scheduler.schedule(hour: 7, minute: 10, now: now),
        isTrue,
      );
      expect(reminderCalls.map((MethodCall c) => c.method), <String>[
        'scheduleReminder',
      ]);
      expect(deviceCalls, isEmpty, reason: 'no ACTION_SET_ALARM channel');
      final Map<dynamic, dynamic> args =
          reminderCalls.single.arguments as Map<dynamic, dynamic>;
      expect(args['text'], 'Alarm 7:10');
      expect(
        DateTime.fromMillisecondsSinceEpoch(args['triggerAtMillis'] as int),
        DateTime(2026, 12, 28, 7, 10),
      );
    });

    test('honest last-time answer: no record says so, real record says 7:38', () async {
      final data = await openRoutines(path);
      final Routines routines = data.routines;
      expect(
        routines.answerLastTimeQuestion(
          'what time did I leave for ski last time?',
        ),
        "I don't have a recorded time yet.",
      );

      await routines.recordAction(
        'leave',
        <String, dynamic>{'for': 'ski'},
        at: DateTime(2026, 12, 21, 7, 38),
        label: 'Left for ski.',
      );
      final RoutineReply? reply = await routines.handleUtterance(
        'what time did I leave for ski last time?',
      );
      expect(reply?.text, contains('7:38'));
      expect(reply?.text, contains('ski'));
      expect(reply?.text, contains('Monday 21 December 2026'));
      expect(reply?.text, isNot(contains("don't have")));
    });

    test('persistence after restart keeps routines, history, and last-time answer', () async {
      final _FakeAlarmScheduler scheduler = _FakeAlarmScheduler();
      final data = await withSkiRoutine(scheduler: scheduler);
      await data.store.save();
      expect(
        await data.routines.offerDue(now: DateTime(2026, 12, 28, 7, 10)),
        isNotNull,
      );
      await data.routines.answerOffer(
        'never',
        now: DateTime(2026, 12, 28, 7, 10),
      );
      await data.store.save();

      final reopened = await openRoutines(path);
      expect(reopened.routines.routines, hasLength(1));
      expect(reopened.routines.routines.single.name, 'ski morning');
      expect(reopened.routines.routines.single.decision, RoutineDecision.never);
      expect(reopened.routines.history, isNotEmpty);
      expect(
        reopened.routines.answerLastTimeQuestion(
          'what time did I leave for ski last time?',
        ),
        contains('7:38'),
      );
    });

    test('remote shared routine is adopted without re-broadcast', () async {
      final List<String> broadcasts = <String>[];
      final NexusStore store = NexusStore(explicitPath: path);
      await store.load();
      final Routines routines = Routines(store: store);
      routines.attach(broadcastRoutine: (String line) async {
        broadcasts.add(line);
      });
      await routines.ensureLoaded();
      for (final DateTime day in <DateTime>[
        DateTime(2026, 12, 7),
        DateTime(2026, 12, 14),
        DateTime(2026, 12, 21),
      ]) {
        await recordDay(routines, day: day);
      }
      expect(broadcasts, isNotEmpty, reason: 'found routines are shared');
      final int before = broadcasts.length;
      final String shared = routines.routines.single.toJsonLine();
      final Routines other = Routines();
      await other.ensureLoaded();
      await other.adoptRemote(shared);
      expect(other.routines.single.name, 'ski morning');
      expect(broadcasts.length, before, reason: 'adoption does not loop');
    });
  });
}
