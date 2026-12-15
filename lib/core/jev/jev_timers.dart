// Timers Nexus set, so "how long is left" and "cancel my timers" can answer
// from this process even though Android's Clock app owns the countdown.
//
// One shared registry, pure Dart, with an injectable clock for tests. A timer
// is remembered by its end time; elapsed entries are pruned whenever the list
// is read.
library;

import 'package:flutter/foundation.dart' show visibleForTesting;

class JevTimerEntry {
  const JevTimerEntry({
    required this.id,
    required this.endsAt,
    required this.totalSeconds,
  });

  final String id;
  final DateTime endsAt;
  final int totalSeconds;
}

class JevTimers {
  JevTimers();

  static JevTimers instance = JevTimers();

  final List<JevTimerEntry> _timers = <JevTimerEntry>[];
  int _nextId = 1;

  /// Remembers a timer Nexus just started.
  JevTimerEntry start(int seconds, {DateTime? now}) {
    final DateTime at = now ?? DateTime.now();
    final JevTimerEntry entry = JevTimerEntry(
      id: 't-${_nextId++}',
      endsAt: at.add(Duration(seconds: seconds)),
      totalSeconds: seconds,
    );
    _timers.add(entry);
    return entry;
  }

  void _prune(DateTime now) {
    _timers.removeWhere((t) => !t.endsAt.isAfter(now));
  }

  /// Seconds left on the timer that ends last, or null when none is running.
  int? remainingSeconds({DateTime? now}) {
    final DateTime at = now ?? DateTime.now();
    _prune(at);
    if (_timers.isEmpty) return null;
    DateTime latest = _timers.first.endsAt;
    for (final JevTimerEntry timer in _timers) {
      if (timer.endsAt.isAfter(latest)) latest = timer.endsAt;
    }
    final int secs = latest.difference(at).inSeconds;
    return secs < 0 ? 0 : secs;
  }

  /// Seconds left per running timer, soonest first.
  List<int> pendingSeconds({DateTime? now}) {
    final DateTime at = now ?? DateTime.now();
    _prune(at);
    final List<JevTimerEntry> sorted = List<JevTimerEntry>.of(_timers)
      ..sort((a, b) => a.endsAt.compareTo(b.endsAt));
    return <int>[
      for (final JevTimerEntry t in sorted)
        t.endsAt.difference(at).inSeconds.clamp(0, 1 << 30),
    ];
  }

  /// Clears every timer Nexus tracks. Returns how many were running.
  int cancelAll() {
    final int count = _timers.length;
    _timers.clear();
    return count;
  }

  @visibleForTesting
  void clear() => _timers.clear();
}

/// A length of time in words a person would say: "10 minutes", "1 minute 30
/// seconds", "45 seconds", "1 hour 5 minutes".
String jevDurationText(int seconds) {
  if (seconds <= 0) return '0 seconds';
  if (seconds < 60) {
    return '$seconds ${seconds == 1 ? 'second' : 'seconds'}';
  }
  final int minutes = seconds ~/ 60;
  final int rest = seconds % 60;
  if (minutes < 60) {
    if (rest == 0) {
      return '$minutes ${minutes == 1 ? 'minute' : 'minutes'}';
    }
    return '$minutes min $rest sec';
  }
  final int hours = minutes ~/ 60;
  final int spare = minutes % 60;
  final String head = '$hours ${hours == 1 ? 'hour' : 'hours'}';
  if (spare == 0) return head;
  return '$head $spare min';
}
