// Routines: patterns Nexus notices in what it actually did, offered once and
// run only when the user asks.
//
// A routine is a short named sequence of existing actions (alarm_set,
// app_open, …) with the local times and days it happened. Detection is pure
// Dart over the stored action history: same sequence of two or more actions
// within about 15 minutes, on at least three different days, with start times
// within about 20 minutes. Nothing here runs a routine on its own: detection
// creates it, an offer is one spoken line, and [Routines.runRoutine] runs only
// after an explicit request or a yes to the offer.
//
// Persistence is the existing device store (`NexusStore.agentRoutines` and
// `NexusStore.routineHistory`), and the list is shared over the mesh like the
// other synced patterns. An alarm step uses Nexus's own reminder alarm engine
// (AlarmManager + Nexus notification), never an external clock app.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart'
    show ChangeNotifier, listEquals, visibleForTesting;

import 'nexus_log.dart';
import 'reminder_alarms.dart';
import 'reminders.dart';
import 'store.dart';
import 'text_safety.dart';

/// Same sequence steps must be close together within one day. The ski-morning
/// example (alarm 7:10, leave 7:38, bus 7:50) spans 28 minutes from alarm to
/// leave, so the practical burst window is 30 minutes; unrelated actions an
/// hour apart still never join into one routine.
const Duration kRoutineStepGap = Duration(minutes: 30);

/// Start times of the same routine must be this close across days.
const Duration kRoutineTimeWindow = Duration(minutes: 20);

/// How long a spoken routine offer can be answered with a one-word yes/no.
/// After this the offer is stale and a later "yes" belongs to whatever the
/// user is actually answering, not to a routine Nexus proposed long ago.
const Duration kRoutineOfferTimeout = Duration(minutes: 2);

/// How many different days a sequence must happen on.
const int kRoutineMinDays = 3;

/// How many observations the history keeps.
const int kRoutineHistoryLimit = 300;

/// Actions carrying a URL or arbitrary private text are never written into
/// the routine history (which is persisted in the device store). They still
/// run normally; only their payload stays out of state.json.
const Set<String> kPrivateRoutineHistoryActions = <String>{
  'open_url',
  'web_search',
  'clipboard_write',
};

/// What a routine adopted from a paired device may contain. These are the
/// only steps that device can reach without the direct action permission
/// gate; `pc_action`, file actions, SMS/call and settings changes stay local.
const int kSyncedRoutineMaxSteps = 20;
const int kSyncedRoutineMaxCount = 100;
const int kSyncedRoutineMaxOccurrences = 300;
const int kSyncedRoutineTextLimit = 120;
const Set<String> kSyncedRoutineActions = <String>{
  'alarm_set',
  'app_open',
  'timer_set',
  'play_music',
  'flashlight',
  'open_music_folder',
  'leave',
};

bool _syncCleanText(String value, int max) =>
    value.isNotEmpty &&
    value.length <= max &&
    !hasHiddenChars(value) &&
    !hasOrphanMarks(value);

/// True for a 'test' marker disguised with fullwidth, zero-width or lookalike
/// characters. Synced routines may never carry a test id or test label: a test
/// record must stay local and be cleaned up by the test that made it.
bool _syncTestLike(String raw) {
  final StringBuffer out = StringBuffer();
  for (final int unit in raw.trim().toLowerCase().runes) {
    int c = unit;
    if (c >= 0xff01 && c <= 0xff5e) c -= 0xfee0;
    if ((c >= 0x200b && c <= 0x200f) ||
        (c >= 0x202a && c <= 0x202e) ||
        (c >= 0x2060 && c <= 0x206f) ||
        c == 0xfeff ||
        c < 0x20 ||
        c == 0x7f) {
      continue;
    }
    const Map<int, int> lookalike = <int, int>{
      0x0435: 0x65, 0x0442: 0x74, 0x0455: 0x73,
    };
    out.writeCharCode(lookalike[c] ?? c);
  }
  return RegExp(r'^test(?:$|[^a-z0-9])').hasMatch(out.toString());
}

Map<String, dynamic>? _syncSafeParams(String action, Map<String, dynamic> raw) {
  switch (action) {
    case 'alarm_set':
      final Object? hour = raw['hour'];
      final Object? minute = raw['minute'];
      if (hour is! int || minute is! int) return null;
      if (hour < 0 || hour > 23 || minute < 0 || minute > 59) return null;
      return <String, dynamic>{'hour': hour, 'minute': minute};
    case 'app_open':
      final Object? app = raw['app_name'];
      if (app is! String || !_syncCleanText(app.trim(), 80)) return null;
      return <String, dynamic>{'app_name': app.trim()};
    case 'timer_set':
      final Object? seconds = raw['seconds'];
      if (seconds is! int || seconds < 1 || seconds > 604800) return null;
      return <String, dynamic>{'seconds': seconds};
    case 'flashlight':
      final Object? state = raw['state'] ?? raw['mode'];
      if (state != 'on' && state != 'off' && state != 'toggle') return null;
      return <String, dynamic>{'state': state};
    case 'play_music':
    case 'open_music_folder':
      // These actions take no parameters; drop any extra fields instead of
      // carrying them into the local store.
      return <String, dynamic>{};
    case 'leave':
      final Map<String, dynamic> out = <String, dynamic>{};
      final Object? forValue = raw['for'];
      if (forValue != null) {
        if (forValue is! String || !_syncCleanText(forValue.trim(), 80)) {
          return null;
        }
        out['for'] = forValue.trim();
      }
      return out;
  }
  return null;
}

