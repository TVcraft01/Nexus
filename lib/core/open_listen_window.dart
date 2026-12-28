// The short open window after Nexus answers.
//
// For two minutes after Nexus last spoke, a follow-up question is accepted
// without the wake word. Only simple spoken questions are answered here:
// time, date, day, battery, alarms/timers that are set, and "what can you do".
// Everything else stays behind the wake word and gets one plain line:
// "Say Nexus first for that." The window resets on each answer.
//
// The chime belongs to a real wake word only. Nothing in this file plays it.
import 'package:flutter/foundation.dart' show debugPrint;

import 'clock_context.dart';
import 'device_actions.dart';

/// What kind of simple question an open-window phrase is.
enum OpenQuestionKind { time, date, day, battery, alarms, timers, capabilities }

/// One reply made in the open window.
class OpenListenReply {
  const OpenListenReply(this.kind, this.spoken, {this.blocked = false});

  final OpenQuestionKind? kind;

  /// Said out loud. One short line.
  final String spoken;

  /// True when the phrase stays behind the wake word.
  final bool blocked;

  /// The line shown on screen; same as [spoken] in the open window.
  String get shown => spoken;
}

/// The line an action or other non-question gets in the open window.
const String kOpenWindowBlockedLine = 'Say Nexus first for that.';

/// Two minutes: how long an answer keeps the open window alive.
const Duration kOpenWindowDuration = Duration(minutes: 2);

