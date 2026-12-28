// Where a spoken command acts: on the phone, on the paired PC, or in chat.
//
// The wake word only starts the microphone; what was said next decides the
// path. Phone actions (torch, timer, alarm, time, date, apps, volume, call)
// run here and never wait for a PC. Desktop actions (scroll, click, find,
// stop, and "open ... on the PC") go to the PC. Anything else is chat.
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;

import 'clock_context.dart';
import 'fast_path.dart';
import 'phone_gestures.dart';
import 'system_actions.dart';
import 'text_safety.dart' show hasHiddenChars;
import 'voice_matcher.dart';
import 'wake_command.dart';

export 'phone_gestures.dart' show phoneGestureCommand;

enum SpokenTarget { phone, pc, chat, notice, bareWake }

/// The one answer a bare wake word gets: no model, no action, no "say it again".
const String kBareWakeLine = 'Yes?';

/// A command-like voice phrase that is too far from every known action.
const String kSpokenCommandUnclear = "I didn't get that.";

/// Longest spoken phrase routed as a command. Longer input is not inspected.
const int kMaxSpokenCommandChars = 512;

/// Letters from scripts that imitate Latin command words (Cyrillic, Greek,
/// fullwidth and letterlike forms). French/German accented Latin and Arabic
/// are real supported inputs and are not in these ranges.
bool _hasConfusableScript(String text) {
  for (final int r in text.runes) {
    if ((r >= 0x0370 && r <= 0x03ff) ||
        (r >= 0x0400 && r <= 0x052f) ||
        (r >= 0x1d00 && r <= 0x1dbf) ||
        (r >= 0x2100 && r <= 0x214f) ||
        (r >= 0x2460 && r <= 0x24ff) ||
        (r >= 0xff00 && r <= 0xffef) ||
        (r >= 0x1f100 && r <= 0x1f1ff)) {
      return true;
    }
  }
  return false;
}

class SpokenCommandPlan {
  const SpokenCommandPlan.phone(this.phoneCall, {required this.phrase})
    : target = SpokenTarget.phone,
      pcText = null,
      noticeLine = null;

  const SpokenCommandPlan.remote(this.pcText, {required this.phrase})
    : target = SpokenTarget.pc,
      phoneCall = null,
      noticeLine = null;

  const SpokenCommandPlan.chat(this.phrase)
    : target = SpokenTarget.chat,
      phoneCall = null,
      pcText = null,
      noticeLine = null;

  const SpokenCommandPlan.notice(this.noticeLine, {required this.phrase})
    : target = SpokenTarget.notice,
      phoneCall = null,
      pcText = null;

  const SpokenCommandPlan.bareWake()
    : target = SpokenTarget.bareWake,
      phrase = '',
      phoneCall = null,
      pcText = null,
      noticeLine = null;

  final SpokenTarget target;

  /// The tidied words, with any "on my phone / on the PC" suffix removed.
  final String phrase;
  final SystemActionCall? phoneCall;
  final String? pcText;
  final String? noticeLine;
}

/// A trailing "on the pc" / "on my phone" tells us where the command acts.
final RegExp _targetSuffix = RegExp(
  r'\s+(?:on|in)\s+(?:the\s+|my\s+|this\s+)?(pc|computer|laptop|desktop|phone|mobile|tablet)\s*$',
  caseSensitive: false,
);