/// Parses one routine line from a paired device and returns a clean copy,
/// or null when any step, parameter, label or size is outside the safe
/// vocabulary. Used by both the mesh handler and [Routines.adoptRemote].
Routine? syncSafeRoutineFromJson(Object? raw) {
  final Routine? routine = Routine.fromJson(raw);
  if (routine == null) return null;
  if (!_syncCleanText(routine.id, kSyncedRoutineTextLimit) ||
      !_syncCleanText(routine.name, kSyncedRoutineTextLimit) ||
      _syncTestLike(routine.id) ||
      _syncTestLike(routine.name)) {
    return null;
  }
  // A URL in a field that is kept (id, name, label or a kept parameter)
  // refuses the whole routine. Extra fields are dropped before storage, so a
  // URL in one of those never reaches state.json or a step.
  if (raw is Map && containsUrlInValue(raw['id'])) return null;
  if (raw is Map && containsUrlInValue(raw['name'])) return null;
  if (routine.steps.length < 2 ||
      routine.steps.length > kSyncedRoutineMaxSteps) {
    return null;
  }
  if (routine.occurrences.length > kSyncedRoutineMaxOccurrences) return null;
  for (final RoutineOccurrence o in routine.occurrences) {
    if (o.stepTimes.length > kSyncedRoutineMaxSteps) return null;
  }
  final Object? rawSteps = raw is Map ? raw['steps'] : null;
  final List<RoutineStep> clean = <RoutineStep>[];
  for (var i = 0; i < routine.steps.length; i++) {
    final RoutineStep step = routine.steps[i];
    final String action = canonicalRoutineAction(step.action);
    if (!kSyncedRoutineActions.contains(action)) return null;
    if (step.label != null &&
        (!_syncCleanText(step.label!, kSyncedRoutineTextLimit) ||
            _syncTestLike(step.label!))) {
      return null;
    }
    // Check the original kept fields for a URL that redaction would have
    // replaced in the parsed copy above.
    final Object? rawStep =
        rawSteps is List && i < rawSteps.length ? rawSteps[i] : null;
    final Object? rawParams = rawStep is Map ? rawStep['params'] : null;
    final Map<String, dynamic>? params = _syncSafeParams(
      action,
      rawParams is Map
          ? <String, dynamic>{
              for (final MapEntry<Object?, Object?> e in rawParams.entries)
                if (e.key != null && e.value != null)
                  e.key.toString(): e.value,
            }
          : step.params,
    );
    if (params == null) return null;
    if (rawStep is Map && containsUrlInValue(rawStep['label'])) return null;
    if (containsUrlInValue(params)) return null;
    clean.add(RoutineStep(action: action, params: params, label: step.label));
  }
  // The original line is already bounded by the mesh handler; keep the clean
  // copy bounded too in case a caller passes a routine directly.
  final Routine result = Routine(
    id: routine.id,
    name: routine.name,
    steps: clean,
    occurrences: routine.occurrences,
    decision: routine.decision,
    lastOfferedAt: routine.lastOfferedAt,
  );
  if (result.toJsonLine().length > 16 * 1024) return null;
  return result;
}

enum RoutineDecision { none, accepted, later, declined, never }

RoutineDecision _decisionFrom(Object? raw) {
  final String value = raw?.toString() ?? '';
  for (final RoutineDecision d in RoutineDecision.values) {
    if (d.name == value) return d;
  }
  return RoutineDecision.none;
}

/// Where the action's name in the shared vocabulary went across Nexus's own
/// names: `set_alarm` / `alarm.set` both become `alarm_set`.
String canonicalRoutineAction(String raw) {
  final String lower = raw.trim().toLowerCase();
  switch (lower) {
    case 'set_alarm':
    case 'alarm.set':
    case 'alarm_set':
      return 'alarm_set';
    case 'open_app':
    case 'app.open':
    case 'app_open':
      return 'app_open';
    case 'set_timer':
    case 'timer.set':
    case 'timer_set':
      return 'timer_set';
    case 'play_music':
    case 'media.play':
    case 'music.play':
      return 'play_music';
    case 'set_flashlight':
    case 'device.flashlight':
      return 'flashlight';
    case 'send_sms':
    case 'comm.message':
      return 'send_sms';
    case 'call_number':
    case 'comm.call':
      return 'call';
    case 'pc_action':
    case 'pc.command':
      return 'pc_action';
    default:
      return lower.replaceAll(RegExp(r'[.\-\s]+'), '_');
  }
}

/// The parameters a routine step keeps, in the vocabulary's own names.
Map<String, dynamic> canonicalRoutineParams(
  String action,
  Map<String, dynamic> raw,
) {
  final Map<String, dynamic> out = <String, dynamic>{};
  switch (action) {
    case 'alarm_set':
      final Object? hour = raw['hour'];
      final Object? minute = raw['minute'];
      if (hour is num) out['hour'] = hour.toInt();
      if (minute is num) out['minute'] = minute.toInt();
      break;
    case 'app_open':
      final Object? name =
          raw['app_name'] ?? raw['query'] ?? raw['app'] ?? raw['name'];
      if (name != null && name.toString().trim().isNotEmpty) {
        out['app_name'] = name.toString().trim();
      }
      break;
    case 'timer_set':
      final Object? seconds = raw['seconds'];
      if (seconds is num)
        out['seconds'] = seconds.toInt();
      else if (seconds != null) {
        final int? parsed = int.tryParse(seconds.toString());
        if (parsed != null) out['seconds'] = parsed;
      }
      break;
    case 'flashlight':
      final Object? state = raw['state'] ?? raw['mode'];
      if (state != null) out['state'] = state.toString();
      break;
    case 'pc_action':
      final Object? command = raw['command'] ?? raw['text'];
      if (command != null) out['command'] = command.toString();
      break;
    default:
      raw.forEach((String key, dynamic value) {
        if (value != null) out[key] = redactUrlsInValue(value);
      });
  }
  return redactUrlsInValue(out) as Map<String, dynamic>;
}

String _signatureParams(Map<String, dynamic> params) {
  final List<String> keys = params.keys.toList()..sort();
  return keys
      .map((String key) {
        final Object? value = params[key];
        final String text = value is String
            ? value.trim().toLowerCase()
            : value.toString();
        return '$key=$text';
      })
      .join('&');
}

String _stableHash(String text) {
  var hash = 0x811c9dc5;
  for (final int unit in text.codeUnits) {
    hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}

bool _validAlarmParams(Map<String, dynamic> params) {
  if (params.keys.any((String k) => k != 'hour' && k != 'minute')) {
    return false;
  }
  final Object? hour = params['hour'];
  final Object? minute = params['minute'];
  if (hour is! int || minute is! int) return false;
  return hour >= 0 && hour <= 23 && minute >= 0 && minute <= 59;
}

bool _validTimerParams(Map<String, dynamic> params) {
  if (params.keys.any((String k) => k != 'seconds')) return false;
  final Object? seconds = params['seconds'];
  if (seconds is! int) return false;
  return seconds >= 1 && seconds <= 604800;
}

bool _validStepParams(String action, Map<String, dynamic> params) {
  if (action == 'alarm_set') return _validAlarmParams(params);
  if (action == 'timer_set') return _validTimerParams(params);
  return true;
}

/// One step of a routine: an action from the existing vocabulary and its
/// parameters.
class RoutineStep {
  const RoutineStep({
    required this.action,
    this.params = const <String, dynamic>{},
    this.label,
  });

  final String action;
  final Map<String, dynamic> params;

  /// Optional human words seen with the action ("left for ski"), used for
  /// naming and for the "last time" answer. Not needed to run the step.
  final String? label;

  String get signature => '$action|${_signatureParams(params)}';

  Map<String, Object?> toJson() => <String, Object?>{
    'action': action,
    'params': redactUrlsInValue(params),
    if (label != null && label!.trim().isNotEmpty)
      'label': redactUrlsInText(label!),
  };

  static RoutineStep? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String action = raw['action']?.toString().trim() ?? '';
    if (action.isEmpty) return null;
    final Map<String, dynamic> params = <String, dynamic>{};
    final Object? rawParams = raw['params'];
    if (rawParams is Map) {
      rawParams.forEach((Object? key, Object? value) {
        if (key != null && value != null) params[key.toString()] = value;
      });
    }
    final String? label = raw['label']?.toString().trim();
    final Map<String, dynamic> clean =
        redactUrlsInValue(params) as Map<String, dynamic>;
    if (!_validStepParams(action, clean)) return null;
    return RoutineStep(
      action: action,
      params: clean,
      label: label == null || label.isEmpty ? null : redactUrlsInText(label),
    );
  }

  @override
  String toString() => '$action($params)';
}

