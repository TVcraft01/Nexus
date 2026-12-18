// Local-only measurements, failure policy and the gate before real chat.
//
// Nothing here sends data anywhere. Metrics are numbers only: no prompt text,
// no token ids, no tensor values. The gate is consulted by the lab screen and
// by nothing in normal chat, so Phase A stays the only answer path.
library;

import 'dart:convert';

/// Hard deadlines for each phase of one split request.
class SplitDeadlines {
  const SplitDeadlines({
    this.health = const Duration(seconds: 2),
    this.prepare = const Duration(seconds: 5),
    this.prefill = const Duration(seconds: 8),
    this.step = const Duration(seconds: 5),
    this.idle = const Duration(seconds: 20),
    this.close = const Duration(seconds: 1),
  });

  /// Deadlines for the real Llama 3.2 1B split: loading a layer range and
  /// running a real prefill need more room than the tiny reference model.
  const SplitDeadlines.real()
    : this(
        health: const Duration(seconds: 3),
        prepare: const Duration(seconds: 30),
        prefill: const Duration(seconds: 30),
        step: const Duration(seconds: 15),
        idle: const Duration(seconds: 30),
        close: const Duration(seconds: 1),
      );

  final Duration health;
  final Duration prepare;
  final Duration prefill;
  final Duration step;

  /// A stage session that hears nothing for this long is dropped.
  final Duration idle;

  /// Used when a failure path closes the transport; never retried.
  final Duration close;
}

/// What a failure means for the turn. Before the first token the turn can fall
/// back to Phase A; after the first token there is no mid-answer reconnect, so
/// the turn stops and offers "Try on the PC".
enum SplitFailureAction { fallbackToPhaseA, stopAndOfferPc }

SplitFailureAction failureActionForTokens(int tokensBeforeFailure) =>
    tokensBeforeFailure == 0
    ? SplitFailureAction.fallbackToPhaseA
    : SplitFailureAction.stopAndOfferPc;

/// Measurements for one lab run or a series of runs, kept on this device.
class SplitMetrics {
  int prepareMs = 0;
  int prefillMs = 0;
  int prefixMs = 0;
  int firstTokenMs = 0;
  int totalMs = 0;
  final List<int> tokenIntervalsMs = <int>[];
  final List<int> rttMs = <int>[];
  final List<int> stepRttMs = <int>[];
  int healthRttMs = 0;
  int tokens = 0;
  int lastRunTokens = 0;
  int bytesTx = 0;
  int bytesRx = 0;
  int aborts = 0;
  int fallbacks = 0;
  int pcOffers = 0;
  int failures = 0;
  int runs = 0;

  /// Mean absolute difference between consecutive per-token round-trip
  /// samples. Falls back to [rttMs] when no per-token samples were recorded
  /// (the reference runner only records those).
  int get jitterMs {
    final List<int> samples = stepRttMs.isNotEmpty ? stepRttMs : rttMs;
    if (samples.length < 2) return 0;
    int total = 0;
    for (int i = 1; i < samples.length; i++) {
      total += (samples[i] - samples[i - 1]).abs();
    }
    return (total / (samples.length - 1)).round();
  }

  double get bytesPerToken =>
      tokens == 0 ? 0 : (bytesTx + bytesRx) / tokens;

  /// Wire bytes per token for the last run only. [bytesTx] and [bytesRx]
  /// hold that run's totals while [tokens] accumulates across runs.
  double get lastRunBytesPerToken =>
      lastRunTokens == 0 ? 0 : (bytesTx + bytesRx) / lastRunTokens;

  int get meanRttMs {
    if (rttMs.isEmpty) return 0;
    int total = 0;
    for (final int r in rttMs) {
      total += r;
    }
    return (total / rttMs.length).round();
  }

  int get meanStepRttMs {
    if (stepRttMs.isEmpty) return 0;
    int total = 0;
    for (final int r in stepRttMs) {
      total += r;
    }
    return (total / stepRttMs.length).round();
  }

  int get minStepRttMs =>
      stepRttMs.isEmpty ? 0 : stepRttMs.reduce((int a, int b) => a < b ? a : b);

  int get maxStepRttMs =>
      stepRttMs.isEmpty ? 0 : stepRttMs.reduce((int a, int b) => a > b ? a : b);

  /// Tokens per second across the last split run, first token included.
  double get tokensPerSecond =>
      totalMs > 0 ? lastRunTokens * 1000.0 / totalMs : 0;

  /// Decode speed after the first token: generated tokens divided by the sum
  /// of the intervals between them.
  double get decodeTokensPerSecond {
    if (tokenIntervalsMs.isEmpty) return 0;
    int sum = 0;
    for (final int v in tokenIntervalsMs) {
      sum += v;
    }
    return sum > 0 ? tokenIntervalsMs.length * 1000.0 / sum : 0;
  }

  void recordFailure(String code, {required int tokensBeforeFailure}) {
    failures++;
    aborts++;
    if (failureActionForTokens(tokensBeforeFailure) ==
        SplitFailureAction.fallbackToPhaseA) {
      fallbacks++;
    } else {
      pcOffers++;
    }
  }

