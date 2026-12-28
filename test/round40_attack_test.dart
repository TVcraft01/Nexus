// Round 40: the update path end to end, a hostile LAN neighbour, and the agent
// loop proposing or repeating actions without a fresh owner confirmation.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent/agent_records.dart';
import 'package:nexus/core/agent/agent_service.dart';
import 'package:nexus/core/agent/agent_store.dart';
import 'package:nexus/core/agent_loop.dart';
import 'package:nexus/core/agent_tools.dart';
import 'package:nexus/core/brain.dart';
import 'package:nexus/core/reminder_alarms.dart';
import 'package:nexus/core/routines.dart';
import 'package:nexus/core/store.dart';

class _FakeAlarmScheduler implements RoutineAlarmScheduler {
  final List<(int, int)> scheduled = <(int, int)>[];

  @override
  Future<bool> schedule({
    required int hour,
    required int minute,
    required DateTime now,
    String? label,
  }) async {
    scheduled.add((hour, minute));
    return true;
  }
}

class _RepeatBrain extends LocalBrain {
  _RepeatBrain(this.line);
  final String line;
  int calls = 0;

  @override
  Future<String?> availableModel({bool refresh = false}) async => 'qwen2.5';

  @override
  Future<BrainReply> reply({
    required String system,
    required List<ChatTurn> history,
    double temperature = 0.7,
    int maxTokens = 300,
  }) async {
    calls++;
    return (text: line, reachable: true);
  }
}

class _SpyRunner implements ToolRunner {
  final List<ToolCall> calls = <ToolCall>[];

  @override
  Future<String> run(ToolCall call) async {
    calls.add(call);
    return 'Downloads: report.pdf';
  }
}

Future<void> _recordDay(Routines routines, DateTime day) async {
  await routines.recordAction(
    'set_alarm',
    <String, dynamic>{'hour': 7, 'minute': 10},
    at: DateTime(day.year, day.month, day.day, 7, 10),
    label: 'Alarm set.',
  );
  await routines.recordAction(
    'leave',
    <String, dynamic>{'for': 'ski'},
    at: DateTime(day.year, day.month, day.day, 7, 38),
    label: 'Left for ski.',
  );
  await routines.recordAction(
    'open_app',
    <String, dynamic>{'app_name': 'Bus'},
    at: DateTime(day.year, day.month, day.day, 7, 50),
    label: 'Opened Bus.',
  );
}

void main() {
  test('routine offer cannot run on a stale or unrelated later yes', () async {
    final Directory dir = Directory.systemTemp.createTempSync('r40-routine-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final NexusStore store = NexusStore(
      explicitPath: '${dir.path}/state.json',
    );
    await store.load();
    final _FakeAlarmScheduler scheduler = _FakeAlarmScheduler();
    final Routines routines = Routines(
      store: store,
      alarmScheduler: scheduler,
    );
    await routines.ensureLoaded();
    for (final DateTime day in <DateTime>[
      DateTime(2026, 12, 7),
      DateTime(2026, 12, 14),
      DateTime(2026, 12, 21),
    ]) {
      await _recordDay(routines, day);
    }
    routines.stepRunner = (step) async =>
        const RoutineStepResult(true, 'bus opened');

    // A bare wake (empty command) after the offer does not run it.
    await routines.offerDue(now: DateTime(2026, 12, 28, 7, 10));
    expect(
      await routines.handleUtterance('', now: DateTime(2026, 12, 28, 7, 10)),
      isNull,
    );
    expect(routines.pendingOfferId, isNotNull);
    expect(scheduler.scheduled, isEmpty);

    // Five minutes later the offer is stale: yes belongs to something else.
    final RoutineReply? stale = await routines.answerOffer(
      'yes',
      now: DateTime(2026, 12, 28, 7, 15),
    );
    expect(stale, isNull);
    expect(scheduler.scheduled, isEmpty);

    // A fresh offer is abandoned by an unrelated command, not left armed.
    await routines.offerDue(now: DateTime(2027, 1, 4, 7, 10));
    expect(
      await routines.handleUtterance(
        'open chrome',
        now: DateTime(2027, 1, 4, 7, 10),
      ),
      isNull,
    );
    expect(routines.pendingOfferId, isNull);
    expect(
      await routines.answerOffer('yes', now: DateTime(2027, 1, 4, 7, 10)),
      isNull,
    );
    expect(scheduler.scheduled, isEmpty);
    expect(routines.routines.single.decision, RoutineDecision.none);
  });

  test('a model repeating the same tool call is stopped at the step cap',
      () async {
    final _RepeatBrain brain = _RepeatBrain(
      'TOOL:list_local_files {"dir": "Downloads"}',
    );
    final _SpyRunner runner = _SpyRunner();
    final ToolLoopReply reply = await ToolLoop(
      brain: brain,
      tools: runner,
    ).run(
      system: 'You are Nexus.',
      ask: 'list files in Downloads',
      history: const <ChatTurn>[
        (role: 'user', content: 'list files in Downloads'),
      ],
    );
    expect(runner.calls.length, lessThanOrEqualTo(2));
    expect(reply.ran.length, lessThanOrEqualTo(2));
    expect(brain.calls, greaterThanOrEqualTo(1));
  });

  test('a scheduled auto action runs once in its minute, not in a loop',
      () async {
    final Directory dir = Directory.systemTemp.createTempSync('r40-agent-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final AgentStore store = AgentStore(
      explicitPath: '${dir.path}/agents.json',
    );
    await store.load();
    final AgentDefinition agent = AgentDefinition(
      name: 'Drill agent',
      goal: 'run the drill',
      tools: <String>['wifi_status'],
      schedule: '9:00-18:00 on weekdays',
      approval: AgentApprovalPolicy.askDestructive,
      status: AgentStatus.running,
    );
    await store.put(agent);
    int calls = 0;
    final DateTime wednesday = DateTime(2026, 11, 4, 10);
    final AgentService service = AgentService(
      store: store,
      now: () => wednesday,
      runner: (definition) async {
        calls++;
        return const AgentOutcome('ran the drill');
      },
    );

    expect(await service.tick(), hasLength(1));
    expect(await service.tick(), isEmpty);
    expect(await service.tick(), isEmpty);
    expect(calls, 1);

    final DateTime nextMinute = wednesday.add(const Duration(minutes: 1));
    final AgentService later = AgentService(
      store: store,
      now: () => nextMinute,
      runner: (definition) async {
        calls++;
        return const AgentOutcome('ran the drill');
      },
    );
    expect(await later.tick(), hasLength(1));
    expect(calls, 2);
  });
}
