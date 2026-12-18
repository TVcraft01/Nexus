// Real Llama 3.2 1B worker check. Needs the GGUF and the built native helper,
// so it runs only when NEXUS_SPLIT_MODEL_PATH is set; normal test runs skip it.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/split/llama_split_engine.dart';

void main() {
  final String modelPath = Platform.environment['NEXUS_SPLIT_MODEL_PATH'] ?? '';

  test(
    'real prefix+suffix matches the full model token for token',
    () async {
      final String path = modelPath;
      final LlamaSplitWorker prefixWorker = await LlamaSplitWorker.spawn();
      final LlamaSplitWorker suffixWorker = await LlamaSplitWorker.spawn();
      final LlamaSplitWorker fullWorker = await LlamaSplitWorker.spawn();
      try {
        final LoadResult prefixMeta = await prefixWorker.load(
          path: path,
          layerStart: 0,
          layerEnd: kRealLayerCut,
          threads: 8,
        );
        expect(prefixMeta.layers, kRealLayerCut);
        expect(prefixMeta.hidden, kRealHiddenDim);
        expect(prefixMeta.vocab, kRealVocabSize);
        final LoadResult suffixMeta = await suffixWorker.load(
          path: path,
          layerStart: kRealLayerCut,
          layerEnd: 0,
          threads: 8,
        );
        expect(suffixMeta.layers, kRealTotalLayers - kRealLayerCut);
        await fullWorker.load(path: path, layerStart: 0, layerEnd: 0, threads: 8);

        await prefixWorker.reset();
        final List<int> promptTokens = await prefixWorker.tokenize(
          kRealDefaultPrompt,
        );
        expect(promptTokens.length, inInclusiveRange(8, kRealMaxPromptTokens));

        // Split: prefix prefill -> suffix prefill -> greedy steps.
        final Stopwatch sw = Stopwatch()..start();
        final LlamaSplitPrefix prefix = LlamaSplitPrefix(prefixWorker);
        final LlamaSplitSuffix suffix = LlamaSplitSuffix(suffixWorker);
        await prefix.reset();
        await suffix.reset();
        final List<int> split = <int>[];
        final List<int> rows = promptTokens;
        final int t0 = sw.elapsedMilliseconds;
        final List<Float32List> rowVectors = await prefix.hiddenForPrompt(
          rows,
        );
        final int tPrefix = sw.elapsedMilliseconds - t0;
        int next = await suffix.samplePrefill(rowVectors);
        split.add(next);
        while (split.length < kRealMaxTokens && next != kRealEosToken) {
          final int pos = rows.length + split.length - 1;
          final hidden = await prefix.hiddenForToken(split.last, pos);
          next = await suffix.sampleStep(hidden, pos);
          split.add(next);
        }

        // Full model on one device.
        final LlamaSplitFull full = LlamaSplitFull(fullWorker);
        final int t1 = sw.elapsedMilliseconds;
        final List<int> alone = await full.generate(kRealDefaultPrompt);
        final int tFull = sw.elapsedMilliseconds - t1;

        expect(split, alone);
        final String answer = await prefix.detokenize(split);
        expect(answer.trim(), isNotEmpty);
        // ignore: avoid_print
        print(
          'REAL_SMOKE promptTokens=${promptTokens.length} '
          'tokens=${split.length} match=${_same(split, alone)} '
          'weightsPrefixBytes=${prefixMeta.bytes} '
          'weightsSuffixBytes=${suffixMeta.bytes} answerLen=${answer.trim().length} '
          'tPrefix=$tPrefix tTotal=${sw.elapsedMilliseconds} tFull=$tFull',
        );
      } finally {
        await prefixWorker.dispose();
        await suffixWorker.dispose();
        await fullWorker.dispose();
      }
    },
    skip: modelPath.isEmpty ? 'set NEXUS_SPLIT_MODEL_PATH' : false,
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (int i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
