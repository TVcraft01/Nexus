// Measurements, failure policy and the gate before real chat.
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/split/split_metrics.dart';

void main() {
  test('failure before the first token falls back to Phase A', () {
    expect(failureActionForTokens(0), SplitFailureAction.fallbackToPhaseA);
  });

  test('failure after the first token stops and offers Try on the PC', () {
    expect(failureActionForTokens(1), SplitFailureAction.stopAndOfferPc);
    expect(failureActionForTokens(5), SplitFailureAction.stopAndOfferPc);
  });

  test('failure counts and summary carry numbers only', () {
    final SplitMetrics m = SplitMetrics();
    m.prepareMs = 12;
    m.prefillMs = 30;
    m.tokenIntervalsMs.addAll(<int>[8, 9]);
    m.rttMs.addAll(<int>[10, 14, 12]);
    m.tokens = 3;
    m.bytesTx = 300;
    m.bytesRx = 600;
    m.recordFailure(SplitErrorCodeShim.permissionRequired, tokensBeforeFailure: 0);
    expect(m.failures, 1);
    expect(m.aborts, 1);
    expect(m.fallbacks, 1);
    expect(m.pcOffers, 0);
    m.recordFailure(SplitErrorCodeShim.timeout, tokensBeforeFailure: 2);
    expect(m.failures, 2);
    expect(m.aborts, 2);
    expect(m.fallbacks, 1);
    expect(m.pcOffers, 1);
    expect(m.meanRttMs, 12);
    expect(m.jitterMs, 3);
    expect(m.bytesPerToken, 300);
    final String line = m.summary();
    expect(line, contains('prepareMs=12'));
    expect(line, contains('prefillMs=30'));
    expect(line, contains('tokenIntervalMs=8|9'));
    expect(line, contains('jitterMs=3'));
    expect(line, contains('aborts=2'));
    expect(line, contains('fallbacks=1'));
    expect(line, isNot(contains('prompt')));
  });

  test('gate keeps Phase A with no runs', () {
    final SplitGateDecision d = evaluateSplitGate(
      pcCannotFit: false,
      splitFits: true,
      pcOnlyMs: 100,
      splitTotalMs: 20,
      failures: 0,
      runs: 0,
    );
    expect(d.promote, isFalse);
    expect(d.reason, contains('Phase A'));
  });

  test('gate promotes when the split fits and the PC alone cannot', () {
    final SplitGateDecision d = evaluateSplitGate(
      pcCannotFit: true,
      splitFits: true,
      pcOnlyMs: null,
      splitTotalMs: 900,
      failures: 0,
      runs: 1,
    );
    expect(d.promote, isTrue);
    expect(d.reason, contains('fits'));
  });

  test('gate keeps Phase A when neither device alone can fit either', () {
    final SplitGateDecision d = evaluateSplitGate(
      pcCannotFit: true,
      splitFits: false,
      pcOnlyMs: null,
      splitTotalMs: 900,
      failures: 0,
      runs: 1,
    );
    expect(d.promote, isFalse);
  });

  test('gate promotes at 20% or more faster with acceptable failures', () {
    final SplitGateDecision at20 = evaluateSplitGate(
      pcCannotFit: false,
      splitFits: true,
      pcOnlyMs: 100,
      splitTotalMs: 80,
      failures: 0,
      runs: 1,
    );
    expect(at20.promote, isTrue);
    expect(at20.failureRate, 0);

    final SplitGateDecision at5PercentFailures = evaluateSplitGate(
      pcCannotFit: false,
      splitFits: true,
      pcOnlyMs: 100,
      splitTotalMs: 50,
      failures: 1,
      runs: 20,
    );
    expect(at5PercentFailures.promote, isTrue);
  });

  test('gate keeps Phase A when the gain is small or failures are too high', () {
    final SplitGateDecision smallGain = evaluateSplitGate(
      pcCannotFit: false,
      splitFits: true,
      pcOnlyMs: 100,
      splitTotalMs: 90,
      failures: 0,
      runs: 1,
    );
    expect(smallGain.promote, isFalse);
    expect(smallGain.reason, contains('10%'));

    final SplitGateDecision failures = evaluateSplitGate(
      pcCannotFit: true,
      splitFits: true,
      pcOnlyMs: null,
      splitTotalMs: 10,
      failures: 2,
      runs: 20,
    );
    expect(failures.promote, isFalse);
    expect(failures.reason, contains('Failure rate'));

    final SplitGateDecision noBaseline = evaluateSplitGate(
      pcCannotFit: false,
      splitFits: true,
      pcOnlyMs: 0,
      splitTotalMs: 10,
      failures: 0,
      runs: 1,
    );
    expect(noBaseline.promote, isFalse);
    expect(noBaseline.reason, contains('Phase A'));
  });

  test('gate decisions encode to local JSON', () {
    final SplitGateDecision d = evaluateSplitGate(
      pcCannotFit: false,
      splitFits: true,
      pcOnlyMs: 200,
      splitTotalMs: 100,
      failures: 0,
      runs: 1,
    );
    expect(d.encode(), contains('"promote":true'));
  });
}

/// Error-code names used by the metrics tests, kept local so the metrics file
/// does not need to import the full protocol.
abstract final class SplitErrorCodeShim {
  static const String permissionRequired = 'permission_required';
  static const String timeout = 'timeout';
}