/// One action that actually ran, with its local time and weekday.
class ActionObservation {
  const ActionObservation({
    required this.action,
    required this.at,
    this.params = const <String, dynamic>{},
    this.label,
  });

  final String action;
  final DateTime at;
  final Map<String, dynamic> params;
  final String? label;

  int get weekday => at.weekday;
  String get dayKey => '${at.year}-${at.month}-${at.day}';
  int get minuteOfDay => at.hour * 60 + at.minute;

  Map<String, Object?> toJson() => <String, Object?>{
    'action': action,
    'at': at.toIso8601String(),
    'params': redactUrlsInValue(params),
    if (label != null && label!.trim().isNotEmpty)
      'label': redactUrlsInText(label!),
  };

  static ActionObservation? fromJsonLine(String line) {
    try {
      return fromJson(jsonDecode(line));
    } catch (_) {
      return null;
    }
  }

  static ActionObservation? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String action = raw['action']?.toString().trim() ?? '';
    final DateTime? at = DateTime.tryParse(raw['at']?.toString() ?? '');
    if (action.isEmpty || at == null) return null;
    final Map<String, dynamic> params = <String, dynamic>{};
    final Object? rawParams = raw['params'];
    if (rawParams is Map) {
      rawParams.forEach((Object? key, Object? value) {
        if (key != null && value != null) params[key.toString()] = value;
      });
    }
    final String? label = raw['label']?.toString().trim();
    return ActionObservation(
      action: action,
      at: at.toLocal(),
      params: redactUrlsInValue(params) as Map<String, dynamic>,
      label: label == null || label.isEmpty ? null : redactUrlsInText(label),
    );
  }

  @override
  String toString() => '$action@${at.toIso8601String()}';
}

/// One time a routine happened: the local start time and each step's time.
class RoutineOccurrence {
  const RoutineOccurrence({required this.at, required this.stepTimes});

  final DateTime at;
  final List<DateTime> stepTimes;

  int get weekday => at.weekday;
  String get dayKey => '${at.year}-${at.month}-${at.day}';
  int get minuteOfDay => at.hour * 60 + at.minute;

  Map<String, Object?> toJson() => <String, Object?>{
    'at': at.toIso8601String(),
    'stepTimes': <String>[
      for (final DateTime t in stepTimes) t.toIso8601String(),
    ],
  };

  static RoutineOccurrence? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final DateTime? at = DateTime.tryParse(raw['at']?.toString() ?? '');
    if (at == null) return null;
    final List<DateTime> times = <DateTime>[];
    final Object? rawTimes = raw['stepTimes'];
    if (rawTimes is List) {
      for (final Object? item in rawTimes) {
        final DateTime? t = DateTime.tryParse(item?.toString() ?? '');
        if (t != null) times.add(t.toLocal());
      }
    }
    return RoutineOccurrence(
      at: at.toLocal(),
      stepTimes: times.isEmpty ? <DateTime>[at.toLocal()] : times,
    );
  }
}

/// A named routine: its steps, when it happened, and what the user said about
/// the offer.
class Routine {
  const Routine({
    required this.id,
    required this.name,
    required this.steps,
    required this.occurrences,
    this.decision = RoutineDecision.none,
    this.lastOfferedAt,
  });

  final String id;
  final String name;
  final List<RoutineStep> steps;
  final List<RoutineOccurrence> occurrences;
  final RoutineDecision decision;
  final DateTime? lastOfferedAt;

  String get signature => steps.map((RoutineStep s) => s.signature).join('>');

  Routine copyWith({
    String? name,
    List<RoutineStep>? steps,
    List<RoutineOccurrence>? occurrences,
    RoutineDecision? decision,
    DateTime? lastOfferedAt,
  }) => Routine(
    id: id,
    name: name ?? this.name,
    steps: steps ?? this.steps,
    occurrences: occurrences ?? this.occurrences,
    decision: decision ?? this.decision,
    lastOfferedAt: lastOfferedAt ?? this.lastOfferedAt,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': redactUrlsInText(id),
    'name': redactUrlsInText(name),
    'steps': <Object?>[for (final RoutineStep s in steps) s.toJson()],
    'occurrences': <Object?>[
      for (final RoutineOccurrence o in occurrences) o.toJson(),
    ],
    'decision': decision.name,
    if (lastOfferedAt != null)
      'lastOfferedAt': lastOfferedAt!.toIso8601String(),
  };

  String toJsonLine() => jsonEncode(toJson());

  static Routine? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String id =
        redactUrlsInText(raw['id']?.toString().trim() ?? '');
    final String name =
        redactUrlsInText(raw['name']?.toString().trim() ?? '');
    if (id.isEmpty || name.isEmpty) return null;
    final List<RoutineStep> steps = <RoutineStep>[];
    final Object? rawSteps = raw['steps'];
    if (rawSteps is List) {
      for (final Object? item in rawSteps) {
        final RoutineStep? step = RoutineStep.fromJson(item);
        if (step != null) steps.add(step);
      }
    }
    if (steps.length < 2) return null;
    final List<RoutineOccurrence> occ = <RoutineOccurrence>[];
    final Object? rawOcc = raw['occurrences'];
    if (rawOcc is List) {
      for (final Object? item in rawOcc) {
        final RoutineOccurrence? o = RoutineOccurrence.fromJson(item);
        if (o != null) occ.add(o);
      }
    }
    final DateTime? offered = DateTime.tryParse(
      raw['lastOfferedAt']?.toString() ?? '',
    )?.toLocal();
    return Routine(
      id: id,
      name: name,
      steps: steps,
      occurrences: occ,
      decision: _decisionFrom(raw['decision']),
      lastOfferedAt: offered,
    );
  }

  static Routine? fromJsonLine(String line) {
    try {
      return fromJson(jsonDecode(line));
    } catch (_) {
      return null;
    }
  }

  /// The one short spoken offer line, built from the routine's own content.
  String offerLine() {
    if (occurrences.isEmpty) {
      return 'Want me to do your ${_stepsText(steps)} again?';
    }
    final RoutineOccurrence latest = occurrences.last;
    int anchorIndex = steps.indexWhere(
      (RoutineStep s) =>
          s.action == 'leave' ||
          s.action.contains('leave') ||
          (s.label ?? '').toLowerCase().contains('leave'),
    );
    if (anchorIndex < 0) anchorIndex = steps.length >= 2 ? 1 : 0;
    final DateTime anchorTime = latest.stepTimes.length > anchorIndex
        ? latest.stepTimes[anchorIndex]
        : latest.at;
    final String time = _timeLabel(anchorTime);
    final bool sameWeekday = occurrences.every(
      (RoutineOccurrence o) => o.weekday == occurrences.first.weekday,
    );
    final String dayPart = sameWeekday
        ? ' on ${_weekdayPlural(occurrences.first.weekday)}'
        : ' on several days';
    final String what = _stepsText(steps);
    final String keyword = _keywordFromName(name);
    final bool onlyAlarm =
        steps.length == 1 && steps.first.action == 'alarm_set';
    if (onlyAlarm) {
      return 'You set your alarm for $time$dayPart. '
          'Want me to do your $what again?';
    }
    final String forPart = keyword.isEmpty ? '' : ' for $keyword';
    return 'You leave$forPart at $time$dayPart. '
        'Want me to do your $what again?';
  }

  @override
  String toString() => 'Routine($name, ${steps.length} steps, $decision)';
}

