// Model adapters behind the split state machines.
//
// The coordinator owns the prefix half (tokenizer + embedding + first layers);
// the stage owns the suffix half (remaining layers + output + sampling). Both
// halves have the same metadata checks so a mismatch fails before the first
// token. The tiny reference model and the real Llama 3.2 1B split implement
// these two interfaces.
library;

import 'dart:typed_data';

import 'reference_model.dart';
import 'split_protocol.dart';

/// A local failure with a fixed protocol error code and a plain sentence.
class SplitModelException implements Exception {
  const SplitModelException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'SplitModelException($code: $message)';
}

/// The prefix half, as the coordinator sees it.
abstract class SplitPrefixCompute {
  // Implementations provide specTensor() too; it is not inherited by
  // `implements`, so each implementation states it in one line.
  String get modelHash;
  String get tokenizerHash;
  int get layerCut;
  int get totalLayers;
  int get hiddenDim;
  int get vocabSize;

  /// Shape and type of one hidden vector, used in prepare.
  SplitTensor specTensor();

  Future<List<int>> tokenize(String prompt);

  Future<List<Float32List>> hiddenForPrompt(List<int> tokens);

  Future<Float32List> hiddenForToken(int token, int pos);

  /// Local full-model reference run for the tiny model, or null when this
  /// half cannot run the full model on this device.
  Future<List<int>?> runOneDevice(List<int> tokens, {required int maxTokens});

  Future<void> reset();

  Future<String> detokenize(List<int> tokens);

  Future<void> dispose();
}

/// The suffix half, as the stage sees it.
abstract class SplitSuffixCompute {
  String get modelHash;
  String get tokenizerHash;
  int get layerCut;
  int get totalLayers;
  int get hiddenDim;
  int get vocabSize;
  int get eosToken;

  Future<void> reset();

  Future<int> samplePrefill(List<Float32List> rows);

  Future<int> sampleStep(Float32List hidden, int pos);

  Future<void> dispose();
}

typedef SplitModelProgress = void Function(String phase, int tokens);

/// Wraps the tiny reference prefix in the compute interface.
class ReferencePrefixCompute implements SplitPrefixCompute {
  ReferencePrefixCompute(
    this.prefix, {
    required this.modelHash,
    required this.tokenizerHash,
  });

  final ReferencePrefix prefix;

  @override
  final String modelHash;

  @override
  final String tokenizerHash;

  @override
  int get layerCut => kRefLayerCut;

  @override
  int get totalLayers => kRefTotalLayers;

  @override
  int get hiddenDim => kRefDim;

  @override
  int get vocabSize => kRefVocabSize;

  @override
  SplitTensor specTensor() =>
      SplitTensor(<int>[hiddenDim], Float32List(hiddenDim));

  @override
  Future<List<int>> tokenize(String prompt) async => prefix.tokenize(prompt);

  @override
  Future<List<Float32List>> hiddenForPrompt(List<int> tokens) async =>
      prefix.hiddenForPrompt(tokens);

  @override
  Future<Float32List> hiddenForToken(int token, int pos) async =>
      prefix.hiddenForToken(token);

  @override
  Future<List<int>?> runOneDevice(
    List<int> tokens, {
    required int maxTokens,
  }) async => runReferenceOneDevice(tokens, maxTokens: maxTokens);

  @override
  Future<void> reset() async {}

  @override
  Future<String> detokenize(List<int> tokens) async => tokens
      .where((int t) => t > kRefUnkToken)
      .map((int t) => kRefVocab[t % kRefVocabSize])
      .join(' ');

  @override
  Future<void> dispose() async {}
}

/// Wraps the tiny reference suffix in the compute interface.
class ReferenceSuffixCompute implements SplitSuffixCompute {
  ReferenceSuffixCompute(
    this.suffix, {
    required this.modelHash,
    required this.tokenizerHash,
  });

  final ReferenceSuffix suffix;

  @override
  final String modelHash;

  @override
  final String tokenizerHash;

  @override
  int get layerCut => kRefLayerCut;

  @override
  int get totalLayers => kRefTotalLayers;

  @override
  int get hiddenDim => kRefDim;

  @override
  int get vocabSize => kRefVocabSize;

  @override
  int get eosToken => kRefEosToken;

  @override
  Future<void> reset() async {}

  @override
  Future<int> samplePrefill(List<Float32List> rows) async =>
      suffix.samplePrefill(rows);

  @override
  Future<int> sampleStep(Float32List hidden, int pos) async =>
      suffix.sample(hidden);

  @override
  Future<void> dispose() async {}
}