/// Routes one spoken phrase after the wake word to where it acts.
SpokenCommandPlan planSpokenCommand(
  String heard, {
  SystemActionCall? lastAction,
}) {
  // Hidden controls (newlines, zero-width characters, bidi overrides),
  // lookalike letter/digit tokens and overlong text never reach any action.
  // The cap applies to the raw input, not the trimmed one: a 513-character
  // phrase with a trailing space is still overlong and must not be inspected.
  if (hasHiddenChars(heard) ||
      heard.length > kMaxSpokenCommandChars ||
      heard.trim().length > kMaxSpokenCommandChars) {
    return SpokenCommandPlan.notice(
      kSpokenCommandUnclear,
      phrase: heard.trim(),
    );
  }
  if (_hasConfusableScript(heard)) {
    return SpokenCommandPlan.notice(
      kSpokenCommandUnclear,
      phrase: heard.trim(),
    );
  }
  final String raw = tidyWakePhrase(heard);
  if (raw.isEmpty) {
    if (isBareWakePhrase(heard)) {
      return const SpokenCommandPlan.bareWake();
    }
    return SpokenCommandPlan.chat(heard.trim());
  }
  if (raw.length > kMaxSpokenCommandChars) {
    return SpokenCommandPlan.notice(kSpokenCommandUnclear, phrase: raw);
  }
  if (hasLookalikeCommandToken(raw)) {
    return SpokenCommandPlan.notice(kSpokenCommandUnclear, phrase: raw);
  }

  String core = raw;
  String? targetWord;
  final RegExpMatch? match = _targetSuffix.firstMatch(core);
  if (match != null) {
    targetWord = match.group(1)!.toLowerCase();
    core = core.substring(0, match.start).trim();
  }
  final bool wantsPc =
      targetWord == 'pc' ||
      targetWord == 'computer' ||
      targetWord == 'laptop' ||
      targetWord == 'desktop';
  final bool wantsPhone =
      targetWord == 'phone' || targetWord == 'mobile' || targetWord == 'tablet';

  // Clock and date are always answered from this phone's own clock.
  if (!wantsPc && isClockQuestion(core)) {
    return SpokenCommandPlan.phone(
      const SystemActionCall('get_time'),
      phrase: core,
    );
  }

  // A follow-up "turn it off/on" after a flashlight, Wi-Fi, Bluetooth or
  // music action means the last target; it must run here, never go to chat.
  if (!wantsPc) {
    final SystemActionCall? follow = followUpAction(core, lastAction);
    if (follow != null) {
      return SpokenCommandPlan.phone(follow, phrase: core);
    }
  }

  // Phone screen gestures. On Android a plain "scroll down", "scroll to the
  // top", "swipe left" or "go back" acts on this phone through the
  // accessibility service; adding "on my PC" still sends scroll to the PC.
  // Before music fast paths, because "go back" is also a track control.
  if (!wantsPc) {
    final SystemActionCall? gesture = phoneGestureCommand(core);
    if (gesture != null &&
        (wantsPhone || defaultTargetPlatform == TargetPlatform.android)) {
      return SpokenCommandPlan.phone(gesture, phrase: core);
    }
  }

  // Phone actions: torch, timer, alarm, volume, brightness, call, apps.
  // "open <app>" is a phone action unless the user named the PC. An explicit
  // open/launch/start names an app first, so it can never fall into the
  // play-music path; the timer list is the exception because "open the timer"
  // means the clock's timer page, not an app called Timer.
  if (!wantsPc) {
    if (openPhraseTarget(core) != null) {
      final SystemActionCall? fast = fastPathAction(core);
      if (fast != null && fast.action == 'show_alarms') {
        return SpokenCommandPlan.phone(fast, phrase: core);
      }
      final SystemActionCall? open = openAppCommand(core);
      if (open != null) return SpokenCommandPlan.phone(open, phrase: core);
      if (fast != null) return SpokenCommandPlan.phone(fast, phrase: core);
    } else {
      final SystemActionCall? phone = fastPathAction(core);
      if (phone != null) {
        return SpokenCommandPlan.phone(phone, phrase: core);
      }
    }
    // On Android the generic "open <app>" came back from openAppCommand. On a
    // non-Android host it did not; keep it here too so the routing is the same
    // in tests and on the phone.
    if (defaultTargetPlatform == TargetPlatform.android) {
      final SystemActionCall? open = openAppCommand(core);
      if (open != null) return SpokenCommandPlan.phone(open, phrase: core);
    }
  }

  // Desktop actions: scroll up/down, open (on the PC), click, find, stop.
  final WakeCommand? pc = parseWakeCommand(core);
  if (pc != null) {
    if (wantsPhone) {
      return SpokenCommandPlan.notice(
        'Nexus can scroll, click and find on the PC, not on the phone yet.',
        phrase: core,
      );
    }
    return SpokenCommandPlan.remote(pc.text, phrase: core);
  }

  // Sound-alike forms of the closed phone action phrases ("flash lite",
  // "play musc", "pause musick") act here, with no app list in the pool so a
  // music app can never steal "play music". A close top two still asks.
  if (!wantsPc) {
    final VoiceMatchResult match = VoiceMatcher.match(core, apps: const []);
    final VoiceCandidate? best = match.best;
    if (match.hasMatch && !match.ambiguous && best?.call != null && !match.guess) {
      return SpokenCommandPlan.phone(best!.call, phrase: core);
    }
    // A command-like phrase that is ambiguous or too far from every known
    // phrase must never run the wrong action and must not go to the model as
    // if it were chat. Say so and stop.
    if (match.ambiguous || (match.hasMatch && best?.call != null)) {
      if (VoiceMatcher.looksLikeCommand(core)) {
        return SpokenCommandPlan.notice(
          kSpokenCommandUnclear,
          phrase: core,
        );
      }
    }
    if (VoiceMatcher.looksLikeCommand(core)) {
      return SpokenCommandPlan.notice(kSpokenCommandUnclear, phrase: core);
    }
  }

  // Not a command: it is a normal chat message.
  return SpokenCommandPlan.chat(raw);
}