/// What happened when one step ran.
class RoutineStepResult {
  const RoutineStepResult(this.ok, this.message);
  final bool ok;
  final String message;
}

/// The reply to one routine-related utterance, or null when the text is not
/// about routines.
class RoutineReply {
  const RoutineReply(
    this.text, {
    this.ran = false,
    this.routine,
    this.decision,
  });
  final String text;
  final bool ran;
  final Routine? routine;
  final RoutineDecision? decision;
}

/// Schedules a Nexus-internal alarm (exact AlarmManager + Nexus notification)
/// at the next local occurrence of [hour]:[minute].
abstract class RoutineAlarmScheduler {
  Future<bool> schedule({
    required int hour,
    required int minute,
    required DateTime now,
    String? label,
  });
}

/// The real one: the same reminder alarm engine Nexus uses for reminders, not
/// Android's Clock app and not `ACTION_SET_ALARM`.
class NexusRoutineAlarmScheduler implements RoutineAlarmScheduler {
  const NexusRoutineAlarmScheduler();

  @override
  Future<bool> schedule({
    required int hour,
    required int minute,
    required DateTime now,
    String? label,
  }) async {
    final int h = hour.clamp(0, 23);
    final int m = minute.clamp(0, 59);
    DateTime due = DateTime(now.year, now.month, now.day, h, m);
    if (!due.isAfter(now)) due = due.add(const Duration(days: 1));
    final String id =
        'nexus-alarm-${h.toString().padLeft(2, '0')}-'
        '${m.toString().padLeft(2, '0')}';
    final Reminder reminder = Reminder(
      id: id,
      text: label ?? 'Alarm ${_timeLabel(due)}',
      dueAt: due,
    );
    // A fresh bridge has no synced set, so it schedules this id without
    // cancelling another alarm's id.
    await ReminderAlarms().sync(<Reminder>[reminder]);
    return true;
  }
}

/// Names a routine from its steps and the local times it happened. Public so a
/// test can check the wording directly, without going through detection.
String routineNameFrom(List<RoutineStep> steps, Iterable<DateTime> startTimes) {
  final DateTime? first = startTimes.isEmpty ? null : startTimes.first;
  final int hour = first?.hour ?? 8;
  final String suffix = hour >= 17 || hour < 5
      ? 'evening'
      : hour >= 12
      ? 'afternoon'
      : 'morning';
  final String text = steps
      .map(
        (RoutineStep s) =>
            '${s.action} ${s.params.values.join(' ')} ${s.label ?? ''}',
      )
      .join(' ')
      .toLowerCase();
  const List<String> keywords = <String>[
    'ski',
    'school',
    'work',
    'office',
    'gym',
    'bus',
    'swim',
    'run',
    'church',
    'hospital',
  ];
  String? topic;
  for (final String word in keywords) {
    if (RegExp('\\b$word\\b').hasMatch(text)) {
      topic = word;
      break;
    }
  }
  final bool sleepWord = RegExp(r'\b(sleep|bed|bedtime|night)\b')
      .hasMatch(text);
  final bool onlyAlarm =
      steps.every((RoutineStep s) => s.action == 'alarm_set') &&
      steps.isNotEmpty;
  if (sleepWord || (onlyAlarm && (hour >= 21 || hour < 5))) {
    return 'sleep alarm';
  }
  if (topic != null) {
    // "bus" is the common ski-morning step; only name the bus alone when
    // nothing more specific named the morning.
    if (topic == 'bus' && suffix == 'morning') return 'bus morning';
    return '$topic $suffix';
  }
  if (onlyAlarm) return '$suffix alarm';
  final String what = _stepNoun(steps.first);
  return '$what $suffix'.trim();
}

String _stepNoun(RoutineStep step) {
  final Object? app = step.params['app_name'];
  if (app != null && app.toString().trim().isNotEmpty) {
    return app.toString().trim().toLowerCase();
  }
  final Object? command = step.params['command'];
  if (command != null && command.toString().trim().isNotEmpty) {
    return command.toString().trim().toLowerCase();
  }
  switch (step.action) {
    case 'alarm_set':
      return 'alarm';
    case 'timer_set':
      return 'timer';
    case 'play_music':
      return 'music';
    case 'flashlight':
      return 'torch';
    case 'leave':
      return 'leave';
  }
  final String words = step.action.replaceAll('_', ' ').trim();
  return words.isEmpty ? 'routine' : words;
}

String _stepsText(List<RoutineStep> steps) {
  final List<String> nouns = <String>[];
  for (final RoutineStep step in steps) {
    if (step.action == 'leave') continue;
    final String noun = _stepNoun(step);
    if (noun.trim().isEmpty) continue;
    if (!nouns.contains(noun)) nouns.add(noun);
  }
  final List<String> use = nouns.isEmpty
      ? <String>[for (final RoutineStep s in steps) _stepNoun(s)]
      : nouns;
  if (use.isEmpty) return 'routine';
  if (use.length == 1) return use.first;
  if (use.length == 2) return '${use[0]} and ${use[1]}';
  return '${use.sublist(0, use.length - 1).join(', ')} and ${use.last}';
}

String _keywordFromName(String name) {
  const Set<String> generic = <String>{
    'morning',
    'afternoon',
    'evening',
    'alarm',
    'routine',
  };
  for (final String word in name.toLowerCase().split(RegExp(r'\s+'))) {
    if (word.isNotEmpty && !generic.contains(word)) return word;
  }
  return '';
}

String _timeLabel(DateTime at) {
  final String minute = at.minute.toString().padLeft(2, '0');
  return '${at.hour}:$minute';
}

