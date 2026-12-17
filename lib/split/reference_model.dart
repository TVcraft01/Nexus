// The tiny deterministic reference model for the Model split lab.
//
// It is deliberately not a chat model: it has a fixed 24-word vocabulary, a
// 16-wide embedding, two prefix layers on the coordinator and two suffix layers
// plus the output projection on the stage. Weights are generated from a fixed
// seed with 32-bit floats, so both halves agree bit for bit on every platform
// and the split answer can be compared with the one-device answer exactly.
//
// The coordinator owns the prompt, the tokenizer, the embedding and the prefix
// layers. The stage sees only hidden-state tensors and returns one sampled
// token at a time — never logits. No prompt text is logged anywhere.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show Sha256;

import 'split_protocol.dart';

/// Reference vocabulary. Index 0 is end-of-sequence and 1 is unknown.
const List<String> kRefVocab = <String>[
  '<eos>',
  '<unk>',
  'the',
  'nexus',
  'split',
  'lab',
  'runs',
  'on',
  'two',
  'devices',
  'a',
  'tiny',
  'model',
  'phone',
  'pc',
  'hello',
  'world',
  'fast',
  'slow',
  'test',
  'one',
  'token',
  'at',
  'time',
];

const int kRefEosToken = 0;
const int kRefUnkToken = 1;
const int kRefVocabSize = 24;
const int kRefDim = 16;
const int kRefPrefixLayers = 2;
const int kRefSuffixLayers = 2;
const int kRefTotalLayers = 4;
const int kRefLayerCut = 2;
const int kRefMaxTokens = 6;
const String kRefDefaultPrompt = 'the nexus split lab runs on two devices';

/// Deterministic 32-bit LCG, so the weights are the same on every platform.
class _Lcg {
  _Lcg(this._state);
  int _state;

  double next() {
    _state = (_state * 1664525 + 1013904223) & 0xffffffff;
    return (_state / 0xffffffff) * 2.0 - 1.0;
  }

  Float32List vector(int length, {double scale = 0.35}) {
    final Float32List out = Float32List(length);
    for (int i = 0; i < length; i++) {
      out[i] = next() * scale;
    }
    return out;
  }
}

/// All weights of the reference model, built once from a fixed seed.
class ReferenceWeights {
  ReferenceWeights._({
    required this.embedding,
    required this.prefixWeights,
    required this.prefixBiases,
    required this.suffixWeights,
    required this.suffixBiases,
    required this.outputWeights,
    required this.outputBias,
  });

  final Float32List embedding; // [vocab * dim]
  final List<Float32List> prefixWeights; // [prefix layers][dim * dim]
  final List<Float32List> prefixBiases; // [prefix layers][dim]
  final List<Float32List> suffixWeights; // [suffix layers][dim * dim]
  final List<Float32List> suffixBiases; // [suffix layers][dim]
  final Float32List outputWeights; // [vocab * dim]
  final Float32List outputBias; // [vocab]

  static final ReferenceWeights instance = _build();

  static ReferenceWeights _build() {
    final _Lcg rng = _Lcg(0x5eed1234);
    final Float32List embedding = rng.vector(kRefVocabSize * kRefDim, scale: 0.6);
    final List<Float32List> prefixWeights = <Float32List>[];
    final List<Float32List> prefixBiases = <Float32List>[];
    final List<Float32List> suffixWeights = <Float32List>[];
    final List<Float32List> suffixBiases = <Float32List>[];
    for (int layer = 0; layer < kRefTotalLayers; layer++) {
      final Float32List w = rng.vector(kRefDim * kRefDim, scale: 0.28);
      final Float32List b = rng.vector(kRefDim, scale: 0.1);
      if (layer < kRefLayerCut) {
        prefixWeights.add(w);
        prefixBiases.add(b);
      } else {
        suffixWeights.add(w);
        suffixBiases.add(b);
      }
    }
    final Float32List outputWeights = rng.vector(
      kRefVocabSize * kRefDim,
      scale: 0.5,
    );
    final Float32List outputBias = rng.vector(kRefVocabSize, scale: 0.15);
    // Make end-of-sequence unlikely in a short lab run: the point is to see
    // several one-token round trips, not to hit EOS on the first sample.
    outputBias[kRefEosToken] = -2.5;
    return ReferenceWeights._(
      embedding: embedding,
      prefixWeights: prefixWeights,
      prefixBiases: prefixBiases,
      suffixWeights: suffixWeights,
      suffixBiases: suffixBiases,
      outputWeights: outputWeights,
      outputBias: outputBias,
    );
  }

