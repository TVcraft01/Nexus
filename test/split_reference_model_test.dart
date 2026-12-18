// The tiny deterministic reference model: split halves must equal one device.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/split/reference_model.dart';

void main() {
  test('hashes are stable SHA-256 hex values', () async {
    final ReferenceModel a = await ReferenceModel.load();
    final ReferenceModel b = await ReferenceModel.load();
    expect(a.modelHash, b.modelHash);
    expect(a.tokenizerHash, b.tokenizerHash);
    expect(RegExp(r'^[0-9a-f]{64}$').hasMatch(a.modelHash), isTrue);
    expect(RegExp(r'^[0-9a-f]{64}$').hasMatch(a.tokenizerHash), isTrue);
    expect(a.modelHash, isNot(a.tokenizerHash));
  });

  test('tokenizer is deterministic on the fixed vocabulary', () async {
    final ReferenceModel model = await ReferenceModel.load();
    final List<int> tokens = model.tokenize('The Nexus split lab runs on two devices');
    expect(tokens, <int>[2, 3, 4, 5, 6, 7, 8, 9]);
    expect(model.tokenize('the nexus split lab runs on two devices'), tokens);
    expect(model.tokenize(''), <int>[kRefUnkToken]);
    expect(model.tokenize('zzz unknown words'), <int>[kRefUnkToken, kRefUnkToken, kRefUnkToken]);
    expect(model.tokenize('phone pc'), <int>[13, 14]);
  });

  test('split halves reproduce the one-device answer exactly', () async {
    final ReferenceModel model = await ReferenceModel.load();
    for (final String prompt in <String>[
      kRefDefaultPrompt,
      'hello world',
      'phone pc fast',
      'a tiny model at a time',
    ]) {
      final List<int> promptTokens = model.tokenize(prompt);
      final List<int> oneDevice = model.generateOnOneDevice(promptTokens);
      final List<int> oneDeviceAgain = runReferenceOneDevice(promptTokens);
      expect(oneDevice, oneDeviceAgain, reason: prompt);

      // What the coordinator sends, and what the stage samples.
      final List<Float32List> hidden = model.prefix.hiddenForPrompt(promptTokens);
      int first = 0;
      final List<int> split = <int>[];
      for (final Float32List row in hidden) {
        first = model.suffix.sample(row);
      }
      split.add(first);
      int current = first;
      while (split.length < kRefMaxTokens && current != kRefEosToken) {
        current = model.suffix.sample(model.prefix.hiddenForToken(current));
        split.add(current);
      }
      expect(split, oneDevice, reason: 'split == one-device for $prompt');
      // Determinism: the same prompt produces the same tokens twice.
      expect(model.generateOnOneDevice(promptTokens), oneDevice);
    }
  });

  test('the reference model produces a multi-token answer for the lab prompt', () async {
    final ReferenceModel model = await ReferenceModel.load();
    final List<int> tokens = model.generateOnOneDevice(
      model.tokenize(kRefDefaultPrompt),
    );
    expect(tokens, isNotEmpty);
    expect(tokens.length, greaterThan(1));
    expect(tokens.length, lessThanOrEqualTo(kRefMaxTokens));
  });

  test('spec tensor is shape [dim] and float32', () {
    final spec = ReferenceModel.specTensor();
    expect(spec.shape, <int>[kRefDim]);
    expect(spec.toJson()['type'], 'f32');
  });
}