const List<String> _weekdayNames = <String>[
  'Monday',
  'Tuesday',
  'Wednesday',
  'Thursday',
  'Friday',
  'Saturday',
  'Sunday',
];

const List<String> _weekdayPlurals = <String>[
  'Mondays',
  'Tuesdays',
  'Wednesdays',
  'Thursdays',
  'Fridays',
  'Saturdays',
  'Sundays',
];

const List<String> _monthNames = <String>[
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];

String _weekdayPlural(int weekday) => _weekdayPlurals[(weekday - 1) % 7];

String _longDate(DateTime at) =>
    '${_weekdayNames[(at.weekday - 1) % 7]} ${at.day} '
    '${_monthNames[at.month - 1]} ${at.year}';

/// The routines engine for this device.
class Routines extends ChangeNotifier {
  Routines({
    NexusStore? store,
    DateTime Function()? clock,
    RoutineAlarmScheduler? alarmScheduler,
  }) : _store = store,
       _clock = clock ?? DateTime.now,
       _alarmScheduler = alarmScheduler ?? const NexusRoutineAlarmScheduler();

  static Routines? _instance;

  static Routines get instance => _instance ??= Routines();

  @visibleForTesting
  static void resetForTest() => _instance = null;

  NexusStore? _store;
  DateTime Function() _clock;
  RoutineAlarmScheduler _alarmScheduler;
  Future<void> Function(String line)? _broadcastRoutine;
  void Function(Routine routine, String line)? onOffer;
  Future<RoutineStepResult> Function(RoutineStep step)? stepRunner;

  final List<ActionObservation> _history = <ActionObservation>[];
  final List<Routine> _routines = <Routine>[];
  String? _pendingOfferId;
  bool _loaded = false;

  List<ActionObservation> get history =>
      List<ActionObservation>.unmodifiable(_history);
  List<Routine> get routines => List<Routine>.unmodifiable(_routines);
  String? get pendingOfferId => _pendingOfferId;
  Routine? get pendingOffer {
    final String? id = _pendingOfferId;
    if (id == null) return null;
    for (final Routine r in _routines) {
      if (r.id == id) return r;
    }
    return null;
  }

  bool get isLoaded => _loaded;

  /// Wires the store, mesh broadcast, offer speaker and step handlers. Safe to
  /// call again when a screen mounts; a different store reloads its own state.
  void attach({
    NexusStore? store,
    DateTime Function()? clock,
    RoutineAlarmScheduler? alarmScheduler,
    Future<void> Function(String line)? broadcastRoutine,
    void Function(Routine routine, String line)? onOffer,
    Future<RoutineStepResult> Function(RoutineStep step)? stepRunner,
  }) {
    bool reload = false;
    if (store != null && !identical(store, _store)) {
      _store = store;
      _loaded = false;
      reload = true;
    }
    if (clock != null) _clock = clock;
    if (alarmScheduler != null) _alarmScheduler = alarmScheduler;
    if (broadcastRoutine != null) _broadcastRoutine = broadcastRoutine;
    if (onOffer != null) this.onOffer = onOffer;
    if (stepRunner != null) this.stepRunner = stepRunner;
    if (reload) unawaited(load());
  }

  Future<void> ensureLoaded() async {
    if (!_loaded) await load();
  }

  /// Reads this device's saved routine list and action history.
  Future<void> load() async {
    _loaded = true;
    final NexusStore? store = _store;
    if (store == null) {
      notifyListeners();
      return;
    }
    final List<String> rawHistory = store.routineHistory;
    final List<String> rawRoutines = store.agentRoutines;
    _history
      ..clear()
      ..addAll(
        rawHistory
            .map(ActionObservation.fromJsonLine)
            .whereType<ActionObservation>(),
      );
    _routines
      ..clear()
      ..addAll(
        rawRoutines.map(Routine.fromJsonLine).whereType<Routine>(),
      );
    // Clean a legacy state file that still carries a URL in routine history.
    final List<String> cleanHistory = <String>[
      for (final ActionObservation o in _history) jsonEncode(o.toJson()),
    ];
    final List<String> cleanRoutines = <String>[
      for (final Routine r in _routines) r.toJsonLine(),
    ];
    if (!listEquals(rawHistory, cleanHistory) ||
        !listEquals(rawRoutines, cleanRoutines)) {
      store.routineHistory = cleanHistory;
      store.agentRoutines = cleanRoutines;
      await store.save();
    }
    notifyListeners();
  }

  Future<void> _persist() async {
    final NexusStore? store = _store;
    if (store == null) return;
    store.routineHistory = <String>[
      for (final ActionObservation o in _history) jsonEncode(o.toJson()),
    ];
    store.agentRoutines = <String>[
      for (final Routine r in _routines) r.toJsonLine(),
    ];
    await store.save();
  }

  void _broadcast(Routine routine) {
    final Future<void> Function(String line)? send = _broadcastRoutine;
    if (send == null) return;
    unawaited(send(routine.toJsonLine()));
  }

  /// Adopts a routine line shared by a paired device; never re-broadcasts.
  Future<void> adoptRemote(String line) async {
    await ensureLoaded();
    Routine? incoming;
    try {
      incoming = syncSafeRoutineFromJson(jsonDecode(line));
    } catch (_) {
      return;
    }
    if (incoming == null) return;
    final int index = _routines.indexWhere((Routine r) => r.id == incoming!.id);
    if (index < 0) {
      if (_routines.length >= kSyncedRoutineMaxCount) return;
      _routines.add(incoming);
    } else {
      _routines[index] = incoming;
    }
    await _persist();
    notifyListeners();
  }

  /// Records one real action with its local time. Canonicalizes the action to
  /// the routine vocabulary and refreshes patterns.
  Future<ActionObservation> recordAction(
    String action,
    Map<String, dynamic> args, {
    DateTime? at,
    String? label,
    bool detect = true,
  }) async {
    await ensureLoaded();
    final String canonical = canonicalRoutineAction(action);
    final DateTime when = (at ?? _clock()).toLocal();
    final Map<String, dynamic> params = canonicalRoutineParams(canonical, args);
    if (kPrivateRoutineHistoryActions.contains(canonical)) {
      // Do not persist a URL, query or clipboard text. Return the observation
      // to the caller, but keep it out of history and state.json.
      return ActionObservation(
        action: canonical,
        at: when,
        params: const <String, dynamic>{},
        label: redactUrlsInText(label ?? ''),
      );
    }
    final ActionObservation observation = ActionObservation(
      action: canonical,
      at: when,
      params: params,
      label: label == null ? null : redactUrlsInText(label),
    );
    final Set<String> knownIds = <String>{
      for (final Routine r in _routines) r.id,
    };
    _history.add(observation);
    _history.sort(
      (ActionObservation a, ActionObservation b) => a.at.compareTo(b.at),
    );
    if (_history.length > kRoutineHistoryLimit) {
      _history.removeRange(0, _history.length - kRoutineHistoryLimit);
    }
    if (detect) {
      final List<Routine> detected = detectPatterns();
      await _persist();
      notifyListeners();
      // Offer on a later trigger, never on the occurrence that first completed
      // the pattern. A routine that existed before this action and whose first
      // step just ran is the "next time the first action is spoken" moment.
      for (final Routine r in detected) {
        if (knownIds.contains(r.id)) continue;
        // Newly detected here: wait for the next sensible moment.
      }
      await _maybeOfferForObservation(
        observation,
        skipIds: <String>{
          for (final Routine r in detected)
            if (!knownIds.contains(r.id)) r.id,
        },
      );
      return observation;
    }
    await _persist();
    notifyListeners();
    return observation;
  }

