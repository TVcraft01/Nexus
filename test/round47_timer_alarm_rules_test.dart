// Round 47: timer and alarm rules, tested only in code with fakes/mocks.
// Nothing here touches TV's real phone alarms, timers or clock.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart'
    show AgentActions, ParsedCommand;
import 'package:nexus/core/command_interpreter.dart';
import 'package:nexus/core/routines.dart';
import 'package:nexus/core/system_actions.dart';
import 'package:nexus/core/timer_alarm_rules.dart';

class _FakeAlarmScheduler implements RoutineAlarmScheduler {
  _FakeAlarmScheduler(this.ledger);
  final TestAlarmLedger ledger;
  final List<String> scheduled = <String>[];

  @override
  Future<bool> schedule({
    required int hour,
    required int minute,
    required DateTime now,
    String? label,
  }) async {
    final String id = 'test-alarm-$hour-$minute';
    scheduled.add(id);
    ledger.created(id);
    return true;
  }

  void removeAll() {
    for (final String id in List<String>.of(scheduled)) {
      ledger.removed(id);
    }
    scheduled.clear();
  }
}

class _FakeTimerScheduler {
  _FakeTimerScheduler(this.ledger);
  final TestAlarmLedger ledger;
  final List<String> timers = <String>[];

  void schedule(int seconds) {
    final String id = 'test-timer-$seconds';
    timers.add(id);
    ledger.created(id);
  }

  void removeAll() {
    for (final String id in List<String>.of(timers)) {
      ledger.removed(id);
    }
    timers.clear();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const CommandInterpreter interpreter = CommandInterpreter();

  test('timer and alarm are different shapes and never cross fields', () {
    final ParsedCommand timer = interpreter
        .interpret('set a timer for 5 minutes')
        .command!;
    expect(timer.action, AgentActions.timerSet);
    expect(timer.arguments['seconds'], 300);
    expect(timer.arguments.containsKey('hour'), isFalse);
    expect(timer.arguments.containsKey('minute'), isFalse);

    final ParsedCommand alarm = interpreter
        .interpret('set an alarm for 7am')
        .command!;
    expect(alarm.action, AgentActions.alarmSet);
    expect(alarm.arguments['hour'], 7);
    expect(alarm.arguments['minute'], 0);
    expect(alarm.arguments.containsKey('seconds'), isFalse);

    expect(interpreter.interpret('set a timer for 5 minutes').command?.action,
        isNot(AgentActions.alarmSet));
    expect(interpreter.interpret('set an alarm for 7am').command?.action,
        isNot(AgentActions.timerSet));
  });

  test('model JSON with mixed timer/alarm fields is refused', () {
    expect(
      SystemActionCall.tryParse('{"action":"set_timer","seconds":300,"hour":7}'),
      isNull,
    );
    expect(
      SystemActionCall.tryParse('{"action":"set_timer","seconds":300,"minute":0}'),
      isNull,
    );
    expect(
      SystemActionCall.tryParse('{"action":"set_alarm","hour":7,"minute":0,"seconds":300}'),
      isNull,
    );
    expect(
      SystemActionCall.tryParse('{"action":"set_alarm","hour":7,"minute":0}')?.action,
      'set_alarm',
    );
    expect(
      SystemActionCall.tryParse('{"action":"set_timer","seconds":300}')?.action,
      'set_timer',
    );
  });

  test('validation ranges for alarm clock time and timer seconds', () {
    expect(isValidTimerSeconds(1), isTrue);
    expect(isValidTimerSeconds(300), isTrue);
    expect(isValidTimerSeconds(0), isFalse);
    expect(isValidTimerSeconds(604801), isFalse);
    expect(isValidAlarmTime(0, 0), isTrue);
    expect(isValidAlarmTime(23, 59), isTrue);
    expect(isValidAlarmTime(24, 0), isFalse);
    expect(isValidAlarmTime(7, 60), isFalse);
  });

  test('wake routine never fires for a test alarm, only its own alarm id', () {
    final Routine wake = Routine(
      id: 'wake-1',
      name: 'sleep alarm',
      occurrences: const <RoutineOccurrence>[],
      steps: const <RoutineStep>[
        RoutineStep(action: 'alarm_set', params: <String, dynamic>{
          'hour': 7,
          'minute': 0,
        }),
      ],
    );
    expect(isWakeRelatedRoutine(wake), isTrue);
    final String own = routineAlarmId(wake.id, 7, 0);
    expect(
      alarmMayTriggerRoutine(wake, alarmId: own, testAlarm: false),
      isTrue,
    );
    expect(
      alarmMayTriggerRoutine(wake, alarmId: own, testAlarm: true),
      isFalse,
      reason: 'a test alarm must never start a wake routine',
    );
    expect(
      alarmMayTriggerRoutine(
        wake,
        alarmId: 'test-alarm-7-0',
        testAlarm: false,
      ),
      isFalse,
    );
    expect(
      alarmMayTriggerRoutine(
        wake,
        alarmId: 'nexus-routine-other-07-00',
        testAlarm: false,
      ),
      isFalse,
    );
    expect(isTestAlarm('test-alarm-7-0'), isTrue);
    expect(isTestAlarm('test timer'), isTrue);
    expect(isTestAlarm('nexus-routine-wake-1-07-00'), isFalse);
  });

  test('routine alarm uses Nexus reminder engine, never Android clock', () async {
    final List<MethodCall> reminderCalls = <MethodCall>[];
    final List<MethodCall> clockCalls = <MethodCall>[];
    const MethodChannel reminders = MethodChannel('dev.nexus.nexus/reminders');
    const MethodChannel device = MethodChannel('dev.nexus.nexus/device');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(reminders, (MethodCall call) async {
          reminderCalls.add(call);
          return null;
        });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(device, (MethodCall call) async {
          clockCalls.add(call);
          return null;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(reminders, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(device, null);
    });
    const NexusRoutineAlarmScheduler scheduler = NexusRoutineAlarmScheduler();
    expect(
      await scheduler.schedule(
        hour: 7,
        minute: 0,
        now: DateTime(2026, 12, 28, 6, 0),
        label: 'Wake up',
      ),
      isTrue,
    );
    expect(reminderCalls.map((MethodCall c) => c.method), <String>[
      'scheduleReminder',
    ]);
    // Nothing on the device/Clock channel.
    expect(clockCalls, isEmpty);
  });

  test('test-created alarm and timer are removed by the test itself', () async {
    final TestAlarmLedger ledger = TestAlarmLedger();
    final _FakeAlarmScheduler alarms = _FakeAlarmScheduler(ledger);
    final _FakeTimerScheduler timers = _FakeTimerScheduler(ledger);
    addTearDown(() {
      // Safety net only; the test itself removes both below.
      alarms.removeAll();
      timers.removeAll();
    });

    await alarms.schedule(
      hour: 7,
      minute: 0,
      now: DateTime(2026, 12, 28, 6, 0),
      label: 'test alarm',
    );
    timers.schedule(300);
    expect(ledger.length, 2);

    // The test removes exactly what it created, and proves it.
    alarms.removeAll();
    timers.removeAll();
    expect(ledger.isEmpty, isTrue);
    expect(alarms.scheduled, isEmpty);
    expect(timers.timers, isEmpty);
  });
}
