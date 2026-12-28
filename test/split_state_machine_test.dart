// Coordinator and stage state machines: ordering, caps, permission, timeouts
// and failure paths. Every test uses an in-memory messenger, no native iroh.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/split/reference_model.dart';
import 'package:nexus/split/split_coordinator.dart';
import 'package:nexus/split/split_metrics.dart';
import 'package:nexus/split/split_protocol.dart';
import 'package:nexus/split/split_stage.dart';

import 'split_harness.dart';

const SplitDeadlines _short = SplitDeadlines(
  health: Duration(milliseconds: 250),
  prepare: Duration(milliseconds: 300),
  prefill: Duration(milliseconds: 300),
  step: Duration(milliseconds: 250),
  idle: Duration(milliseconds: 400),
  close: Duration(milliseconds: 40),
);

Future<void> _until(bool Function() ok, {int tries = 200}) async {
  for (int i = 0; i < tries; i++) {
    if (ok()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('condition never became true');
}

late ReferenceModel _model;

SplitTensor _spec() => ReferenceModel.specTensor();

SplitTensor _prefillTensor({int rows = 1}) => SplitTensor(
  <int>[rows, kRefDim],
  Float32List(rows * kRefDim),
);

SplitTensor _stepTensor() =>
    SplitTensor(<int>[kRefDim], Float32List(kRefDim));

SplitMessage _prepare({
  required String session,
  String? modelHash,
  String? tokenizerHash,
  int? layerCut,
  SplitTensor? tensor,
  int maxTokens = 4,
}) => SplitMessage.prepare(
  sessionId: session,
  seq: 0,
  modelHash: modelHash ?? _model.modelHash,
  tokenizerHash: tokenizerHash ?? _model.tokenizerHash,
  layerCut: layerCut ?? kRefLayerCut,
  tensor: tensor ?? _spec(),
  maxTokens: maxTokens,
);

void main() {
  late ReferenceModel model;

  setUpAll(() async {
    model = await ReferenceModel.load();
    _model = model;
  });

  Future<({
    MemoryMessenger client,
    MemoryMessenger server,
    SplitStage stage,
    List<SplitMessage> received,
    Future<void> Function() cleanup,
  })> startStage({
    bool Function()? canServe,
    SplitDeadlines deadlines = _short,
  }) async {
    final (MemoryMessenger client, MemoryMessenger server) =
        MemoryMessenger.pair();
    final List<SplitMessage> received = <SplitMessage>[];
    final StreamSubscription<SplitMessage> sub = client.incoming.listen(
      received.add,
    );
    final SplitStage stage = SplitStage(
      messenger: server,
      suffix: model.suffix,
      modelHash: model.modelHash,
      tokenizerHash: model.tokenizerHash,
      layerCut: kRefLayerCut,
      totalLayers: kRefTotalLayers,
      canServe: canServe ?? () => true,
      deadlines: deadlines,
    );
    return (
      client: client,
      server: server,
      stage: stage,
      received: received,
      cleanup: () async {
        await sub.cancel();
        await stage.close();
        await client.close();
      },
    );
  }

  group('full reference flow', () {
    test('coordinator and stage produce the one-device answer', () async {
      final (MemoryMessenger client, MemoryMessenger server) =
          MemoryMessenger.pair();
      final SplitStage stage = SplitStage(
        messenger: server,
        suffix: model.suffix,
        modelHash: model.modelHash,
        tokenizerHash: model.tokenizerHash,
        layerCut: kRefLayerCut,
        totalLayers: kRefTotalLayers,
        canServe: () => true,
        deadlines: _short,
      );
      final SplitCoordinator coordinator = SplitCoordinator(
        messenger: client,
        prefix: model.prefix,
        modelHash: model.modelHash,
        tokenizerHash: model.tokenizerHash,
        maxTokens: kRefMaxTokens,
        deadlines: _short,
      );
      final SplitRunResult result = await coordinator.run();
      expect(result.ok, isTrue, reason: result.errorCode);
      expect(result.tokens, isNotEmpty);
      expect(result.tokens, result.oneDeviceTokens);
      expect(result.matchedOneDevice, isTrue);
      expect(result.metrics.prepareMs, greaterThanOrEqualTo(0));
      expect(result.metrics.prefillMs, greaterThanOrEqualTo(0));
      expect(result.metrics.rttMs, isNotEmpty);
      expect(result.metrics.runs, 1);
      expect(result.metrics.failures, 0);
      expect(result.metrics.aborts, 0);
      if (result.tokens.length > 1) {
        expect(
          result.metrics.tokenIntervalsMs.length,
          result.tokens.length - 1,
        );
      }
      // No prompt text or tensor values in the metrics line.
      final String summary = result.metrics.summary();
      expect(summary, isNot(contains('nexus')));
      expect(summary, isNot(contains('tensor')));
      await stage.close();
    });

    test('health probe succeeds on a live stage', () async {
      final (MemoryMessenger client, MemoryMessenger server) =
          MemoryMessenger.pair();
      final SplitStage stage = SplitStage(
        messenger: server,
        suffix: model.suffix,
        modelHash: model.modelHash,
        tokenizerHash: model.tokenizerHash,
        layerCut: kRefLayerCut,
        totalLayers: kRefTotalLayers,
        canServe: () => false,
        deadlines: _short,
      );
      final SplitCoordinator coordinator = SplitCoordinator(
        messenger: client,
        prefix: model.prefix,
        modelHash: model.modelHash,
        tokenizerHash: model.tokenizerHash,
        maxTokens: 3,
        deadlines: _short,
      );
      expect(await coordinator.checkHealth(), isTrue);
      expect(coordinator.metrics.healthRttMs, greaterThanOrEqualTo(0));
      await stage.close();
    });
  });

  group('permission rejection', () {
    test('missing permission refuses split.prepare before any session', () async {
      final setup = await startStage(canServe: () => false);
      final String session = newSplitSessionId();
      setup.client.send(_prepare(session: session));
      await _until(() => setup.received.isNotEmpty);
      final SplitMessage error = setup.received.first;
      expect(error.type, SplitMessageType.error);
      expect(error.code, SplitErrorCode.permissionRequired);
      expect(setup.stage.hasActiveSession, isFalse);
      await setup.cleanup();
    });

    test('coordinator surfaces missing permission as a pre-token fallback', () async {
      final (MemoryMessenger client, MemoryMessenger server) =
          MemoryMessenger.pair();
      final SplitStage stage = SplitStage(
        messenger: server,
        suffix: model.suffix,
        modelHash: model.modelHash,
        tokenizerHash: model.tokenizerHash,
        layerCut: kRefLayerCut,
        totalLayers: kRefTotalLayers,
        canServe: () => false,
        deadlines: _short,
      );
      final SplitCoordinator coordinator = SplitCoordinator(
        messenger: client,
        prefix: model.prefix,
        modelHash: model.modelHash,
        tokenizerHash: model.tokenizerHash,
        maxTokens: 3,
        deadlines: _short,
      );
      final SplitRunResult result = await coordinator.run();
      expect(result.ok, isFalse);
      expect(result.errorCode, SplitErrorCode.permissionRequired);
      expect(result.tokensBeforeFailure, 0);
      expect(result.failureAction, SplitFailureAction.fallbackToPhaseA);
      expect(result.metrics.fallbacks, 1);
      expect(result.metrics.aborts, 1);
      await stage.close();
    });

    test('revoked permission stops a running session before the next step', () async {
      bool granted = true;
      final setup = await startStage(canServe: () => granted);
      final String session = newSplitSessionId();
      await setup.client.send(_prepare(session: session));
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.ready));
      await setup.client.send(
        SplitMessage.prefill(
          sessionId: session,
          seq: 1,
          tensor: _prefillTensor(),
        ),
      );
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.token));
      granted = false;
      await setup.client.send(
        SplitMessage.step(
          sessionId: session,
          seq: 2,
          pos: 1,
          tensor: _stepTensor(),
        ),
      );
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.error));
      final SplitMessage error = setup.received.lastWhere(
        (m) => m.type == SplitMessageType.error,
      );
      expect(error.code, SplitErrorCode.permissionRevoked);
      expect(setup.stage.hasActiveSession, isFalse);
      await setup.cleanup();
    });
  });

  group('model and spec mismatch', () {
    test('stage refuses wrong model, tokenizer, layer cut and tensor spec', () async {
      final setup = await startStage();
      final Map<String, SplitTensor> cases = <String, SplitTensor>{};
      final String s1 = newSplitSessionId();
      await setup.client.send(
        _prepare(
          session: s1,
          modelHash: 'not-${model.modelHash}',
          tokenizerHash: model.tokenizerHash,
        ),
      );
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.error));
      expect(setup.received.last.code, SplitErrorCode.modelMismatch);

      final String s2 = newSplitSessionId();
      setup.received.clear();
      await setup.client.send(
        _prepare(
          session: s2,
          modelHash: model.modelHash,
          tokenizerHash: 'other-tokenizer',
        ),
      );
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.error));
      expect(setup.received.last.code, SplitErrorCode.tokenizerMismatch);

      final String s3 = newSplitSessionId();
      setup.received.clear();
      await setup.client.send(
        _prepare(
          session: s3,
          modelHash: model.modelHash,
          tokenizerHash: model.tokenizerHash,
          layerCut: 1,
        ),
      );
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.error));
      expect(setup.received.last.code, SplitErrorCode.layerCutMismatch);

      final String s4 = newSplitSessionId();
      setup.received.clear();
      cases['spec'] = SplitTensor(<int>[kRefDim ~/ 2], Float32List(kRefDim ~/ 2));
      await setup.client.send(
        _prepare(
          session: s4,
          modelHash: model.modelHash,
          tokenizerHash: model.tokenizerHash,
          tensor: cases['spec'],
        ),
      );
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.error));
      expect(setup.received.last.code, SplitErrorCode.tensorMismatch);
      expect(setup.stage.hasActiveSession, isFalse);
      await setup.cleanup();
    });

    test('coordinator refuses a ready with a different model hash', () async {
      final (MemoryMessenger client, MemoryMessenger server) =
          MemoryMessenger.pair();
      final SplitCoordinator coordinator = SplitCoordinator(
        messenger: client,
        prefix: model.prefix,
        modelHash: model.modelHash,
        tokenizerHash: model.tokenizerHash,
        maxTokens: 3,
        deadlines: _short,
      );
      final StreamSubscription<SplitMessage> sub = server.incoming.listen((
        SplitMessage msg,
      ) async {
        if (msg.type == SplitMessageType.prepare) {
          await server.send(
            SplitMessage.ready(
              sessionId: msg.sessionId,
              seq: 0,
              modelHash: 'wrong-model',
              tokenizerHash: model.tokenizerHash,
              layerCut: kRefLayerCut,
              totalLayers: kRefTotalLayers,
              tensor: _spec(),
            ),
          );
        }
      });
      final SplitRunResult result = await coordinator.run();
      expect(result.ok, isFalse);
      expect(result.errorCode, SplitErrorCode.modelMismatch);
      expect(result.tokensBeforeFailure, 0);
      expect(result.failureAction, SplitFailureAction.fallbackToPhaseA);
      expect(
        client.sent.where((m) => m.type == SplitMessageType.prefill),
        isEmpty,
      );
      await sub.cancel();
      await server.close();
    });
  });

  group('duplicate, late and reordered frames', () {
    test('stage refuses a duplicate prefill', () async {
      final setup = await startStage();
      final String session = newSplitSessionId();
      await setup.client.send(_prepare(session: session));
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.ready));
      await setup.client.send(
        SplitMessage.prefill(sessionId: session, seq: 1, tensor: _prefillTensor()),
      );
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.token));
      setup.received.clear();
      await setup.client.send(
        SplitMessage.prefill(sessionId: session, seq: 2, tensor: _prefillTensor()),
      );
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.error));
      expect(setup.received.last.code, SplitErrorCode.duplicateFrame);
      await setup.cleanup();
    });

    test('stage refuses a reordered step position', () async {
      final setup = await startStage();
      final String session = newSplitSessionId();
      await setup.client.send(_prepare(session: session));
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.ready));
      await setup.client.send(
        SplitMessage.prefill(sessionId: session, seq: 1, tensor: _prefillTensor()),
      );
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.token));
      setup.received.clear();
      await setup.client.send(
        SplitMessage.step(
          sessionId: session,
          seq: 2,
          pos: 2,
          tensor: _stepTensor(),
        ),
      );
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.error));
      expect(setup.received.last.code, SplitErrorCode.reorderedFrame);
      await setup.cleanup();
    });

    test('stage refuses a duplicate step position and a sequence gap', () async {
      final setup = await startStage();
      final String session = newSplitSessionId();
      await setup.client.send(_prepare(session: session));
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.ready));
      await setup.client.send(
        SplitMessage.prefill(sessionId: session, seq: 1, tensor: _prefillTensor()),
      );
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.token));
      // Duplicate position with the next sequence number.
      setup.received.clear();
      await setup.client.send(
        SplitMessage.step(
          sessionId: session,
          seq: 2,
          pos: 1,
          tensor: _stepTensor(),
        ),
      );
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.token));
      setup.received.clear();
      await setup.client.send(
        SplitMessage.step(
          sessionId: session,
          seq: 3,
          pos: 1,
          tensor: _stepTensor(),
        ),
      );
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.error));
      expect(setup.received.last.code, SplitErrorCode.duplicateFrame);
      await setup.cleanup();
    });

    test('stage refuses a sequence gap as reordered', () async {
      final setup = await startStage();
      final String session = newSplitSessionId();
      await setup.client.send(_prepare(session: session));
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.ready));
      setup.received.clear();
      await setup.client.send(
        SplitMessage.prefill(sessionId: session, seq: 5, tensor: _prefillTensor()),
      );
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.error));
      expect(setup.received.last.code, SplitErrorCode.reorderedFrame);
      await setup.cleanup();
    });

    test('coordinator refuses a duplicate token position after the first token', () async {
      final (MemoryMessenger client, MemoryMessenger server) =
          MemoryMessenger.pair();
      final SplitCoordinator coordinator = SplitCoordinator(
        messenger: client,
        prefix: model.prefix,
        modelHash: model.modelHash,
        tokenizerHash: model.tokenizerHash,
        maxTokens: 3,
        deadlines: _short,
      );
      final StreamSubscription<SplitMessage> sub = server.incoming.listen((
        SplitMessage msg,
      ) async {
        if (msg.type == SplitMessageType.prepare) {
          await server.send(
            SplitMessage.ready(
              sessionId: msg.sessionId,
              seq: 0,
              modelHash: model.modelHash,
              tokenizerHash: model.tokenizerHash,
              layerCut: kRefLayerCut,
              totalLayers: kRefTotalLayers,
              tensor: _spec(),
            ),
          );
        } else if (msg.type == SplitMessageType.prefill) {
          await server.send(
            SplitMessage.token(
              sessionId: msg.sessionId,
              seq: 1,
              token: 2,
              pos: 0,
              done: false,
            ),
          );
        } else if (msg.type == SplitMessageType.step) {
          // Late duplicate of position 0 instead of the requested position 1.
          await server.send(
            SplitMessage.token(
              sessionId: msg.sessionId,
              seq: 2,
              token: 2,
              pos: 0,
              done: false,
            ),
          );
        }
      });
      final SplitRunResult result = await coordinator.run();
      expect(result.ok, isFalse);
      expect(result.errorCode, SplitErrorCode.duplicateFrame);
      expect(result.tokens, <int>[2]);
      expect(result.failureAction, SplitFailureAction.stopAndOfferPc);
      await sub.cancel();
      await server.close();
    });

    test('coordinator refuses a reordered token position after the first token', () async {
      final (MemoryMessenger client, MemoryMessenger server) =
          MemoryMessenger.pair();
      final SplitCoordinator coordinator = SplitCoordinator(
        messenger: client,
        prefix: model.prefix,
        modelHash: model.modelHash,
        tokenizerHash: model.tokenizerHash,
        maxTokens: 3,
        deadlines: _short,
      );
      final StreamSubscription<SplitMessage> sub = server.incoming.listen((
        SplitMessage msg,
      ) async {
        if (msg.type == SplitMessageType.prepare) {
          await server.send(
            SplitMessage.ready(
              sessionId: msg.sessionId,
              seq: 0,
              modelHash: model.modelHash,
              tokenizerHash: model.tokenizerHash,
              layerCut: kRefLayerCut,
              totalLayers: kRefTotalLayers,
              tensor: _spec(),
            ),
          );
        } else if (msg.type == SplitMessageType.prefill) {
          await server.send(
            SplitMessage.token(
              sessionId: msg.sessionId,
              seq: 1,
              token: 2,
              pos: 0,
              done: false,
            ),
          );
        } else if (msg.type == SplitMessageType.step) {
          await server.send(
            SplitMessage.token(
              sessionId: msg.sessionId,
              seq: 2,
              token: 3,
              // The reference prompt has 8 tokens, so the first step
              // position is 8; a reply at 9 is ahead and must be refused.
              pos: 9,
              done: false,
            ),
          );
        }
      });
      final SplitRunResult result = await coordinator.run();
      expect(result.ok, isFalse);
      expect(result.errorCode, SplitErrorCode.reorderedFrame);
      expect(result.failureAction, SplitFailureAction.stopAndOfferPc);
      await sub.cancel();
      await server.close();
    });
  });

  group('timeouts, disconnects and idle stages', () {
    test('no reply before the first token times out and falls back to Phase A', () async {
      final (MemoryMessenger client, MemoryMessenger server) =
          MemoryMessenger.pair();
      final StreamSubscription<SplitMessage> sub = server.incoming.listen((_) {
        // Never answer: the coordinator must not retry.
      });
      final SplitCoordinator coordinator = SplitCoordinator(
        messenger: client,
        prefix: model.prefix,
        modelHash: model.modelHash,
        tokenizerHash: model.tokenizerHash,
        maxTokens: 3,
        deadlines: const SplitDeadlines(
          prepare: Duration(milliseconds: 80),
          prefill: Duration(milliseconds: 80),
          step: Duration(milliseconds: 80),
        ),
      );
      final SplitRunResult result = await coordinator.run();
      expect(result.ok, isFalse);
      expect(result.errorCode, SplitErrorCode.timeout);
      expect(result.tokensBeforeFailure, 0);
      expect(result.failureAction, SplitFailureAction.fallbackToPhaseA);
      expect(result.metrics.fallbacks, 1);
      expect(
        client.sent.where((m) => m.type == SplitMessageType.prepare).length,
        1,
        reason: 'a timeout must not duplicate the request',
      );
      expect(
        client.sent.where((m) => m.type == SplitMessageType.abort).length,
        1,
      );
      await sub.cancel();
      await server.close();
    });

    test('timeout after the first token stops and offers Try on the PC, no retry', () async {
      final (MemoryMessenger client, MemoryMessenger server) =
          MemoryMessenger.pair();
      final SplitCoordinator coordinator = SplitCoordinator(
        messenger: client,
        prefix: model.prefix,
        modelHash: model.modelHash,
        tokenizerHash: model.tokenizerHash,
        maxTokens: 3,
        deadlines: const SplitDeadlines(
          prepare: Duration(milliseconds: 200),
          prefill: Duration(milliseconds: 200),
          step: Duration(milliseconds: 80),
        ),
      );
      final StreamSubscription<SplitMessage> sub = server.incoming.listen((
        SplitMessage msg,
      ) async {
        if (msg.type == SplitMessageType.prepare) {
          await server.send(
            SplitMessage.ready(
              sessionId: msg.sessionId,
              seq: 0,
              modelHash: model.modelHash,
              tokenizerHash: model.tokenizerHash,
              layerCut: kRefLayerCut,
              totalLayers: kRefTotalLayers,
              tensor: _spec(),
            ),
          );
        } else if (msg.type == SplitMessageType.prefill) {
          await server.send(
            SplitMessage.token(
              sessionId: msg.sessionId,
              seq: 1,
              token: 2,
              pos: 0,
              done: false,
            ),
          );
        }
        // A step is never answered.
      });
      final SplitRunResult result = await coordinator.run();
      expect(result.ok, isFalse);
      expect(result.errorCode, SplitErrorCode.timeout);
      expect(result.tokens, <int>[2]);
      expect(result.failureAction, SplitFailureAction.stopAndOfferPc);
      expect(result.metrics.pcOffers, 1);
      expect(result.metrics.fallbacks, 0);
      expect(
        client.sent.where((m) => m.type == SplitMessageType.step).length,
        1,
        reason: 'a timed-out step must never be sent twice',
      );
      await sub.cancel();
      await server.close();
    });

    test('disconnect before the first token falls back to Phase A', () async {
      final (MemoryMessenger client, MemoryMessenger server) =
          MemoryMessenger.pair();
      final StreamSubscription<SplitMessage> sub = server.incoming.listen((
        SplitMessage msg,
      ) async {
        await server.drop();
      });
      final SplitCoordinator coordinator = SplitCoordinator(
        messenger: client,
        prefix: model.prefix,
        modelHash: model.modelHash,
        tokenizerHash: model.tokenizerHash,
        maxTokens: 3,
        deadlines: _short,
      );
      final SplitRunResult result = await coordinator.run();
      expect(result.ok, isFalse);
      expect(result.errorCode, SplitErrorCode.disconnected);
      expect(result.tokensBeforeFailure, 0);
      expect(result.failureAction, SplitFailureAction.fallbackToPhaseA);
      await sub.cancel();
      await server.close();
    });

    test('disconnect after the first token stops and offers Try on the PC', () async {
      final (MemoryMessenger client, MemoryMessenger server) =
          MemoryMessenger.pair();
      final SplitCoordinator coordinator = SplitCoordinator(
        messenger: client,
        prefix: model.prefix,
        modelHash: model.modelHash,
        tokenizerHash: model.tokenizerHash,
        maxTokens: 3,
        deadlines: _short,
      );
      final StreamSubscription<SplitMessage> sub = server.incoming.listen((
        SplitMessage msg,
      ) async {
        if (msg.type == SplitMessageType.prepare) {
          await server.send(
            SplitMessage.ready(
              sessionId: msg.sessionId,
              seq: 0,
              modelHash: model.modelHash,
              tokenizerHash: model.tokenizerHash,
              layerCut: kRefLayerCut,
              totalLayers: kRefTotalLayers,
              tensor: _spec(),
            ),
          );
        } else if (msg.type == SplitMessageType.prefill) {
          await server.send(
            SplitMessage.token(
              sessionId: msg.sessionId,
              seq: 1,
              token: 2,
              pos: 0,
              done: false,
            ),
          );
        } else if (msg.type == SplitMessageType.step) {
          await server.drop();
        }
      });
      final SplitRunResult result = await coordinator.run();
      expect(result.ok, isFalse);
      expect(result.errorCode, SplitErrorCode.disconnected);
      expect(result.tokens, <int>[2]);
      expect(result.failureAction, SplitFailureAction.stopAndOfferPc);
      await sub.cancel();
      await server.close();
    });

    test('idle stage times out, drops the session and refuses late frames', () async {
      final setup = await startStage(
        deadlines: const SplitDeadlines(
          prepare: Duration(milliseconds: 300),
          prefill: Duration(milliseconds: 300),
          step: Duration(milliseconds: 300),
          idle: Duration(milliseconds: 90),
        ),
      );
      final String session = newSplitSessionId();
      await setup.client.send(_prepare(session: session));
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.ready));
      await _until(() => setup.received.any((m) => m.type == SplitMessageType.error));
      expect(setup.received.last.code, SplitErrorCode.timeout);
      expect(setup.stage.hasActiveSession, isFalse);
      setup.received.clear();
      // A late prefill for the old session is refused as unknown_session.
      await setup.client.send(
        SplitMessage.prefill(sessionId: session, seq: 1, tensor: _prefillTensor()),
      );
      await _until(() => setup.received.isNotEmpty);
      expect(setup.received.last.type, SplitMessageType.error);
      expect(setup.received.last.code, SplitErrorCode.unknownSession);
      await setup.cleanup();
    });

    test('a token arriving after the user said stop is ignored', () async {
      final (MemoryMessenger client, MemoryMessenger server) =
          MemoryMessenger.pair();
      final SplitCoordinator coordinator = SplitCoordinator(
        messenger: client,
        prefix: model.prefix,
        modelHash: model.modelHash,
        tokenizerHash: model.tokenizerHash,
        maxTokens: 3,
        deadlines: _short,
      );
      final Completer<void> stepSeen = Completer<void>();
      final StreamSubscription<SplitMessage> sub = server.incoming.listen((
        SplitMessage msg,
      ) async {
        if (msg.type == SplitMessageType.prepare) {
          await server.send(
            SplitMessage.ready(
              sessionId: msg.sessionId,
              seq: 0,
              modelHash: model.modelHash,
              tokenizerHash: model.tokenizerHash,
              layerCut: kRefLayerCut,
              totalLayers: kRefTotalLayers,
              tensor: _spec(),
            ),
          );
        } else if (msg.type == SplitMessageType.prefill) {
          await server.send(
            SplitMessage.token(
              sessionId: msg.sessionId,
              seq: 1,
              token: 2,
              pos: 0,
              done: false,
            ),
          );
        } else if (msg.type == SplitMessageType.step) {
          if (!stepSeen.isCompleted) stepSeen.complete();
        }
      });
      final Future<SplitRunResult> run = coordinator.run();
      await stepSeen.future;
      coordinator.cancel();
      // A model answer that arrives after stop must change nothing.
      await server.send(
        SplitMessage.token(
          sessionId: 'whatever',
          seq: 2,
          token: 9,
          pos: 1,
          done: true,
        ),
      );
      final SplitRunResult result = await run;
      expect(result.ok, isFalse);
      expect(result.errorCode, SplitErrorCode.timeout);
      expect(result.tokens, <int>[2]);
      await sub.cancel();
      await server.close();
    });

    test('stage refuses a frame for an unknown session', () async {
      final setup = await startStage();
      final String session = newSplitSessionId();
      await setup.client.send(
        SplitMessage.prefill(sessionId: session, seq: 1, tensor: _prefillTensor()),
      );
      await _until(() => setup.received.isNotEmpty);
      expect(setup.received.first.code, SplitErrorCode.unknownSession);
      await setup.cleanup();
    });
  });
}
