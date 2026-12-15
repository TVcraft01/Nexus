// Routine detection: watch repeated action sequences over days, offer once,
// and only run one after the user says its word.
library;

import 'dart:convert';

/// One command in a routine, with the exact device action needed to replay it.
class JevRoutineStep {
  const JevRoutineStep({
    required this.action,
    required this.args,
    required this.label,
  });

  final String action;
  final Map<String, Object?> args;
  final String label;

  String get key {
    final List<String> keys = args.keys.toList()..sort();
    final Map<String, Object?> sorted = <String, Object?>{
      for (final String k in keys) k: args[k],
    };
    return '$action:${jsonEncode(sorted)}';
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'action': action,
    'args': args,
    'label': label,
  };

  static JevRoutineStep? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final String action = raw['action']?.toString() ?? '';
    if (action.isEmpty) return null;
    final Map<String, Object?> args = <String, Object?>{};
    final dynamic rawArgs = raw['args'];
    if (rawArgs is Map) {
      for (final MapEntry<dynamic, dynamic> e in rawArgs.entries) {
        args[e.key.toString()] = e.value;
      }
    }
    return JevRoutineStep(
      action: action,
      args: args,
      label: raw['label']?.toString() ?? action,
    );
  }
}

/// A sequence of steps seen in one session on one day.
class JevRoutineTrace {
  const JevRoutineTrace({
    required this.day,
    required this.dayPart,
    required this.steps,
  });

  final String day;
  final String dayPart;
  final List<JevRoutineStep> steps;

  Map<String, Object?> toJson() => <String, Object?>{
    'day': day,
    'dayPart': dayPart,
    'steps': <Map<String, Object?>>[
      for (final JevRoutineStep s in steps) s.toJson(),
    ],
  };

  static JevRoutineTrace? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final String day = raw['day']?.toString() ?? '';
    final String dayPart = raw['dayPart']?.toString() ?? '';
    final dynamic rawSteps = raw['steps'];
    if (day.isEmpty || dayPart.isEmpty || rawSteps is! List) return null;
    final List<JevRoutineStep> steps = <JevRoutineStep>[];
    for (final dynamic item in rawSteps) {
      final JevRoutineStep? step = JevRoutineStep.fromJson(item);
      if (step != null) steps.add(step);
    }
    if (steps.isEmpty) return null;
    return JevRoutineTrace(day: day, dayPart: dayPart, steps: steps);
  }
}

/// A routine Nexus has seen repeat and is allowed to offer once.
class JevRoutineCandidate {
  const JevRoutineCandidate({
    required this.name,
    required this.signature,
    required this.steps,
  });

  final String name;
  final String signature;
  final List<JevRoutineStep> steps;

  String get offerLine =>
      'say $name and i do your ${steps.length} $name '
      '${steps.length == 1 ? 'step' : 'steps'}';
}