  /// A canonical byte dump for hashing: dimensions, then every weight.
  Uint8List canonicalBytes() {
    final BytesBuilder out = BytesBuilder(copy: false);
    void take(Float32List values) {
      final ByteData data = ByteData(values.length * 4);
      for (int i = 0; i < values.length; i++) {
        data.setFloat32(i * 4, values[i], Endian.little);
      }
      out.add(data.buffer.asUint8List());
    }

    out.add(utf8.encode('nexus.refmodel.v1|$kRefVocabSize|$kRefDim|'
        '$kRefPrefixLayers|$kRefSuffixLayers|$kRefTotalLayers|'));
    take(embedding);
    for (final Float32List w in prefixWeights) {
      take(w);
    }
    for (final Float32List b in prefixBiases) {
      take(b);
    }
    for (final Float32List w in suffixWeights) {
      take(w);
    }
    for (final Float32List b in suffixBiases) {
      take(b);
    }
    take(outputWeights);
    take(outputBias);
    return out.toBytes();
  }
}

/// A 32-bit layer: y[i] = tanh(b[i] + sum_j W[i*dim+j] * x[j]).
Float32List _affineTanh(
  Float32List x,
  Float32List weights,
  Float32List bias,
  int dim,
) {
  final Float32List y = Float32List(dim);
  for (int i = 0; i < dim; i++) {
    double sum = bias[i];
    final int row = i * dim;
    for (int j = 0; j < dim; j++) {
      sum += weights[row + j] * x[j];
    }
    // tanh in double, then rounded to 32-bit float by the Float32List store.
    final double e = sum > 20 ? 20 : (sum < -20 ? -20 : sum);
    final double ex = _exp(e);
    final double t = (ex - 1) / (ex + 1);
    y[i] = t;
  }
  return y;
}

double _exp(double x) {
  // A small deterministic exp, so the model does not depend on platform libm
  // differences in tanh. Range is clamped by the caller.
  double term = 1.0;
  double sum = 1.0;
  for (int i = 1; i <= 18; i++) {
    term *= x / i;
    sum += term;
  }
  return sum;
}

/// The coordinator's half: tokenizer, embedding and the first layers.
class ReferencePrefix {
  ReferencePrefix([ReferenceWeights? weights])
    : _weights = weights ?? ReferenceWeights.instance;

  final ReferenceWeights _weights;

  /// Tokenizes [prompt] to the fixed vocabulary. Unknown words map to the unknown token (id 1).
  List<int> tokenize(String prompt) {
    final Iterable<String> words = prompt
        .toLowerCase()
        .split(RegExp(r'[^a-z0-9]+'))
        .where((String w) => w.isNotEmpty);
    final List<int> ids = <int>[];
    for (final String word in words) {
      final int index = kRefVocab.indexOf(word);
      if (index >= 0) {
        ids.add(index);
      } else {
        ids.add(kRefUnkToken);
      }
      if (ids.length >= kSplitMaxPromptTokens) break;
    }
    if (ids.isEmpty) {
      ids.add(kRefUnkToken);
    }
    return ids;
  }

  /// Each prompt token becomes one hidden vector after the prefix layers.
  List<Float32List> hiddenForPrompt(List<int> promptTokens) => <Float32List>[
    for (final int token in promptTokens) hiddenForToken(token),
  ];

  /// Embeds [token] and runs the prefix layers. Returns a 16-wide vector.
  Float32List hiddenForToken(int token) {
    final int dim = kRefDim;
    final Float32List x = Float32List(dim);
    final int row = (token % kRefVocabSize) * dim;
    for (int j = 0; j < dim; j++) {
      x[j] = _weights.embedding[row + j];
    }
    Float32List h = x;
    for (int layer = 0; layer < _weights.prefixWeights.length; layer++) {
      h = _affineTanh(
        h,
        _weights.prefixWeights[layer],
        _weights.prefixBiases[layer],
        dim,
      );
    }
    return h;
  }
}

/// The stage's half: the remaining layers, output projection, greedy sampling.
class ReferenceSuffix {
  ReferenceSuffix([ReferenceWeights? weights])
    : _weights = weights ?? ReferenceWeights.instance;

