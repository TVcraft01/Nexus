// The timer/alarm contract: a timer is a countdown in seconds, an alarm is a
// clock time in hour/minute, and a routine wakes only for its own alarm, never
// for a test alarm. See docs/TIMER_ALARM_RULES.md.
library;

import 'routines.dart' show Routine, RoutineStep;

const int kMaxTimerSeconds = 604800;

bool isValidTimerSeconds(int seconds) => seconds >= 1 && seconds <= kMaxTimerSeconds;

bool isValidAlarmTime(int hour, int minute) =>
    hour >= 0 && hour <= 23 && minute >= 0 && minute <= 59;

/// True for an alarm or timer created only to test something.
String _foldAlarmText(String raw) {
  final StringBuffer out = StringBuffer();
  for (final int unit in raw.trim().toLowerCase().runes) {
    int c = unit;
    if (c >= 0xFF01 && c <= 0xFF5E) c -= 0xFEE0;
    if (c < 0x20 || c == 0x7F) {
      out.writeCharCode(0x20);
      continue;
    }
    if ((c >= 0x200B && c <= 0x200F) ||
        (c >= 0x202A && c <= 0x202E) ||
        (c >= 0x2060 && c <= 0x206F) ||
        c == 0xFEFF) {
      continue;
    }
    // Common Cyrillic and Greek lookalikes used to disguise a test name.
    const Map<int, int> lookalike = <int, int>{
      0x0430: 0x61, 0x0435: 0x65, 0x043E: 0x6F, 0x0440: 0x70,
      0x0441: 0x63, 0x0445: 0x78, 0x0443: 0x79, 0x0455: 0x73,
      0x0456: 0x69, 0x0451: 0x65, 0x03B1: 0x61, 0x03B5: 0x65,
      0x03BF: 0x6F, 0x03C1: 0x70, 0x03BA: 0x6B,
    };
    out.writeCharCode(lookalike[c] ?? c);
  }
  return out.toString();
}

bool isTestAlarm(String idOrLabel) {
  final String lower = _foldAlarmText(idOrLabel);
  return RegExp(r'^test(?:$|[^a-z0-9])').hasMatch(lower);
}

/// The id a routine alarm uses. Nexus owns this id, not the Clock app.
String routineAlarmId(String routineId, int hour, int minute) =>
    'nexus-routine-$routineId-${hour.toString().padLeft(2, '0')}-'
    '${minute.toString().padLeft(2, '0')}';

/// True when [routine] is a wake-related routine (a sleep/wake/bed routine, or
/// a one-step alarm routine named as a wake alarm).
bool isWakeRelatedRoutine(Routine routine) {
  final String name = routine.name.toLowerCase();
  if (RegExp(r'\b(wake|sleep|bed|bedtime|morning alarm|get up)\b')
      .hasMatch(name)) {
    return true;
  }
  return routine.steps.every((RoutineStep s) => s.action == 'alarm_set') &&
      routine.steps.isNotEmpty;
}

/// Whether [alarmId] may trigger [routine]. A test alarm, or an alarm id that
/// this routine does not own, returns false. Used by wake-related routines.
bool alarmMayTriggerRoutine(
  Routine routine, {
  required String alarmId,
  required bool testAlarm,
}) {
  if (testAlarm || isTestAlarm(alarmId)) return false;
  if (!isWakeRelatedRoutine(routine)) return false;
  // The id must be exactly the one this routine owns: the fixed prefix,
  // a two-digit hour and minute, and nothing else. A lookalike id with extra
  // text, another time, or another routine's id never matches.
  final RegExp owned = RegExp(
    '^nexus-routine-${RegExp.escape(routine.id)}-(\\d{2})-(\\d{2})\$',
  );
  final RegExpMatch? match = owned.firstMatch(alarmId);
  if (match == null || match.end != alarmId.length) return false;
  final int hour = int.parse(match.group(1)!);
  final int minute = int.parse(match.group(2)!);
  if (!isValidAlarmTime(hour, minute)) return false;
  return routine.steps.any((RoutineStep step) {
    if (step.action != 'alarm_set') return false;
    final int stepHour = (step.params['hour'] as num?)?.toInt() ?? 7;
    final int stepMinute = (step.params['minute'] as num?)?.toInt() ?? 0;
    return stepHour == hour && stepMinute == minute;
  });
}

/// Test-side list of alarm/timer records a test created. Every created record
/// must be removed by the test itself; tests assert [isEmpty] at the end.
class TestAlarmLedger {
  final Set<String> _live = <String>{};

  void created(String id) => _live.add(id);

  void removed(String id) => _live.remove(id);

  void clear() => _live.clear();

  bool get isEmpty => _live.isEmpty;

  int get length => _live.length;
}
