// Real Llama 3.2 1B shapes through the coordinator: hard step timeout after
// the first token stops the run and offers the PC, with no retry.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/split/llama_split_engine.dart';
import 'package:nexus/split/split_coordinator.dart';
import 'package:nexus/split/split_lab_service.dart';
import 'package:nexus/split/split_metrics.dart';
import 'package:nexus/split/split_models.dart';
import 'package:nexus/split/split_protocol.dart';

import 'split_harness.dart';

class _RealShapePrefix implements SplitPrefixCompute {
  @override
  String get modelHash => kRealModelHash;
  @override
  String get tokenizerHash => kRealTokenizerHash;
  @override
  int get layerCut => kRealLayerCut;
  @override
  int get totalLayers => kRealTotalLayers;
  @override
  int get hiddenDim => kRealHiddenDim;
  @override
  int get vocabSize => kRealVocabSize;

  @override
  SplitTensor specTensor() =>
      SplitTensor(<int>[hiddenDim], Float32List(hiddenDim));

  @override
  Future<List<int>> tokenize(String prompt) async => <int>[11, 12, 13];

  @override
  Future<List<Float32List>> hiddenForPrompt(List<int> tokens) async =>
      <Float32List>[
        for (int i = 0; i < tokens.length; i++) Float32List(hiddenDim),
      ];

  @override
  Future<Float32List> hiddenForToken(int token, int pos) async =>
      Float32List(hiddenDim);

  @override
  Future<List<int>?> runOneDevice(
    List<int> tokens, {
    required int maxTokens,
  }) async => null;

  @override
  Future<void> reset() async {}

  @override
  Future<String> detokenize(List<int> tokens) async => '';

  @override
  Future<void> dispose() async {}
}

void main() {
  test('real-shape timeout after the first token stops with the plain sentence',
      () async {
    final (MemoryMessenger client, MemoryMessenger server) =
        MemoryMessenger.pair();
    final List<String> phases = <String>[];
    final StreamSubscription<SplitMessage> sub = server.incoming.listen((
      SplitMessage msg,
    ) async {
      if (msg.type == SplitMessageType.prepare) {
        await server.send(
          SplitMessage.ready(
            sessionId: msg.sessionId,
            seq: 0,
            modelHash: kRealModelHash,
            tokenizerHash: kRealTokenizerHash,
            layerCut: kRealLayerCut,
            totalLayers: kRealTotalLayers,
            tensor: SplitTensor(
              <int>[kRealHiddenDim],
              Float32List(kRealHiddenDim),
            ),
          ),
        );
      } else if (msg.type == SplitMessageType.prefill) {
        expect(msg.tensor!.shape, <int>[3, kRealHiddenDim]);
        await server.send(
          SplitMessage.token(
            sessionId: msg.sessionId,
            seq: 1,
            token: 100,
            pos: 0,
            done: false,
          ),
        );
      }
      // A step request is never answered: the coordinator must time out.
    });
    final SplitMetrics metrics = SplitMetrics();
    final SplitCoordinator coordinator = SplitCoordinator.model(
      messenger: client,
      prefix: _RealShapePrefix(),
      maxTokens: 8,
      deadlines: const SplitDeadlines(
        prepare: Duration(milliseconds: 500),
        prefill: Duration(milliseconds: 500),
        step: Duration(milliseconds: 80),
        idle: Duration(seconds: 1),
      ),
      metrics: metrics,
      onProgress: (String phase, int tokens) => phases.add('$phase:$tokens'),
    );
    final SplitRunResult result = await coordinator.run(prompt: 'test');
    expect(result.ok, isFalse);
    expect(result.errorCode, SplitErrorCode.timeout);
    expect(result.tokensBeforeFailure, 1);
    expect(result.failureAction, SplitFailureAction.stopAndOfferPc);
    expect(result.metrics.prefixMs, greaterThanOrEqualTo(0));
    expect(result.metrics.firstTokenMs, greaterThan(0));
    expect(
      splitFailureSentence(
        result.errorCode,
        tokensBeforeFailure: result.tokensBeforeFailure,
        message: result.errorMessage,
      ),
      'The PC stage stopped before the answer finished. Try on the PC.',
    );
    expect(phases, contains('preparing:0'));
    expect(phases, contains('prefilling:0'));
    expect(phases, contains('generating:1'));
    await sub.cancel();
    await server.close();
  });
}
