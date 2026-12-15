// The one decider interface behind which Jev sits.
//
// `JevDecision` is what every decider returns: an intent label, a confidence,
// the slots it got, which implementation answered, and how long it took. A
// confidence below [kJevConfidenceThreshold] falls through to the assistant
// model; the router makes that decision, never the decider itself, so the
// threshold is one number in one place.
//
// Two implementations exist:
//
//   * [JevRuleCommandDecider] — regular expressions and a small reminder
//     parser. Instant on every platform, no model, no runtime. It is the
//     production path on Android/iOS (there is no usable Flutter phone build
//     of the Laya runtime yet) and the fallback on a PC without `laya-serve`.
//   * `LayaCommandDecider` (see `jev_laya.dart`) — the open Laya decision
//     model over its local HTTP server, on desktop platforms where that
//     server can run. If it is not reachable or errors, [JevDecider] silently
//     falls back to the rule decider and records which source answered.
library;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;

import 'jev_catalog.dart';
import 'jev_laya.dart';
import 'jev_patterns.dart';
import 'jev_rule_engine.dart';
import 'jev_slots.dart';

/// Below this confidence a Jev answer is a hint, not a command: the sentence
/// continues to the assistant model the way it always did.
const double kJevConfidenceThreshold = 0.6;

/// Where a decision came from.
enum JevSource {
  laya,
  rules,
  pattern;

  String get label => name;
}

/// What a decider returns for one sentence.
class JevDecision {
  const JevDecision({
    required this.intent,
    required this.confidence,
    required this.slots,
    required this.source,
    this.elapsedMicros = 0,
    this.guess,
    this.clarify,
  });

  /// Intent label from the catalog, `conversation` (Laya chose the
  /// not-a-command option) or [kJevNoneLabel] when nothing matched.
  final String intent;

  /// 0..1. Rules are sure by construction (1.0); Laya reports its own score.
  final double confidence;

  final JevSlots slots;
  final JevSource source;

  /// One short line naming the guessed action for a close-but-not-exact match.
  final String? guess;

  /// A brief question with answer options when two actions are equally close.
  final JevClarify? clarify;

  /// How long the decider took. The router logs this next to the assistant
  /// path's own time so the speed difference is visible in the developer log.
  final int elapsedMicros;

  bool get isNone =>
      intent.isEmpty ||
      intent == kJevNoneLabel ||
      intent == kJevConversationLabel;

  bool get isCommand => !isNone && confidence >= kJevConfidenceThreshold;

  JevDecision copyWith({required int elapsedMicros}) => JevDecision(
    intent: intent,
    confidence: confidence,
    slots: slots,
    source: source,
    elapsedMicros: elapsedMicros,
    guess: guess,
    clarify: clarify,
  );

  Map<String, Object?> toLogMap() => <String, Object?>{
    'source': source.label,
    'intent': intent,
    'confidence': double.parse(confidence.toStringAsFixed(2)),
    'elapsed_ms': (elapsedMicros / 1000).toStringAsFixed(2),
    'slots': slots.toMap(),
  };

  @override
  String toString() =>
      'JevDecision(${intent} ${confidence.toStringAsFixed(2)} '
      '${source.label} ${elapsedMicros}us ${slots.toMap()})';
}

/// The single seam every local command reader implements.
abstract class CommandDecider {
  Future<JevDecision> decide(String sentence, {DateTime? now});
}

/// A decider that can also read the recent conversation turns.
abstract class HistoryAwareCommandDecider {
  Future<JevDecision> decideWithHistory(
    String sentence, {
    DateTime? now,
    List<String> history = const <String>[],
  });
}