  /// Looks for the same sequence of two or more actions within 15 minutes on
  /// at least three different days, with start times within 20 minutes.
  List<Routine> detectPatterns() {
    final Map<String, List<_CandidateOccurrence>> grouped =
        <String, List<_CandidateOccurrence>>{};
    final Map<String, List<ActionObservation>> byDay =
        <String, List<ActionObservation>>{};
    for (final ActionObservation o in _history) {
      byDay.putIfAbsent(o.dayKey, () => <ActionObservation>[]).add(o);
    }
    for (final List<ActionObservation> day in byDay.values) {
      day.sort(
        (ActionObservation a, ActionObservation b) => a.at.compareTo(b.at),
      );
      final List<ActionObservation> burst = <ActionObservation>[];
      void closeBurst() {
        if (burst.length < 2) {
          burst.clear();
          return;
        }
        for (int start = 0; start < burst.length - 1; start++) {
          for (int end = start + 2; end <= burst.length; end++) {
            final List<ActionObservation> slice = burst.sublist(start, end);
            final List<RoutineStep> steps = <RoutineStep>[
              for (final ActionObservation o in slice)
                RoutineStep(
                  action: o.action,
                  params: Map<String, dynamic>.of(o.params),
                  label: o.label,
                ),
            ];
            final String signature = steps
                .map((RoutineStep s) => s.signature)
                .join('>');
            final DateTime at = slice.first.at;
            grouped
                .putIfAbsent(signature, () => <_CandidateOccurrence>[])
                .add(
                  _CandidateOccurrence(
                    signature: signature,
                    steps: steps,
                    occurrence: RoutineOccurrence(
                      at: at,
                      stepTimes: <DateTime>[
                        for (final ActionObservation o in slice) o.at,
                      ],
                    ),
                  ),
                );
          }
        }
        burst.clear();
      }

      for (final ActionObservation o in day) {
        if (burst.isNotEmpty &&
            o.at.difference(burst.last.at) > kRoutineStepGap) {
          closeBurst();
        }
        burst.add(o);
      }
      closeBurst();
    }

    final List<_DetectedCluster> clusters = <_DetectedCluster>[];
    for (final MapEntry<String, List<_CandidateOccurrence>> entry
        in grouped.entries) {
      final List<_CandidateOccurrence> list = entry.value
        ..sort(
          (_CandidateOccurrence a, _CandidateOccurrence b) =>
              a.minute.compareTo(b.minute),
        );
      _DetectedCluster? best;
      for (int i = 0; i < list.length; i++) {
        final List<_CandidateOccurrence> cluster = <_CandidateOccurrence>[];
        final Set<String> days = <String>{};
        for (int j = i; j < list.length; j++) {
          if (list[j].minute - list[i].minute > kRoutineTimeWindow.inMinutes) {
            break;
          }
          if (days.add(list[j].occurrence.dayKey)) {
            cluster.add(list[j]);
          }
        }
        if (days.length < kRoutineMinDays) continue;
        final int span = cluster.last.minute - cluster.first.minute;
        if (best == null ||
            cluster.length > best.items.length ||
            (cluster.length == best.items.length && span < best.spanMinutes)) {
          best = _DetectedCluster(
            steps: list[i].steps,
            items: cluster,
            spanMinutes: span,
          );
        }
      }
      if (best != null) clusters.add(best);
    }

    // Prefer longer sequences, and drop a shorter sub-sequence of a chosen
    // longer routine on the same occurrences.
    clusters.sort((_DetectedCluster a, _DetectedCluster b) {
      final int byLen = b.steps.length.compareTo(a.steps.length);
      if (byLen != 0) return byLen;
      return b.items.length.compareTo(a.items.length);
    });
    final List<_DetectedCluster> chosen = <_DetectedCluster>[];
    for (final _DetectedCluster c in clusters) {
      final bool covered = chosen.any((_DetectedCluster longer) {
        if (longer.steps.length <= c.steps.length) return false;
        final bool sub = _isContiguousSubsequence(c.steps, longer.steps);
        if (!sub) return false;
        final Set<String> longerDays = <String>{
          for (final RoutineOccurrence o in longer.items.map(
            (_CandidateOccurrence i) => i.occurrence,
          ))
            o.dayKey,
        };
        return c.items.every(
          (_CandidateOccurrence i) => longerDays.contains(i.occurrence.dayKey),
        );
      });
      if (!covered) chosen.add(c);
    }

    final List<Routine> touched = <Routine>[];
    final Set<String> seenIds = <String>{};
    for (final _DetectedCluster cluster in chosen) {
      final String signature = cluster.steps
          .map((RoutineStep s) => s.signature)
          .join('>');
      final String id = 'routine-${_stableHash(signature)}';
      seenIds.add(id);
      final List<RoutineOccurrence> occurrences =
          <RoutineOccurrence>[
            for (final _CandidateOccurrence item in cluster.items)
              item.occurrence,
          ]..sort(
            (RoutineOccurrence a, RoutineOccurrence b) => a.at.compareTo(b.at),
          );
      final String name = routineNameFrom(cluster.steps, <DateTime>[
        for (final RoutineOccurrence o in occurrences) o.at,
      ]);
      final int existingIndex = _routines.indexWhere((Routine r) => r.id == id);
      final Routine updated = existingIndex >= 0
          ? _routines[existingIndex].copyWith(
              name: name,
              steps: cluster.steps,
              occurrences: occurrences,
            )
          : Routine(
              id: id,
              name: name,
              steps: cluster.steps,
              occurrences: occurrences,
            );
      if (existingIndex >= 0) {
        final bool changed =
            _routines[existingIndex].toJsonLine() != updated.toJsonLine();
        _routines[existingIndex] = updated;
        if (changed) {
          touched.add(updated);
          _broadcast(updated);
        }
      } else {
        _routines.add(updated);
        touched.add(updated);
        _broadcast(updated);
      }
    }
    // A longer routine found as the burst grew supersedes an earlier shorter
    // sub-sequence routine from the same days (alarm+leave -> alarm+leave+bus).
    _routines.removeWhere((Routine r) {
      if (seenIds.contains(r.id)) return false;
      return chosen.any((_DetectedCluster longer) {
        if (longer.steps.length <= r.steps.length) return false;
        if (!_isContiguousSubsequence(r.steps, longer.steps)) return false;
        final Set<String> longerDays = <String>{
          for (final _CandidateOccurrence i in longer.items)
            i.occurrence.dayKey,
        };
        return r.occurrences.every(
          (RoutineOccurrence o) => longerDays.contains(o.dayKey),
        );
      });
    });
    // Keep routines the history no longer clusters (old ones) so a user's
    // saved answer and name survive unless explicitly deleted.
    return touched;
  }

