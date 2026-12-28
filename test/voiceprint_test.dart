import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/voiceprint.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A fake unit vector of [kVoiceprintDimensions] numbers, mostly along [axis]
/// with a little of the next axis, so two vectors are not identical.
List<double> fakeVector(int axis, {double mix = 0}) {
  final List<double> v = List<double>.filled(kVoiceprintDimensions, 0);
  v[axis] = 1.0;
  if (mix != 0) {
    v[(axis + 1) % kVoiceprintDimensions] = mix;
  }
  final double norm = math.sqrt(v.fold<double>(0, (double s, double x) => s + x * x));
  return v.map((double x) => x / norm).toList();
}

/// A vector that makes cosine similarity [target] with [enrolled] (which must
/// be a unit vector along axis 0).
List<double> vectorAtSimilarity(double target) {
  final List<double> v = List<double>.filled(kVoiceprintDimensions, 0);
  v[0] = target;
  v[1] = math.sqrt(1 - target * target);
  return v;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('embedding averaging', () {
    test('two unit vectors average to the normalized mean', () {
      final List<double> a = List<double>.filled(kVoiceprintDimensions, 0)
        ..[0] = 1;
      final List<double> b = List<double>.filled(kVoiceprintDimensions, 0)
        ..[1] = 1;
      final List<double> avg = averageVoiceprints(<List<double>>[a, b]);
      expect(avg.length, kVoiceprintDimensions);
      expect(avg[0], closeTo(math.sqrt1_2, 1e-9));
      expect(avg[1], closeTo(math.sqrt1_2, 1e-9));
      // The averaged voiceprint is L2-normalized.
      final double norm = math.sqrt(
        avg.fold<double>(0, (double s, double x) => s + x * x),
      );
      expect(norm, closeTo(1.0, 1e-9));
    });

    test('same vector averaged with itself gives the same vector', () {
      final List<double> a = fakeVector(3, mix: 0.4);
      final List<double> avg = averageVoiceprints(<List<double>>[a, a, a]);
      expect(avg.length, kVoiceprintDimensions);
      for (int i = 0; i < avg.length; i++) {
        expect(avg[i], closeTo(a[i], 1e-9));
      }
    });

    test('five fake samples make one normalized voiceprint', () {
      final List<List<double>> samples = <List<double>>[
        fakeVector(0, mix: 0.10),
        fakeVector(0, mix: 0.20),
        fakeVector(0, mix: 0.05),
        fakeVector(0, mix: 0.15),
        fakeVector(0, mix: 0.12),
      ];
      final List<double> avg = averageVoiceprints(samples);
      expect(avg.length, kVoiceprintDimensions);
      expect(
        cosineSimilarity(avg, fakeVector(0)),
        greaterThan(0.95),
      );
      final double norm = math.sqrt(
        avg.fold<double>(0, (double s, double x) => s + x * x),
      );
      expect(norm, closeTo(1.0, 1e-9));
    });

    test('empty input or wrong-sized vectors give an empty voiceprint', () {
      expect(averageVoiceprints(const <List<double>>[]), isEmpty);
      expect(
        averageVoiceprints(<List<double>>[
          <double>[1, 0],
          <double>[1, 0],
        ]).length,
        2, // same-length vectors still average; the length check is at save
      );
      expect(
        averageVoiceprints(<List<double>>[
          const <double>[1, 0],
          const <double>[1, 0, 0],
        ]).length,
        2,
      );
      expect(
        averageVoiceprints(<List<double>>[
          const <double>[0, 0],
          const <double>[0, 0],
        ]),
        isEmpty,
      );
    });
  });

  group('cosine similarity and the bar', () {
    final List<double> enrolled = fakeVector(0);

    test('cosine of identical, opposite and orthogonal vectors', () {
      expect(cosineSimilarity(enrolled, fakeVector(0)), closeTo(1.0, 1e-9));
      final List<double> opposite = List<double>.filled(kVoiceprintDimensions, 0)
        ..[0] = -1;
      expect(cosineSimilarity(enrolled, opposite), closeTo(-1.0, 1e-9));
      expect(cosineSimilarity(enrolled, fakeVector(1)), closeTo(0.0, 1e-9));
      expect(cosineSimilarity(enrolled, const <double>[]), 0);
      expect(cosineSimilarity(enrolled, const <double>[1, 0]), 0);
    });

    test('a fake vector above the bar is accepted', () {
      final VoiceCheckResult ok = checkVoice(
        enrolled: enrolled,
        query: vectorAtSimilarity(0.60),
      );
      expect(ok.verdict, VoiceVerdict.accept);
      expect(ok.similarity, closeTo(0.60, 1e-9));
      // Exactly on the bar is accepted (the bar is "at or above").
      expect(
        checkVoice(
          enrolled: enrolled,
          query: vectorAtSimilarity(kVoiceprintThreshold),
        ).verdict,
        VoiceVerdict.accept,
      );
    });

    test('a different voice below the bar is rejected', () {
      final VoiceCheckResult no = checkVoice(
        enrolled: enrolled,
        query: vectorAtSimilarity(0.40),
      );
      expect(no.verdict, VoiceVerdict.reject);
      expect(no.similarity, closeTo(0.40, 1e-9));
      // A different speaker's embedding: near zero similarity.
      final VoiceCheckResult other = checkVoice(
        enrolled: enrolled,
        query: vectorAtSimilarity(0.20),
      );
      expect(other.verdict, VoiceVerdict.reject);
      expect(kVoiceprintThreshold, 0.47);
      // The worst other synthetic voice scored 0.39; the owner with room noise
      // scored at least 0.62, so 0.47 sits in the gap.
      expect(
        checkVoice(enrolled: enrolled, query: vectorAtSimilarity(0.39)).verdict,
        VoiceVerdict.reject,
      );
      expect(
        checkVoice(enrolled: enrolled, query: vectorAtSimilarity(0.62)).verdict,
        VoiceVerdict.accept,
      );
    });

    test('a bad query is rejected when a voiceprint exists', () {
      expect(
        checkVoice(enrolled: enrolled, query: null).verdict,
        VoiceVerdict.reject,
      );
      expect(
        checkVoice(enrolled: enrolled, query: const <double>[1, 0]).verdict,
        VoiceVerdict.reject,
      );
      final List<double> nan = vectorAtSimilarity(0.9)..[2] = double.nan;
      expect(
        checkVoice(enrolled: enrolled, query: nan).verdict,
        VoiceVerdict.reject,
      );
    });

    test('no voiceprint falls back to today (check is skipped)', () {
      expect(
        checkVoice(enrolled: null, query: vectorAtSimilarity(0.99)).verdict,
        VoiceVerdict.noVoiceprint,
      );
      expect(
        checkVoice(enrolled: const <double>[], query: null).verdict,
        VoiceVerdict.noVoiceprint,
      );
    });
  });

  group('saved voiceprint', () {
    late MemorySecretStore secrets;
    setUp(() {
      secrets = MemorySecretStore();
      SecureSecrets.setStoreForTesting(secrets);
      SharedPreferences.setMockInitialValues(<String, Object>{});
    });
    tearDown(() => SecureSecrets.setStoreForTesting(null));

    test('save, load, replace on retrain, clear', () async {
      expect(await Voiceprint.load(), isNull);

      final List<double> first = averageVoiceprints(<List<double>>[
        fakeVector(0, mix: 0.1),
        fakeVector(0, mix: 0.2),
      ]);
      await Voiceprint.save(Voiceprint(embedding: first));
      final Voiceprint? loaded = await Voiceprint.load();
      expect(loaded, isNotNull);
      expect(loaded!.embedding.length, kVoiceprintDimensions);
      for (int i = 0; i < first.length; i++) {
        expect(loaded.embedding[i], closeTo(first[i], 1e-9));
      }

      // Retraining replaces the old voiceprint.
      final List<double> second = averageVoiceprints(<List<double>>[
        fakeVector(5, mix: 0.3),
      ]);
      await Voiceprint.save(Voiceprint(embedding: second));
      final Voiceprint? replaced = await Voiceprint.load();
      expect(cosineSimilarity(replaced!.embedding, second), closeTo(1.0, 1e-9));
      expect(cosineSimilarity(replaced.embedding, first), lessThan(0.1));

      await Voiceprint.clear();
      expect(await Voiceprint.load(), isNull);
    });

    test('a plain legacy voiceprint moves to secure storage and is deleted',
        () async {
      final List<double> embedding = List<double>.generate(
        kVoiceprintDimensions,
        (int i) => i == 0 ? 1.0 : 0.0,
      );
      final String raw = jsonEncode(<String, Object?>{
        'version': Voiceprint.formatVersion,
        'embedding': embedding,
      });
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setString(Voiceprint.storeKey, raw);

      expect(await Voiceprint.load(), isNotNull);
      expect(secrets.values[SecureSecrets.keyVoiceprint], raw);
      expect(prefs.containsKey(Voiceprint.storeKey), isFalse);
    });

    test('bad stored data loads as no voiceprint', () async {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setString(Voiceprint.storeKey, 'not json');
      expect(await Voiceprint.load(), isNull);
      await prefs.setString(
        Voiceprint.storeKey,
        jsonEncode(<String, Object?>{
          'version': Voiceprint.formatVersion,
          'embedding': <int>[1, 2, 3],
        }),
      );
      expect(await Voiceprint.load(), isNull);
    });

    test('an old-style voiceprint without a version is ignored', () async {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final List<double> embedding = List<double>.generate(
        kVoiceprintDimensions,
        (int i) => i == 0 ? 1.0 : 0.0,
      );
      // Shape saved by builds 177/178: no version field.
      await prefs.setString(
        Voiceprint.storeKey,
        jsonEncode(<String, Object?>{
          'model': kVoiceprintModelName,
          'dim': embedding.length,
          'embedding': embedding,
        }),
      );
      // Read as "no voiceprint", so the wake word works without a bad check.
      expect(await Voiceprint.load(), isNull);
      // A new save (with the version) is read normally.
      await Voiceprint.save(Voiceprint(embedding: embedding));
      expect(await Voiceprint.load(), isNotNull);
    });
  });

  group('speech clipping for the speaker model', () {
    test('match score is 0 to 100 and gives a simple band', () {
      final List<double> profile = averageVoiceprints(<List<double>>[
        fakeVector(0, mix: 0.1),
        fakeVector(0, mix: 0.2),
      ]);
      final double score = voiceprintMatchScore(profile, <List<double>>[
        fakeVector(0, mix: 0.1),
        fakeVector(0, mix: 0.2),
      ]);
      expect(score, greaterThan(95));
      expect(score, lessThanOrEqualTo(100));
      expect(voiceMatchBand(score.round()), 'Good');
      expect(voiceMatchBand(80), 'Good');
      expect(voiceMatchBand(79), 'Fair');
      expect(voiceMatchBand(65), 'Fair');
      expect(voiceMatchBand(64), 'Weak');
      expect(voiceprintMatchScore(profile, const <List<double>>[]), 0);
      expect(voiceMatchBand(0), 'Weak');
    });

    test('noise mixing returns null for silence and keeps speech length', () {
      final Int16List speech = Int16List(16000);
      for (int i = 0; i < speech.length; i++) {
        speech[i] = (3000 * math.sin(2 * math.pi * 300 * i / 16000)).round();
      }
      final Int16List noise = Int16List(8000);
      for (int i = 0; i < noise.length; i++) {
        noise[i] = (100 * math.sin(2 * math.pi * 700 * i / 16000)).round();
      }
      expect(mixVoiceNoise(speech, Int16List(0)), isNull);
      expect(mixVoiceNoise(Int16List(0), noise), isNull);
      expect(mixVoiceNoise(speech, Int16List(8000)), isNull);
      final Int16List? mixed = mixVoiceNoise(speech, noise, snrDb: 10);
      expect(mixed, isNotNull);
      expect(mixed!.length, speech.length);
      // The mixed signal is different from the clean one and stays 16-bit.
      expect(mixed[100], isNot(speech[100]));
    });

    test('silence gives no input', () {
      expect(pcmToVoiceprintInput(Int16List(16000)), isNull);
      expect(pcmToVoiceprintInput(Int16List(0)), isNull);
    });

    test('speech in a quiet window gives the speech, in the model range', () {
      final Int16List pcm = Int16List(48000); // 3 s
      // 0.6 s of a 300 Hz tone in the middle: "speech".
      for (int i = 20000; i < 29600; i++) {
        pcm[i] = (8000 * math.sin(2 * math.pi * 300 * i / 16000)).round();
      }
      final Float32List? input = pcmToVoiceprintInput(pcm);
      expect(input, isNotNull);
      expect(input!.length, greaterThanOrEqualTo(kVoiceprintMinSamples));
      expect(input.length, lessThanOrEqualTo(kVoiceprintMaxSamples));
      expect(input.length, lessThan(pcm.length)); // quiet ends trimmed
      double peak = 0;
      for (final double s in input) {
        peak = math.max(peak, s.abs());
      }
      expect(peak, greaterThan(0.1));
      expect(peak, lessThanOrEqualTo(1.0));
    });
  });
}