/// The instant rule-based decider. No I/O, no model, no exceptions.
class JevRuleCommandDecider
    implements CommandDecider, HistoryAwareCommandDecider {
  const JevRuleCommandDecider({
    this.engine = const JevRuleEngine(),
    this.confidence = 1.0,
    this.patterns,
  });

  final JevRuleEngine engine;

  /// Rules are exact matches, so they are confident by construction. Exposed
  /// so a test can pose as an unsure decider instead of mutating a constant.
  final double confidence;

  /// Optional learnt-pattern store; defaults to the shared live store.
  final CommandPatternStore? patterns;

  @override
  Future<JevDecision> decide(String sentence, {DateTime? now}) =>
      decideWithHistory(sentence, now: now);

  @override
  Future<JevDecision> decideWithHistory(
    String sentence, {
    DateTime? now,
    List<String> history = const <String>[],
  }) async {
    final Stopwatch clock = Stopwatch()..start();
    final JevPatternEngine patternEngine = JevPatternEngine(
      rules: engine,
      store: patterns,
    );
    final JevRuleMatch? match = engine.match(sentence, now: now);
    if (match != null) {
      clock.stop();
      final String? guess = confidence >= 0.86
          ? patternEngine.guessForTypo(sentence, match.intent)
          : null;
      return JevDecision(
        intent: match.intent,
        confidence: confidence,
        slots: match.slots,
        source: JevSource.rules,
        guess: guess,
        elapsedMicros: clock.elapsedMicroseconds,
      );
    }
    final JevPatternResult pattern = patternEngine.match(
      sentence,
      now: now,
      history: history,
    );
    clock.stop();
    if (pattern.intent != null && pattern.slots != null) {
      final double patternConfidence = confidence < 0.86 ? confidence : 0.86;
      return JevDecision(
        intent: pattern.intent!,
        confidence: patternConfidence,
        slots: pattern.slots!,
        source: JevSource.pattern,
        guess: pattern.guess,
        elapsedMicros: clock.elapsedMicroseconds,
      );
    }
    if (pattern.clarify != null) {
      final double clarifyConfidence = confidence < 0.8 ? confidence : 0.8;
      return JevDecision(
        intent: kJevNoneLabel,
        confidence: clarifyConfidence,
        slots: const JevSlots(),
        source: JevSource.pattern,
        clarify: pattern.clarify,
        elapsedMicros: clock.elapsedMicroseconds,
      );
    }
    return JevDecision(
      intent: kJevNoneLabel,
      confidence: 0,
      slots: const JevSlots(),
      source: JevSource.rules,
      elapsedMicros: clock.elapsedMicroseconds,
    );
  }
}

/// Laya first where it can run, rules otherwise — always returning a decision.
class JevDecider implements CommandDecider, HistoryAwareCommandDecider {
  JevDecider({this.laya, CommandDecider rules = const JevRuleCommandDecider()})
    : _rules = rules;

  /// The Laya-backed decider, or null when this platform cannot run it.
  final LayaCommandDecider? laya;
  final CommandDecider _rules;

  /// Which decider this platform could even try: Laya's local server runs on
  /// desktop operating systems; the phone uses the instant rule path.
  static LayaCommandDecider? layaForPlatform(TargetPlatform platform) {
    switch (platform) {
      case TargetPlatform.linux:
      case TargetPlatform.windows:
      case TargetPlatform.macOS:
        return LayaCommandDecider();
      case TargetPlatform.android:
      case TargetPlatform.iOS:
      case TargetPlatform.fuchsia:
        return null;
    }
  }

  /// The production decider for this device.
  factory JevDecider.forThisDevice() =>
      JevDecider(laya: layaForPlatform(defaultTargetPlatform));

  @override
  Future<JevDecision> decide(String sentence, {DateTime? now}) =>
      decideWithHistory(sentence, now: now);

  @override
  Future<JevDecision> decideWithHistory(
    String sentence, {
    DateTime? now,
    List<String> history = const <String>[],
  }) async {
    final Stopwatch clock = Stopwatch()..start();
    final LayaCommandDecider? l = laya;
    if (l != null && await l.available()) {
      try {
        final JevDecision decision = await l.decideWithHistory(
          sentence,
          now: now,
          history: history,
        );
        // A confident command (or a confident not-a-command when the rules
        // found nothing) is Laya's answer.
        if (decision.confidence >= kJevConfidenceThreshold &&
            decision.intent != kJevConversationLabel) {
          return decision.copyWith(elapsedMicros: clock.elapsedMicroseconds);
        }
        // Below the threshold — or Laya says "not a command" — an exact rule
        // match is still a safe, instant command. Only when the rules miss
        // does the low-confidence Laya answer stand and fall through to the
        // assistant (the router applies the threshold).
        final JevDecision fallback = await _decideRules(
          sentence,
          now: now,
          history: history,
        );
        if (!fallback.isNone) {
          return fallback.copyWith(elapsedMicros: clock.elapsedMicroseconds);
        }
        return decision.copyWith(elapsedMicros: clock.elapsedMicroseconds);
      } catch (_) {
        l.markUnavailable();
      }
    }
    final JevDecision fallback = await _decideRules(
      sentence,
      now: now,
      history: history,
    );
    return fallback.copyWith(elapsedMicros: clock.elapsedMicroseconds);
  }

  Future<JevDecision> _decideRules(
    String sentence, {
    DateTime? now,
    List<String> history = const <String>[],
  }) {
    final CommandDecider rules = _rules;
    if (rules is HistoryAwareCommandDecider) {
      return (rules as HistoryAwareCommandDecider).decideWithHistory(
        sentence,
        now: now,
        history: history,
      );
    }
    return rules.decide(sentence, now: now);
  }
}