String _normalize(String text) => text
    .toLowerCase()
    .replaceAll(RegExp("[’']"), '')
    .replaceAll(RegExp(r'[^a-z0-9\s]'), ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

bool _startsWithAny(String said, List<String> starts) =>
    starts.any((String s) => said == s || said.startsWith('$s '));

/// The simple question [heard] is, or null when it must stay behind the wake
/// word. Deliberately strict: a bare "alarm" or "battery" could be an action or
/// a question, so it returns null and the caller blocks it.
OpenQuestionKind? classifyOpenQuestion(String heard) {
  final String said = _normalize(heard);
  if (said.isEmpty) return null;

  // Time.
  if (_startsWithAny(said, const <String>[
    'what time is it',
    'what time it is',
    'what time is it now',
    'what time do we have',
    'whats the time',
    'what is the time',
    'the time please',
    'tell me the time',
    'current time',
    'time now',
    'todays time',
    'do you know the time',
  ])) {
    return OpenQuestionKind.time;
  }

  // Date.
  if (_startsWithAny(said, const <String>[
    'what is the date',
    'whats the date',
    'what date is it',
    'what is todays date',
    'whats todays date',
    'what is the date today',
    'todays date',
    'current date',
    'the date please',
    'tell me the date',
    'what day of the month is it',
  ])) {
    return OpenQuestionKind.date;
  }

  // Day.
  if (_startsWithAny(said, const <String>[
    'what day is it',
    'what day is today',
    'what day is it today',
    'what day are we',
    'whats today',
    'what is today',
    'whats the day',
    'what is the day',
    'which day is it',
  ])) {
    return OpenQuestionKind.day;
  }

  // Battery.
  if (_startsWithAny(said, const <String>[
    'what is the battery',
    'whats the battery',
    'what is my battery',
    'whats my battery',
    'what is the battery level',
    'whats the battery level',
    'battery level',
    'battery percentage',
    'battery status',
    'how much battery',
    'how much battery do i have',
    'how much battery is left',
    'how much charge',
    'how much charge do i have',
    'what is the charge',
    'whats the charge',
    'how is the battery',
    'how is my battery',
    'is the battery charging',
    'is my battery charging',
    'am i charging',
    'what battery do i have',
  ])) {
    return OpenQuestionKind.battery;
  }

  // Alarms that are set.
  if (_startsWithAny(said, const <String>[
        'what alarms are set',
        'what alarms do i have',
        'what alarms are on',
        'what alarms',
        'which alarms are set',
        'which alarms do i have',
        'which alarms',
        'are any alarms set',
        'are alarms set',
        'do i have any alarms',
        'do i have alarms',
        'what is my next alarm',
        'whats my next alarm',
        'when is my next alarm',
        'when is the next alarm',
        'when is my alarm',
        'next alarm',
        'list alarms',
        'list my alarms',
      ]) ||
      said == 'what alarms and timers are set' ||
      said == 'what timers and alarms are set') {
    return OpenQuestionKind.alarms;
  }

  // Timers that are set. Android has no public list of running timers; the
  // answer says that plainly instead of inventing one.
  if (_startsWithAny(said, const <String>[
    'what timers are set',
    'what timers do i have',
    'what timers are running',
    'what timers',
    'which timers are set',
    'which timers',
    'are any timers set',
    'are timers running',
    'do i have any timers',
    'do i have timers',
    'any timers running',
    'list timers',
    'list my timers',
  ])) {
    return OpenQuestionKind.timers;
  }

  // What Nexus can do.
  if (_startsWithAny(said, const <String>[
    'what can you do',
    'what can you do for me',
    'what can nexus do',
    'what can you help with',
    'what can you help me with',
    'what do you do',
    'what can i ask you',
    'what can i say',
    'what can you answer',
    'what are you able to do',
  ])) {
    return OpenQuestionKind.capabilities;
  }

  return null;
}

/// Tracks the two-minute open window and produces its answers.
class OpenListenWindow {
  OpenListenWindow({
    this.duration = kOpenWindowDuration,
    DateTime Function()? clock,
    this.deviceAction,
  }) : _clock = clock ?? DateTime.now;

  final Duration duration;
  final DateTime Function() _clock;

  /// Device query used for battery and alarms when available.
  final Future<ActionResult> Function(String action, Map<String, dynamic> args)?
  deviceAction;

  DateTime? _until;

  /// True while the last answer is still inside the two-minute window.
  bool get isOpen {
    final DateTime? until = _until;
    return until != null && _clock().isBefore(until);
  }

  /// Time left in the window, or zero when closed.
  Duration get remaining {
    final DateTime? until = _until;
    if (until == null) return Duration.zero;
    final Duration left = until.difference(_clock());
    return left.isNegative ? Duration.zero : left;
  }

  /// Opens (or resets) the window from now, or from [at].
  void reset([DateTime? at]) {
    _until = (at ?? _clock()).add(duration);
  }

  void close() {
    _until = null;
  }

  /// Answers [heard] in the open window. Any answer resets the window.
  Future<OpenListenReply> answer(String heard) async {
    final String said = heard.trim();
    final OpenQuestionKind? kind = classifyOpenQuestion(said);
    if (kind == null) {
      if (said.isNotEmpty) {
        debugPrint('NEXUS listen: window action blocked [redacted]');
      }
      return const OpenListenReply(null, kOpenWindowBlockedLine, blocked: true);
    }
    final OpenListenReply reply = await _answerKind(kind, said);
    reset();
    debugPrint('NEXUS listen: open window answer [redacted] kind=${kind.name}');
    return reply;
  }

  Future<OpenListenReply> _answerKind(
    OpenQuestionKind kind,
    String said,
  ) async {
    switch (kind) {
      case OpenQuestionKind.time:
      case OpenQuestionKind.date:
      case OpenQuestionKind.day:
        return OpenListenReply(kind, nexusClockAnswer(now: _clock()));
      case OpenQuestionKind.battery:
        final ActionResult result = await _device('battery');
        return OpenListenReply(
          kind,
          result.ok && result.message.trim().isNotEmpty
              ? result.message.trim()
              : "I can't read the battery right now.",
        );
      case OpenQuestionKind.alarms:
        final ActionResult result = await _device('alarmsStatus');
        String line = result.ok && result.message.trim().isNotEmpty
            ? result.message.trim()
            : "I can't check your alarms right now.";
        if (said.contains('timer')) {
          line = '$line Timers can only be checked in the Clock app.';
        }
        return OpenListenReply(kind, line);
      case OpenQuestionKind.timers:
        return OpenListenReply(
          kind,
          "I can't see timers set on this phone. They can only be checked in the Clock app.",
        );
      case OpenQuestionKind.capabilities:
        return OpenListenReply(
          kind,
          'I can answer the time, date, day, battery and alarms. '
          'Say Nexus first for actions.',
        );
    }
  }

  Future<ActionResult> _device(String action) async {
    final Future<ActionResult> Function(String, Map<String, dynamic>)? run =
        deviceAction;
    if (run == null) {
      return const ActionResult(false, '');
    }
    try {
      return await run(action, <String, dynamic>{});
    } catch (_) {
      return const ActionResult(false, '');
    }
  }
}