  bool _isContiguousSubsequence(
    List<RoutineStep> small,
    List<RoutineStep> big,
  ) {
    if (small.length > big.length) return false;
    for (int start = 0; start + small.length <= big.length; start++) {
      bool ok = true;
      for (int i = 0; i < small.length; i++) {
        if (small[i].signature != big[start + i].signature) {
          ok = false;
          break;
        }
      }
      if (ok) return true;
    }
    return false;
  }

  Future<void> _maybeOfferForObservation(
    ActionObservation obs, {
    Set<String> skipIds = const <String>{},
  }) async {
    for (final Routine r in List<Routine>.of(_routines)) {
      if (skipIds.contains(r.id)) continue;
      if (r.steps.isEmpty) continue;
      if (!_stepMatchesObservation(r.steps.first, obs)) continue;
      if (!_shouldOffer(r, obs.at)) continue;
      await _offer(r, obs.at);
      return;
    }
  }

  bool _stepMatchesObservation(RoutineStep step, ActionObservation obs) {
    if (step.action != obs.action) return false;
    return _signatureParams(step.params) == _signatureParams(obs.params);
  }

  bool _shouldOffer(Routine routine, DateTime now) {
    if (routine.decision == RoutineDecision.declined ||
        routine.decision == RoutineDecision.never ||
        routine.decision == RoutineDecision.accepted) {
      return false;
    }
    final DateTime? last = routine.lastOfferedAt;
    if (last != null &&
        last.year == now.year &&
        last.month == now.month &&
        last.day == now.day) {
      return false;
    }
    return true;
  }

  Future<String?> _offer(Routine routine, DateTime at) async {
    final int index = _routines.indexWhere((Routine r) => r.id == routine.id);
    if (index < 0) return null;
    final Routine offered = routine.copyWith(
      decision: routine.decision == RoutineDecision.none
          ? RoutineDecision.none
          : routine.decision,
      lastOfferedAt: at,
    );
    _routines[index] = offered;
    _pendingOfferId = offered.id;
    final String line = offered.offerLine();
    NexusLog.line('NEXUS routine: offer "[redacted]"');
    await _persist();
    _broadcast(offered);
    notifyListeners();
    onOffer?.call(offered, line);
    return line;
  }

  /// Offers a routine at a sensible moment: same local time within 20 minutes
  /// on a weekday it has happened, and not already offered today or declined.
  Future<String?> offerDue({DateTime? now}) async {
    await ensureLoaded();
    final DateTime t = (now ?? _clock()).toLocal();
    Routine? due;
    for (final Routine r in _routines) {
      if (!_shouldOffer(r, t)) continue;
      for (final RoutineOccurrence o in r.occurrences) {
        final int diff = (o.minuteOfDay - (t.hour * 60 + t.minute)).abs();
        if (o.weekday == t.weekday && diff <= kRoutineTimeWindow.inMinutes) {
          due = r;
          break;
        }
      }
      if (due != null) break;
    }
    if (due == null) return null;
    return _offer(due, t);
  }

  /// Answers the pending offer with yes, later, no or never. Returns null when
  /// the text is not an answer to an open offer.
  Future<RoutineReply?> answerOffer(String text, {DateTime? now}) async {
    await ensureLoaded();
    final Routine? routine = pendingOffer;
    if (routine == null) return null;
    final String lower = text.trim().toLowerCase();
    final RoutineDecision? answer = _parseOfferAnswer(lower);
    if (answer == null) return null;
    final DateTime t = (now ?? _clock()).toLocal();
    final DateTime? offeredAt = routine.lastOfferedAt;
    if (offeredAt == null || t.isAfter(offeredAt.add(kRoutineOfferTimeout))) {
      _pendingOfferId = null;
      notifyListeners();
      return null;
    }
    final int index = _routines.indexWhere((Routine r) => r.id == routine.id);
    if (index < 0) return null;
    _pendingOfferId = null;
    if (answer == RoutineDecision.accepted) {
      final Routine accepted = _routines[index].copyWith(decision: answer);
      _routines[index] = accepted;
      await _persist();
      _broadcast(accepted);
      notifyListeners();
      return runRoutine(accepted, now: t);
    }
    final Routine updated = _routines[index].copyWith(
      decision: answer,
      lastOfferedAt: answer == RoutineDecision.later
          ? null
          : _routines[index].lastOfferedAt,
    );
    _routines[index] = updated;
    await _persist();
    _broadcast(updated);
    notifyListeners();
    switch (answer) {
      case RoutineDecision.later:
        return RoutineReply(
          'Okay — I will ask again later about ${updated.name}.',
          routine: updated,
          decision: updated.decision,
        );
      case RoutineDecision.never:
        return RoutineReply(
          'Okay — I will never ask about ${updated.name} again.',
          routine: updated,
          decision: updated.decision,
        );
      case RoutineDecision.declined:
        return RoutineReply(
          'Okay — I won\'t ask about ${updated.name} again.',
          routine: updated,
          decision: updated.decision,
        );
      default:
        return RoutineReply('Okay.', routine: updated);
    }
  }

  RoutineDecision? _parseOfferAnswer(String lower) {
    final String said = _stripEnd(lower);
    if (RegExp(
      r"^(?:never|never again|do not ask again|don't ask again|dont ask again|forget it)$",
    ).hasMatch(said)) {
      return RoutineDecision.never;
    }
    if (RegExp(r'^(?:no|nope|nah|non|cancel|no thanks|no thank you)$')
        .hasMatch(said)) {
      return RoutineDecision.declined;
    }
    if (RegExp(
      r'^(?:later|not now|not today|maybe later|ask me later|remind me later|not yet)$',
    ).hasMatch(said)) {
      return RoutineDecision.later;
    }
    if (RegExp(
      r'^(?:yes|yeah|yep|yup|sure|ok|okay|oui|ouais|do it|run it|go ahead|please do)$',
    ).hasMatch(said)) {
      return RoutineDecision.accepted;
    }
    return null;
  }