/// One utterance split into its parts: "open Musify and play my playlist",
/// "turn the volume down, open the timer". Commas, semicolons, "and" and
/// "then" are the list cues. Empty parts are dropped.
List<String> splitSpokenCommands(String heard) {
  final String said = heard.trim();
  if (said.isEmpty) return const <String>[];
  final List<String> parts = <String>[];
  for (final String piece in said.split(
    RegExp(r'\s*(?:,|;|\bthen\b|\band\b)\s*', caseSensitive: false),
  )) {
    final String part = piece.trim();
    if (part.isNotEmpty) parts.add(part);
  }
  return parts.isEmpty ? <String>[said] : parts;
}

/// Routes every part of one spoken utterance, in order. A single part keeps
/// the normal chat fallback; several parts each run as a command, and an
/// unclear part comes back as a notice for that part only.
List<SpokenCommandPlan> planSpokenCommands(
  String heard, {
  SystemActionCall? lastAction,
}) {
  final String tidied = tidyWakePhrase(heard);
  if (tidied.isEmpty) {
    return <SpokenCommandPlan>[
      planSpokenCommand(heard, lastAction: lastAction),
    ];
  }
  final List<String> parts = splitSpokenCommands(tidied);
  if (parts.length <= 1) {
    return <SpokenCommandPlan>[
      planSpokenCommand(tidied, lastAction: lastAction),
    ];
  }
  final List<SpokenCommandPlan> plans = <SpokenCommandPlan>[];
  SystemActionCall? cursor = lastAction;
  for (final String part in parts) {
    final SpokenCommandPlan plan = planSpokenCommand(part, lastAction: cursor);
    plans.add(plan);
    if (plan.target == SpokenTarget.phone && plan.phoneCall != null) {
      cursor = plan.phoneCall;
    }
  }
  // If no part is a command, the whole sentence is ordinary chat ("what is
  // the weather and how are you") rather than a list of failures.
  if (plans.every((SpokenCommandPlan p) => p.target == SpokenTarget.chat)) {
    return <SpokenCommandPlan>[SpokenCommandPlan.chat(tidied)];
  }
  return <SpokenCommandPlan>[
    for (final SpokenCommandPlan plan in plans)
      if (plan.target == SpokenTarget.chat)
        SpokenCommandPlan.notice(
          'I didn\'t get "${plan.phrase}".',
          phrase: plan.phrase,
        )
      else
        plan,
  ];
}