  final ReferenceWeights _weights;

  /// Runs the suffix layers over one hidden vector and returns one token id.
  /// Only the sampled token leaves this class; logits never do.
  int sample(Float32List hidden) {
    final int dim = kRefDim;
    Float32List h = Float32List.fromList(hidden);
    for (int layer = 0; layer < _weights.suffixWeights.length; layer++) {
      h = _affineTanh(
        h,
        _weights.suffixWeights[layer],
        _weights.suffixBiases[layer],
        dim,
      );
    }
    int best = 0;
    double bestScore = double.negativeInfinity;
    for (int v = 0; v < kRefVocabSize; v++) {
      double score = _weights.outputBias[v];
      final int row = v * dim;
      for (int j = 0; j < dim; j++) {
        score += _weights.outputWeights[row + j] * h[j];
      }
      // Greedy, ties to the lowest id: deterministic with no RNG.
      if (score > bestScore) {
        bestScore = score;
        best = v;
      }
    }
    return best;
  }

  /// Prefill: runs every row, then samples from the last row.
  int samplePrefill(List<Float32List> hiddenRows) {
    int last = 0;
    for (final Float32List row in hiddenRows) {
      last = sample(row);
    }
    return last;
  }
}

/// Identity hashes and both halves of the reference model.
class ReferenceModel {
  ReferenceModel._(this.modelHash, this.tokenizerHash);

  final String modelHash;
  final String tokenizerHash;

  final ReferencePrefix prefix = ReferencePrefix();
  final ReferenceSuffix suffix = ReferenceSuffix();

  static ReferenceModel? _cached;

  static Future<ReferenceModel> load() async {
    final ReferenceModel? cached = _cached;
    if (cached != null) return cached;
    final Sha256 sha = Sha256();
    final List<int> modelDigest = (await sha.hash(
      ReferenceWeights.instance.canonicalBytes(),
    )).bytes;
    final List<int> tokDigest = (await sha.hash(
      utf8.encode(kRefVocab.join('\n')),
    )).bytes;
    String hex(List<int> bytes) =>
        bytes.map((int b) => b.toRadixString(16).padLeft(2, '0')).join();
    final ReferenceModel model = ReferenceModel._(
      hex(modelDigest),
      hex(tokDigest),
    );
    _cached = model;
    return model;
  }

  /// The shape and type of one hidden vector, used in split.prepare/ready.
  static SplitTensor specTensor() => SplitTensor(<int>[kRefDim], Float32List(kRefDim));

  List<int> tokenize(String prompt) => prefix.tokenize(prompt);

  String detokenize(List<int> tokens) => tokens
      .where((int t) => t > kRefUnkToken)
      .map((int t) => kRefVocab[t % kRefVocabSize])
      .join(' ');

  /// One-device baseline: prefix and suffix on the same machine.
  List<int> generateOnOneDevice(List<int> promptTokens, {int maxTokens = kRefMaxTokens}) {
    final List<Float32List> hidden = prefix.hiddenForPrompt(promptTokens);
    Float32List current = hidden.last;
    final List<int> out = <int>[];
    for (int i = 0; i < maxTokens; i++) {
      final int token = suffix.sample(current);
      out.add(token);
      if (token == kRefEosToken) break;
      current = prefix.hiddenForToken(token);
    }
    return out;
  }

  Future<List<int>> runPromptOnOneDevice(String prompt, {int maxTokens = kRefMaxTokens}) async =>
      generateOnOneDevice(tokenize(prompt), maxTokens: maxTokens);
}

/// The one-device baseline without loading hashes: same weights and layers as
/// the split halves, run in one process.
List<int> runReferenceOneDevice(
  List<int> promptTokens, {
  int maxTokens = kRefMaxTokens,
}) {
  final ReferencePrefix prefix = ReferencePrefix();
  final ReferenceSuffix suffix = ReferenceSuffix();
  final List<Float32List> hidden = prefix.hiddenForPrompt(promptTokens);
  Float32List current = hidden.last;
  final List<int> out = <int>[];
  for (int i = 0; i < maxTokens; i++) {
    final int token = suffix.sample(current);
    out.add(token);
    if (token == kRefEosToken) break;
    current = prefix.hiddenForToken(token);
  }
  return out;
}
