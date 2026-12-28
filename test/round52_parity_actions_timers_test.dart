// Round 52 parity: grounded-action timer/alarm shapes and routine timer/alarm
// rules on the phone side. No real alarm or timer is created.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/routines.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/system_actions.dart';
import 'package:nexus/core/timer_alarm_rules.dart';

class _FakeScheduler implements RoutineAlarmScheduler {
  _FakeScheduler(this.ledger);
  final TestAlarmLedger ledger;
  final List<String> ids = <String>[];

  @override
  Future<bool> schedule({
    required int hour,
    required int minute,
    required DateTime now,
    String? label,
  }) async {
    final String id = 'test-routine-$hour-$minute';
    ids.add(id);
    ledger.created(id);
    return true;
  }

  void removeAll() {
    for (final String id in ids) {
      ledger.removed(id);
    }
    ids.clear();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('timer and alarm shapes (phone)', () {
    test('timer cap holds in model JSON and in the spoken fast path', () {
      expect(
        SystemActionCall.tryParse('{"action":"set_timer","seconds":604800}')
            ?.action,
        'set_timer',
      );
      expect(
        SystemActionCall.tryParse('{"action":"set_timer","seconds":604801}'),
        isNull,
      );
      expect(actionFromPhrase('set a timer for 604800 seconds')?.action,
          'set_timer');
      expect(actionFromPhrase('set a timer for 604801 seconds'), isNull);
      expect(actionFromPhrase('set a timer for 169 hours'), isNull);
      expect(actionFromPhrase('set a timer for 168 hours')?.args['seconds'],
          604800);
    });

    test('either shape carrying the other shape fields is refused', () {
      for (final String bad in <String>[
        '{"action":"set_timer","seconds":300,"minutes":5}',
        '{"action":"set_timer","seconds":300,"duration":300}',
        '{"action":"set_timer","seconds":300,"countdown":300}',
        '{"action":"set_timer","seconds":300,"timer_seconds":300}',
        '{"action":"set_timer","seconds":300,"timer":true}',
        '{"action":"set_timer","seconds":300,"alarm_hour":7}',
        '{"action":"set_timer","seconds":300,"alarm_minute":0}',
        '{"action":"set_alarm","hour":7,"minute":0,"milliseconds":300}',
        '{"action":"set_alarm","hour":7,"minute":0,"minutes":5}',
        '{"action":"set_alarm","hour":7,"minute":0,"duration":300}',
        '{"action":"set_alarm","hour":7,"minute":0,"timer":true}',
        '{"action":"set_alarm","hour":7,"minute":0,"seconds":300}',
      ]) {
        expect(SystemActionCall.tryParse(bad), isNull, reason: bad);
      }
    });
  });

  group('test alarm and wake routine rules', () {
    Routine wake() => const Routine(
          id: 'wake-1',
          name: 'sleep alarm',
          occurrences: <RoutineOccurrence>[],
          steps: <RoutineStep>[
            RoutineStep(
              action: 'alarm_set',
              params: <String, dynamic>{'hour': 7, 'minute': 0},
            ),
          ],
        );

    test('disguised test alarm ids are still test alarms', () {
      for (final String id in <String>[
        'test',
        'TEST_7',
        'test-alarm-7-0',
        'test_alarm',
        'test.alarm',
        'test:7',
        'test\u200b',
        '\uff54\uff45\uff53\uff54-alarm',
        't\u0435st-alarm',
        'te\u0455t alarm',
        'test\t7',
      ]) {
        expect(isTestAlarm(id), isTrue, reason: id);
      }
      for (final String id in <String>[
        'attest',
        'testing alarm',
        'tester',
        'nexus-routine-wake-1-07-00',
      ]) {
        expect(isTestAlarm(id), isFalse, reason: id);
      }
    });

    test('only the exact owned routine alarm id may trigger', () {
      final Routine r = wake();
      final String own = routineAlarmId(r.id, 7, 0);
      expect(alarmMayTriggerRoutine(r, alarmId: own, testAlarm: false),
          isTrue);
      for (final String fake in <String>[
        '$own ',
        '$own\n',
        '$own\u200b',
        '$own-extra',
        own.replaceFirst('07', '7'),
        own.replaceFirst('-00', '-60'),
        't\u0435st-alarm',
      ]) {
        expect(
          alarmMayTriggerRoutine(r, alarmId: fake, testAlarm: false),
          isFalse,
          reason: fake,
        );
      }
      expect(alarmMayTriggerRoutine(r, alarmId: own, testAlarm: true), isFalse);
    });
  });

  group('routine timer/alarm validation (phone)', () {
    Map<String, Object?> routineJson(String action, Map<String, Object?> p) =>
        <String, Object?>{
          'id': 'r-1',
          'name': 'wake',
          'steps': <Object?>[
            <String, Object?>{'action': action, 'params': p},
            <String, Object?>{'action': 'leave', 'params': <String, Object?>{}},
          ],
          'occurrences': <Object?>[],
          'decision': 'accepted',
        };

    test('fromJson refuses invalid or crossed alarm/timer steps', () {
      expect(
        Routine.fromJson(routineJson('alarm_set', <String, Object?>{
          'hour': 7,
          'minute': 0,
        })),
        isNotNull,
      );
      expect(
        Routine.fromJson(routineJson('timer_set', <String, Object?>{
          'seconds': 300,
        })),
        isNotNull,
      );
      for (final (String action, Map<String, Object?> params) in <(
        String,
        Map<String, Object?>
      )>[
        ('alarm_set', <String, Object?>{'hour': 24, 'minute': 0}),
        ('alarm_set', <String, Object?>{'hour': 7, 'minute': 60}),
        ('alarm_set', <String, Object?>{
          'hour': 7,
          'minute': 0,
          'seconds': 300,
        }),
        ('alarm_set', <String, Object?>{'hour': 7}),
        ('alarm_set', <String, Object?>{'hour': '7', 'minute': 0}),
        ('timer_set', <String, Object?>{'seconds': 0}),
        ('timer_set', <String, Object?>{'seconds': 604801}),
        ('timer_set', <String, Object?>{'seconds': 300, 'hour': 7}),
        ('timer_set', <String, Object?>{'seconds': 300, 'minutes': 5}),
        ('timer_set', <String, Object?>{'seconds': '300'}),
      ]) {
        final Routine? parsed = Routine.fromJson(routineJson(action, params));
        expect(parsed, isNull, reason: '$action $params');
      }
    });

    test('runRoutine refuses invalid alarm/timer steps and creates nothing',
        () async {
      final Directory dir = Directory.systemTemp.createTempSync('r52-routine-');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final TestAlarmLedger ledger = TestAlarmLedger();
      final _FakeScheduler scheduler = _FakeScheduler(ledger);
      addTearDown(scheduler.removeAll);
      final NexusStore store =
          NexusStore(explicitPath: '${dir.path}/state.json');
      await store.load();
      final Routines routines =
          Routines(store: store, alarmScheduler: scheduler);
      await routines.ensureLoaded();

      final List<String> ranTimers = <String>[];
      routines.stepRunner = (RoutineStep s) async {
        if (s.action == 'timer_set') {
          ranTimers.add('${s.action}:${s.params}');
        }
        return const RoutineStepResult(true, 'ran');
      };
      final Routine badAlarm = Routine(
        id: 'bad-a',
        name: 'wake',
        occurrences: const <RoutineOccurrence>[],
        steps: const <RoutineStep>[
          RoutineStep(
            action: 'alarm_set',
            params: <String, dynamic>{'hour': 99, 'minute': 0},
          ),
          RoutineStep(action: 'leave', params: <String, dynamic>{'for': 'ski'}),
        ],
      );
      final RoutineReply a = await routines.runRoutine(
        badAlarm,
        now: DateTime(2026, 12, 28, 6, 0),
      );
      expect(a.ran, isTrue);
      expect(scheduler.ids, isEmpty);
      expect(ledger.isEmpty, isTrue);

      final Routine badTimer = Routine(
        id: 'bad-t',
        name: 'wake',
        occurrences: const <RoutineOccurrence>[],
        steps: const <RoutineStep>[
          RoutineStep(
            action: 'timer_set',
            params: <String, dynamic>{'seconds': 604801},
          ),
          RoutineStep(action: 'leave', params: <String, dynamic>{'for': 'ski'}),
        ],
      );
      await routines.runRoutine(
        badTimer,
        now: DateTime(2026, 12, 28, 6, 0),
      );
      expect(ranTimers, isEmpty);
      expect(ledger.isEmpty, isTrue);

      // A valid alarm still runs and its test record is removed.
      final Routine goodAlarm = Routine(
        id: 'good-a',
        name: 'wake',
        occurrences: const <RoutineOccurrence>[],
        steps: const <RoutineStep>[
          RoutineStep(
            action: 'alarm_set',
            params: <String, dynamic>{'hour': 7, 'minute': 0},
          ),
          RoutineStep(action: 'leave', params: <String, dynamic>{'for': 'ski'}),
        ],
      );
      await routines.runRoutine(
        goodAlarm,
        now: DateTime(2026, 12, 28, 6, 0),
      );
      expect(scheduler.ids, <String>['test-routine-7-0']);
      scheduler.removeAll();
      expect(ledger.isEmpty, isTrue);
    });
  });
}
