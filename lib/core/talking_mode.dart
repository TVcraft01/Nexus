// What talking mode does with a spoken phrase.
//
// Talking mode is on while earphones are connected: the user just talks, with
// no "Nexus" wake word. The grammar is shared with the background open window
// (`open_listen_window.dart`), so both surfaces accept the same simple
// questions and keep every action behind the wake word.
//
// Simple questions accepted without the wake word: time, date, day, battery,
// alarms and timers that are set, and "what can you do". Any other phrase is
// an action or a chat request and is refused with one plain line:
// "Say Nexus first for that."
import 'clock_context.dart';
import 'open_listen_window.dart';

/// What talking mode made of a transcript.
enum TalkingReplyKind {
  clock,
  battery,
  alarms,
  timers,
  capabilities,
  blocked,
  unclear,
}

class TalkingReply {
  const TalkingReply(this.kind, this.spoken, {this.screen = ''});

  final TalkingReplyKind kind;

  /// Said out loud through the phone's own speech output.
  final String spoken;

  /// The line shown on screen; [spoken] when not given.
  final String screen;

  String get shown => screen.isEmpty ? spoken : screen;
}

/// The answer to silence or words talking mode does not know.
const String kTalkingUnclear = "I didn't get that.";

/// Shortest wait before the same failure line may be said again.
const Duration kFailureRepeatCooldown = Duration(seconds: 8);

/// Stops one failure line from repeating in the ear.
///
/// A failed capture or a refused command is reported once. The same line is
/// not reported again until [cooldown] has passed, and never while the screen
/// already shows it (the caller checks that too). Different lines pass at once.
class FailureGuard {
  FailureGuard({
    this.cooldown = kFailureRepeatCooldown,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Duration cooldown;
  final DateTime Function() _clock;
  String? _lastLine;
  DateTime? _lastAt;

  /// True when [line] may be shown or said now; records it when allowed.
  bool shouldReport(String line) {
    final DateTime now = _clock();
    final DateTime? last = _lastAt;
    if (line == _lastLine && last != null && now.difference(last) < cooldown) {
      return false;
    }
    _lastLine = line;
    _lastAt = now;
    return true;
  }

  /// Forgets the last line, so the next report always passes.
  void reset() {
    _lastLine = null;
    _lastAt = null;
  }
}

/// Sync reading of [heard] for the talking-mode unit grammar. The live talking
/// loop uses [OpenListenWindow.answer] so battery and alarm questions can reach
/// the phone. [now] is a test seam for the clock.
TalkingReply answerTalkingPhrase(String heard, {DateTime? now}) {
  final String said = heard.trim();
  if (said.isEmpty) {
    return const TalkingReply(TalkingReplyKind.unclear, kTalkingUnclear);
  }
  final OpenQuestionKind? kind = classifyOpenQuestion(said);
  switch (kind) {
    case OpenQuestionKind.time:
    case OpenQuestionKind.date:
    case OpenQuestionKind.day:
      return TalkingReply(TalkingReplyKind.clock, nexusClockAnswer(now: now));
    case OpenQuestionKind.battery:
      return const TalkingReply(
        TalkingReplyKind.battery,
        "I can't read the battery right now.",
      );
    case OpenQuestionKind.alarms:
      return const TalkingReply(
        TalkingReplyKind.alarms,
        "I can't check your alarms right now.",
      );
    case OpenQuestionKind.timers:
      return const TalkingReply(
        TalkingReplyKind.timers,
        "I can't see timers set on this phone. They can only be checked in the Clock app.",
      );
    case OpenQuestionKind.capabilities:
      return const TalkingReply(
        TalkingReplyKind.capabilities,
        'I can answer the time, date, day, battery and alarms. '
        'Say Nexus first for actions.',
      );
    case null:
      return const TalkingReply(
        TalkingReplyKind.blocked,
        kOpenWindowBlockedLine,
      );
  }
}