  /// A routine explicitly named or requested ("ski morning", "do my ski
  /// morning again"), or null.
  Routine? findRoutineForUtterance(String text) {
    final String lower = text.trim().toLowerCase();
    if (lower.isEmpty) return null;
    for (final Routine r in _routines) {
      final String name = r.name.toLowerCase();
      if (name.isEmpty) continue;
      final String escaped = RegExp.escape(name);
      if (RegExp(
        r'^(?:do|run|start|replay)\s+(?:my\s+)?' +
            escaped +
            r'(?:\s+again)?[?.!]*$',
      ).hasMatch(lower)) {
        return r;
      }
      if (RegExp(r'^(?:my\s+)?' + escaped + r'(?:\s+again)?[?.!]*$')
          .hasMatch(lower)) {
        return r;
      }
      if (RegExp(r'\b' + escaped + r'\b').hasMatch(lower) &&
          RegExp(r'\b(?:do|run|start|again|routine)\b').hasMatch(lower)) {
        return r;
      }
    }
    return null;
  }

  /// Handles one spoken/typed utterance about routines: an answer to an open
  /// offer, a "what time did I … last time" question, or an explicit routine
  /// request. Returns null when it is not a routine utterance.
  Future<RoutineReply?> handleUtterance(String text, {DateTime? now}) async {
    await ensureLoaded();
    final RoutineReply? answered = await answerOffer(text, now: now);
    if (answered != null) return answered;
    // A non-empty phrase that is not an answer means the user moved on. The
    // old offer must not swallow a later unrelated "yes".
    if (_pendingOfferId != null && text.trim().isNotEmpty) {
      _pendingOfferId = null;
      notifyListeners();
    }
    final String? last = answerLastTimeQuestion(text);
    if (last != null) return RoutineReply(last);
    final Routine? routine = findRoutineForUtterance(text);
    if (routine != null) return runRoutine(routine, now: now);
    return null;
  }

  /// Runs every step in order through the existing handlers; alarm steps go to
  /// Nexus's own alarm scheduler. Logs the run line exactly once.
  Future<RoutineReply> runRoutine(Routine routine, {DateTime? now}) async {
    await ensureLoaded();
    final DateTime t = (now ?? _clock()).toLocal();
    NexusLog.line(
      'NEXUS routine: run "[redacted]" steps=${routine.steps.length}',
    );
    final List<String> parts = <String>[];
    bool allOk = true;
    for (final RoutineStep step in routine.steps) {
      RoutineStepResult result;
      try {
        if (step.action == 'alarm_set') {
          if (!_validAlarmParams(step.params)) {
            result = const RoutineStepResult(false, 'refused invalid alarm');
          } else {
            result = await _runAlarmStep(step, t);
          }
        } else if (step.action == 'timer_set' &&
            !_validTimerParams(step.params)) {
          result = const RoutineStepResult(false, 'refused invalid timer');
        } else if (stepRunner != null) {
          result = await stepRunner!(step);
        } else if (step.action == 'leave') {
          result = const RoutineStepResult(true, 'leave');
        } else {
          result = RoutineStepResult(false, 'no handler for ${step.action}');
        }
      } catch (error) {
        result = RoutineStepResult(false, '${step.action} failed: $error');
      }
      if (!result.ok) allOk = false;
      final String tidy = result.message.trim().replaceFirst(
        RegExp(r'[.]+$'),
        '',
      );
      parts.add(tidy.isEmpty ? _stepNoun(step) : tidy);
    }
    final String summary = allOk
        ? 'Done: ${parts.join(', ')}.'
        : 'Partly done: ${parts.join(', ')}.';
    return RoutineReply(summary, ran: true, routine: routine);
  }

  Future<RoutineStepResult> _runAlarmStep(
    RoutineStep step,
    DateTime now,
  ) async {
    if (!_validAlarmParams(step.params)) {
      return const RoutineStepResult(false, 'refused invalid alarm');
    }
    final int hour = step.params['hour'] as int;
    final int minute = step.params['minute'] as int;
    final bool ok = await _alarmScheduler.schedule(
      hour: hour,
      minute: minute,
      now: now,
      label: step.label,
    );
    if (ok) {
      await recordAction(
        'alarm_set',
        <String, dynamic>{'hour': hour, 'minute': minute},
        at: now,
        label: step.label,
        detect: true,
      );
    }
    final String hh = hour.toString().padLeft(2, '0');
    final String mm = minute.toString().padLeft(2, '0');
    return RoutineStepResult(ok, ok ? 'alarm $hh:$mm' : 'alarm failed');
  }

  /// Answers "what time did I leave for ski last time?" from the stored action
  /// history. Returns null when [text] is not that kind of question; when it is
  /// and nothing real was recorded, it says so instead of inventing a time.
  String? answerLastTimeQuestion(String text) {
    final String lower = text.trim().toLowerCase();
    if (!RegExp(r'^(?:what time|when) did i\b').hasMatch(lower)) return null;
    if (!lower.contains('last')) return null;
    final RegExpMatch? match = RegExp(
      r'^(?:what time|when) did i(?:\s+(leave|go|head|start|do|set|open|get up|wake up))?'
      r'(?:\s+(?:for|to))?\s+(.+?)\s+last(?:\s+time)?[?.!]*$',
    ).firstMatch(lower);
    if (match == null) return null;
    final String verb = (match.group(1) ?? '').trim();
    final String subject = (match.group(2) ?? '').trim();
    final String keyword = subject.isEmpty ? verb : subject;
    if (keyword.isEmpty) return null;
    ActionObservation? found;
    for (int i = _history.length - 1; i >= 0; i--) {
      final ActionObservation o = _history[i];
      final String hay =
          '${o.action} ${o.params.values.join(' ')} ${o.label ?? ''}'
              .toLowerCase();
      if (hay.contains(keyword)) {
        if (verb == 'leave' &&
            !hay.contains('leave') &&
            !o.action.contains('leave') &&
            !(o.label ?? '').toLowerCase().contains('left')) {
          continue;
        }
        found = o;
        break;
      }
    }
    if (found == null) return 'I don\'t have a recorded time yet.';
    final String time = _timeLabel(found.at);
    final String date = _longDate(found.at);
    if (verb == 'leave' || found.action.contains('leave')) {
      return 'You left for $keyword last time at $time on $date.';
    }
    return 'You did $keyword last time at $time on $date.';
  }
}

class _CandidateOccurrence {
  _CandidateOccurrence({
    required this.signature,
    required this.steps,
    required this.occurrence,
  });

  final String signature;
  final List<RoutineStep> steps;
  final RoutineOccurrence occurrence;
  int get minute => occurrence.at.hour * 60 + occurrence.at.minute;
}

class _DetectedCluster {
  _DetectedCluster({
    required this.steps,
    required this.items,
    required this.spanMinutes,
  });

  final List<RoutineStep> steps;
  final List<_CandidateOccurrence> items;
  final int spanMinutes;
}

String _stripEnd(String text) =>
    text.replaceFirst(RegExp(r'[?.!]+$'), '').trim();
