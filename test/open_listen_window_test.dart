// The two-minute no-wake open window after Nexus speaks: expiry, reset,
// simple question kinds, blocked actions, and exact log lines.
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/device_actions.dart';
import 'package:nexus/core/open_listen_window.dart';

void main() {
  final void Function(String?, {int? wrapWidth}) originalDebugPrint =
      debugPrint;
  final List<String> logs = <String>[];
  DateTime now = DateTime(2026, 12, 22, 17, 5);
  final List<String> actions = <String>[];

  OpenListenWindow makeWindow() => OpenListenWindow(
    clock: () => now,
    deviceAction: (String action, Map<String, dynamic> args) async {
      actions.add(action);
      switch (action) {
        case 'battery':
          return const ActionResult(true, 'Battery at 82% — charging.');
        case 'alarmsStatus':
          return const ActionResult(true, 'Your next alarm is at 07:00 tomorrow.');
        default:
          return const ActionResult(false, '');
      }
    },
  );

  setUp(() {
    logs.clear();
    actions.clear();
    now = DateTime(2026, 12, 22, 17, 5);
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
      originalDebugPrint(message, wrapWidth: wrapWidth);
    };
  });

  tearDown(() {
    debugPrint = originalDebugPrint;
  });

  test('window opens for two minutes, resets on each answer, then expires', () {
    final OpenListenWindow window = makeWindow();
    expect(window.isOpen, isFalse);

    window.reset();
    expect(window.isOpen, isTrue);
    expect(window.remaining, const Duration(minutes: 2));

    // One second before expiry it is still open.
    now = now.add(const Duration(minutes: 1, seconds: 59));
    expect(window.isOpen, isTrue);

    // An answer at 1:30 resets the full two minutes.
    window.reset();
    expect(window.remaining, const Duration(minutes: 2));
    now = now.add(const Duration(minutes: 1, seconds: 59));
    expect(window.isOpen, isTrue);

    // At exactly two minutes after the last answer the window is closed.
    now = now.add(const Duration(seconds: 1));
    expect(window.isOpen, isFalse);
    expect(window.remaining, Duration.zero);
  });

  test('each simple question kind is answered in the open window', () async {
    final OpenListenWindow window = makeWindow();
    window.reset();

    final Map<String, OpenQuestionKind> probes = <String, OpenQuestionKind>{
      'what time is it': OpenQuestionKind.time,
      'what is the date': OpenQuestionKind.date,
      'what day is it': OpenQuestionKind.day,
      'what is the battery': OpenQuestionKind.battery,
      'what alarms are set': OpenQuestionKind.alarms,
      'what timers are set': OpenQuestionKind.timers,
      'what can you do': OpenQuestionKind.capabilities,
    };
    for (final MapEntry<String, OpenQuestionKind> probe in probes.entries) {
      now = DateTime(2026, 12, 22, 17, 5);
      final OpenListenReply reply = await window.answer(probe.key);
      expect(reply.blocked, isFalse, reason: probe.key);
      expect(reply.kind, probe.value, reason: probe.key);
      expect(reply.spoken.trim(), isNotEmpty, reason: probe.key);
      expect(reply.spoken.contains('\n'), isFalse, reason: 'one short line');
      expect(
        logs,
        contains(
          'NEXUS listen: open window answer [redacted] '
          'kind=${probe.value.name}',
        ),
      );
      expect(
        logs.where((String l) => l.contains(probe.key)),
        isEmpty,
        reason: 'spoken words never reach the log',
      );
      expect(window.isOpen, isTrue, reason: 'an answer resets the window');
    }

    expect(actions, containsAll(<String>['battery', 'alarmsStatus']));
  });

  test('time, date and day use the phone clock; battery and alarm use data', () async {
    final OpenListenWindow window = makeWindow();
    window.reset();

    final time = await window.answer('what time is it');
    expect(time.spoken, "It's 17:05 on Tuesday 22 December 2026.");
    final date = await window.answer('what is the date');
    expect(date.spoken, contains('Tuesday 22 December 2026'));
    final day = await window.answer('what day is it');
    expect(day.spoken, contains('Tuesday'));

    final battery = await window.answer('what is the battery');
    expect(battery.spoken, 'Battery at 82% — charging.');
    final alarms = await window.answer('what alarms are set');
    expect(alarms.spoken, 'Your next alarm is at 07:00 tomorrow.');
    final timers = await window.answer('what timers are set');
    expect(timers.spoken, contains('Clock app'));
    final can = await window.answer('what can you do');
    expect(can.spoken, contains('Say Nexus first for actions'));
  });

  test('action phrases and chat are blocked inside the window', () async {
    final OpenListenWindow window = makeWindow();
    window.reset();

    for (final String said in const <String>[
      'alarm',
      'set an alarm for 7am',
      'open Pinterest',
      'open music file',
      'turn the volume down',
      'scroll down',
      'what is the weather',
      'hello there',
    ]) {
      logs.clear();
      actions.clear();
      final OpenListenReply reply = await window.answer(said);
      expect(reply.blocked, isTrue, reason: said);
      expect(reply.spoken, 'Say Nexus first for that.', reason: said);
      expect(reply.shown, 'Say Nexus first for that.', reason: said);
      expect(actions, isEmpty, reason: 'a blocked phrase runs no action');
      expect(
        logs,
        contains('NEXUS listen: window action blocked [redacted]'),
        reason: said,
      );
      expect(
        logs.any((String l) => l.contains(said)),
        isFalse,
        reason: 'spoken words never reach the log',
      );
      expect(window.isOpen, isTrue, reason: 'the spoken refusal resets it');
    }
  });

  test('a device answer failure still gives one honest line', () async {
    now = DateTime(2026, 12, 22, 17, 5);
    final OpenListenWindow window = OpenListenWindow(
      clock: () => now,
      deviceAction: (String action, Map<String, dynamic> args) async =>
          const ActionResult(false, ''),
    );
    window.reset();
    expect(
      (await window.answer('what is the battery')).spoken,
      "I can't read the battery right now.",
    );
    expect(
      (await window.answer('what alarms are set')).spoken,
      "I can't check your alarms right now.",
    );
  });
}