/// Detects repeated ordered action sequences on different days.
class JevRoutineEngine {
  JevRoutineEngine({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  /// Tests can pin the clock without waiting for real days to pass.
  static DateTime Function()? debugClock;

  final DateTime Function() _clock;

  final List<JevRoutineTrace> _traces = <JevRoutineTrace>[];
  final Set<String> _offered = <String>{};
  final List<JevRoutineStep> _current = <JevRoutineStep>[];
  DateTime? _lastAt;
  String? _currentDay;
  String? _currentDayPart;

  DateTime _now() => debugClock?.call() ?? _clock();

  List<JevRoutineTrace> get traces =>
      List<JevRoutineTrace>.unmodifiable(_traces);
  Set<String> get offered => Set<String>.unmodifiable(_offered);

  void load(Map<String, dynamic> data) {
    _traces.clear();
    _offered.clear();
    _current.clear();
    _lastAt = null;
    _currentDay = null;
    _currentDayPart = null;
    final dynamic rawTraces = data['traces'];
    if (rawTraces is List) {
      for (final dynamic item in rawTraces) {
        final JevRoutineTrace? trace = JevRoutineTrace.fromJson(item);
        if (trace != null) _traces.add(trace);
      }
    }
    final dynamic rawOffered = data['offered'];
    if (rawOffered is List) {
      for (final dynamic item in rawOffered) {
        final String s = item?.toString() ?? '';
        if (s.isNotEmpty) _offered.add(s);
      }
    }
  }

  Map<String, dynamic> save() => <String, dynamic>{
    'traces': <Map<String, Object?>>[
      for (final JevRoutineTrace t in _traces) t.toJson(),
      // The session in progress survives a restart too, so a routine seen
      // yesterday can still repeat today after the app was closed.
      if (_current.isNotEmpty && _currentDay != null && _currentDayPart != null)
        JevRoutineTrace(
          day: _currentDay!,
          dayPart: _currentDayPart!,
          steps: List<JevRoutineStep>.of(_current),
        ).toJson(),
    ],
    'offered': _offered.toList(),
  };

  /// Records one successful action. Returns a routine offer the first time a
  /// repeated sequence is complete, and marks it offered immediately so it is
  /// never shown twice. It never runs any action itself.
  JevRoutineCandidate? record(JevRoutineStep step, {DateTime? at}) {
    final DateTime when = at ?? _now();
    final String day = _dayKey(when);
    final String dayPart = _dayPart(when.hour);
    if (_lastAt != null &&
        (day != _currentDay ||
            dayPart != _currentDayPart ||
            when.difference(_lastAt!).inMinutes > 20)) {
      _flushCurrent();
    }
    _current.add(step);
    _lastAt = when;
    _currentDay = day;
    _currentDayPart = dayPart;
    final JevRoutineCandidate? offer = _nextOffer();
    if (offer != null) _offered.add(offer.signature);
    return offer;
  }

  /// Returns the routine the user just named, or null. Only an explicit word
  /// ("morning", "run morning") matches.
  JevRoutineCandidate? trigger(String phrase) {
    final String norm = phrase
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z\s]'), ' ')
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ');
    final RegExpMatch? m = RegExp(
      r'^(?:(?:run|do|start|use)\s+)?(morning|afternoon|evening|night)$',
    ).firstMatch(norm);
    if (m == null) return null;
    final String name = m.group(1)!;
    final JevRoutineCandidate? routine = _routineForPart(name);
    return routine;
  }

  JevRoutineCandidate? _routineForPart(String dayPart) {
    final Map<String, ({List<JevRoutineStep> steps, Set<String> days})>
    grouped = _repeatedBySignature(includeCurrent: true);
    String? best;
    for (final MapEntry<
          String,
          ({List<JevRoutineStep> steps, Set<String> days})
        >
        e
        in grouped.entries) {
      if (!e.key.startsWith('$dayPart|')) continue;
      if (e.value.days.length < 2) continue;
      if (best == null || e.value.days.length > grouped[best]!.days.length) {
        best = e.key;
      }
    }
    if (best == null) return null;
    return JevRoutineCandidate(
      name: dayPart,
      signature: best,
      steps: List<JevRoutineStep>.unmodifiable(grouped[best]!.steps),
    );
  }

  JevRoutineCandidate? _nextOffer() {
    final Map<String, ({List<JevRoutineStep> steps, Set<String> days})>
    grouped = _repeatedBySignature(includeCurrent: true);
    for (final MapEntry<
          String,
          ({List<JevRoutineStep> steps, Set<String> days})
        >
        e
        in grouped.entries) {
      if (e.value.days.length < 2) continue;
      if (_offered.contains(e.key)) continue;
      final String dayPart = e.key.split('|').first;
      return JevRoutineCandidate(
        name: dayPart,
        signature: e.key,
        steps: List<JevRoutineStep>.unmodifiable(e.value.steps),
      );
    }
    return null;
  }

  Map<String, ({List<JevRoutineStep> steps, Set<String> days})>
  _repeatedBySignature({required bool includeCurrent}) {
    final Map<String, ({List<JevRoutineStep> steps, Set<String> days})> out =
        <String, ({List<JevRoutineStep> steps, Set<String> days})>{};
    final List<JevRoutineTrace> all = <JevRoutineTrace>[
      ..._traces,
      if (includeCurrent && _current.isNotEmpty)
        JevRoutineTrace(
          day: _currentDay ?? '',
          dayPart: _currentDayPart ?? '',
          steps: List<JevRoutineStep>.of(_current),
        ),
    ];
    for (final JevRoutineTrace trace in all) {
      if (trace.day.isEmpty || trace.dayPart.isEmpty || trace.steps.isEmpty) {
        continue;
      }
      final String signature =
          '${trace.dayPart}|${trace.steps.map((JevRoutineStep s) => s.key).join('>')}';
      final existing = out[signature];
      if (existing == null) {
        out[signature] = (steps: trace.steps, days: <String>{trace.day});
      } else {
        existing.days.add(trace.day);
      }
    }
    return out;
  }

  void _flushCurrent() {
    if (_current.isNotEmpty && _currentDay != null && _currentDayPart != null) {
      _traces.add(
        JevRoutineTrace(
          day: _currentDay!,
          dayPart: _currentDayPart!,
          steps: List<JevRoutineStep>.of(_current),
        ),
      );
      if (_traces.length > 200) {
        _traces.removeRange(0, _traces.length - 200);
      }
    }
    _current.clear();
  }

  static String _dayKey(DateTime at) =>
      '${at.year.toString().padLeft(4, '0')}-'
      '${at.month.toString().padLeft(2, '0')}-'
      '${at.day.toString().padLeft(2, '0')}';

  static String _dayPart(int hour) {
    if (hour >= 5 && hour < 12) return 'morning';
    if (hour >= 12 && hour < 17) return 'afternoon';
    if (hour >= 17 && hour < 22) return 'evening';
    return 'night';
  }
}