  /// A log line with counts and times only. Never prompt or tensor values.
  String summary() =>
      'runs=$runs tokens=$tokens prepareMs=$prepareMs prefillMs=$prefillMs '
      'tokenIntervalMs=${tokenIntervalsMs.isEmpty ? '-' : tokenIntervalsMs.join('|')} '
      'rttMs=${rttMs.isEmpty ? '-' : rttMs.join('|')} jitterMs=$jitterMs '
      'bytesPerToken=${bytesPerToken.toStringAsFixed(1)} aborts=$aborts '
      'fallbacks=$fallbacks pcOffers=$pcOffers failures=$failures '
      'prefixMs=$prefixMs firstTokenMs=$firstTokenMs totalMs=$totalMs '
      'stepRttMs=${stepRttMs.isEmpty ? '-' : stepRttMs.join('|')} '
      'tokensPerSecond=${tokensPerSecond.toStringAsFixed(2)} '
      'decodeTokensPerSecond=${decodeTokensPerSecond.toStringAsFixed(2)}';

  Map<String, dynamic> toJson() => <String, dynamic>{
    'prepareMs': prepareMs,
    'prefillMs': prefillMs,
    'prefixMs': prefixMs,
    'firstTokenMs': firstTokenMs,
    'totalMs': totalMs,
    'tokenIntervalsMs': tokenIntervalsMs,
    'rttMs': rttMs,
    'stepRttMs': stepRttMs,
    'meanRttMs': meanRttMs,
    'meanStepRttMs': meanStepRttMs,
    'minStepRttMs': minStepRttMs,
    'maxStepRttMs': maxStepRttMs,
    'tokensPerSecond': tokensPerSecond,
    'decodeTokensPerSecond': decodeTokensPerSecond,
    'jitterMs': jitterMs,
    'healthRttMs': healthRttMs,
    'tokens': tokens,
    'bytesTx': bytesTx,
    'bytesRx': bytesRx,
    'aborts': aborts,
    'fallbacks': fallbacks,
    'pcOffers': pcOffers,
    'failures': failures,
    'runs': runs,
  };
}

/// Outcome of one coordinator run.
class SplitRunResult {
  const SplitRunResult({
    required this.ok,
    required this.sessionId,
    required this.tokens,
    required this.metrics,
    this.errorCode,
    this.errorMessage = '',
    this.failureAction,
    this.matchedOneDevice,
    this.oneDeviceTokens,
  });

  final bool ok;
  final String sessionId;
  final List<int> tokens;
  final SplitMetrics metrics;
  final String? errorCode;
  final String errorMessage;
  final SplitFailureAction? failureAction;
  final bool? matchedOneDevice;
  final List<int>? oneDeviceTokens;

  int get tokensBeforeFailure => tokens.length;
}

/// A gate decision, recorded locally. [promote] true means the lab evidence
/// says the split is worth wiring into real chat later; false keeps Phase A.
class SplitGateDecision {
  const SplitGateDecision({
    required this.promote,
    required this.reason,
    required this.splitTotalMs,
    required this.pcOnlyMs,
    required this.failureRate,
  });

  final bool promote;
  final String reason;
  final int splitTotalMs;
  final int? pcOnlyMs;
  final double failureRate;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'promote': promote,
    'reason': reason,
    'splitTotalMs': splitTotalMs,
    'pcOnlyMs': pcOnlyMs,
    'failureRate': failureRate,
  };

  String encode() => jsonEncode(toJson());
}

/// The rule before real chat, in one place.
///
/// Promote only if the split fits when the PC alone cannot, or the full answer
/// is clearly faster (at least 20% lower) with an acceptable failure rate.
/// Everything else keeps Phase A and records why.
SplitGateDecision evaluateSplitGate({
  required bool pcCannotFit,
  required bool splitFits,
  required int? pcOnlyMs,
  required int splitTotalMs,
  required int failures,
  required int runs,
  double speedupThreshold = 0.20,
  double maxFailureRate = 0.05,
}) {
  final double failureRate = runs <= 0 ? 1.0 : failures / runs;
  if (runs <= 0) {
    return SplitGateDecision(
      promote: false,
      reason: 'No runs yet: keep Phase A.',
      splitTotalMs: splitTotalMs,
      pcOnlyMs: pcOnlyMs,
      failureRate: 0,
    );
  }
  if (failureRate > maxFailureRate) {
    return SplitGateDecision(
      promote: false,
      reason:
          'Failure rate ${(failureRate * 100).round()}% is above the '
          '${(maxFailureRate * 100).round()}% limit: keep Phase A.',
      splitTotalMs: splitTotalMs,
      pcOnlyMs: pcOnlyMs,
      failureRate: failureRate,
    );
  }
  if (pcCannotFit && splitFits) {
    return SplitGateDecision(
      promote: true,
      reason: 'The split fits where the PC alone cannot: promote candidate.',
      splitTotalMs: splitTotalMs,
      pcOnlyMs: pcOnlyMs,
      failureRate: failureRate,
    );
  }
  if (pcOnlyMs != null && pcOnlyMs > 0) {
    final double improvement = (pcOnlyMs - splitTotalMs) / pcOnlyMs;
    if (improvement >= speedupThreshold) {
      return SplitGateDecision(
        promote: true,
        reason:
            'Full answer is ${(improvement * 100).round()}% faster than the '
            'PC alone: promote candidate.',
        splitTotalMs: splitTotalMs,
        pcOnlyMs: pcOnlyMs,
        failureRate: failureRate,
      );
    }
    return SplitGateDecision(
      promote: false,
      reason:
          'Full answer is only ${(improvement * 100).round()}% faster than '
          'the PC alone (need ${(speedupThreshold * 100).round()}%): keep '
          'Phase A.',
      splitTotalMs: splitTotalMs,
      pcOnlyMs: pcOnlyMs,
      failureRate: failureRate,
    );
  }
  return SplitGateDecision(
    promote: false,
    reason: 'No PC-only baseline to compare: keep Phase A.',
    splitTotalMs: splitTotalMs,
    pcOnlyMs: pcOnlyMs,
    failureRate: failureRate,
  );
}
