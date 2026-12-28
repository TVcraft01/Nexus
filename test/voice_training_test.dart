import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/voice_training.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('sample averaging and lowest', () {
    test('mean is the sum divided by the count', () {
      expect(trainingMean(<double>[0.8, 0.9, 1.0]), closeTo(0.9, 1e-9));
      expect(
        trainingMean(<double>[0.62, 0.71, 0.66, 0.9, 0.81]),
        closeTo(0.74, 1e-9),
      );
      expect(trainingMean(const <double>[]), 0);
    });

    test('lowest is the smallest sample', () {
      expect(trainingLowest(<double>[0.8, 0.4, 0.9]), 0.4);
      expect(trainingLowest(<double>[0.7]), 0.7);
      expect(trainingLowest(const <double>[]), 0);
    });
  });

  group('wake threshold rule', () {
    test('no samples keeps the default', () {
      expect(trainedWakeThreshold(scores: const <double>[]), kDefaultWakeThreshold);
      expect(kDefaultWakeThreshold, 0.65);
    });

    test('sits the margin under the lowest sample', () {
      // lowest 0.80, margin 0.12 -> 0.68
      final double t = trainedWakeThreshold(
        scores: const <double>[0.92, 0.85, 0.8, 0.95, 0.88],
      );
      expect(t, closeTo(0.68, 1e-9));
      expect(t, lessThan(0.8));
    });

    test('never goes under 0.50 and never over 0.70', () {
      // lowest 0.55 -> 0.43, clamped to the 0.50 floor
      expect(
        trainedWakeThreshold(scores: const <double>[0.55, 0.6, 0.58, 0.61, 0.57]),
        0.5,
      );
      // lowest 0.99 -> 0.87, capped at 0.70 (not 0.78 like build 177)
      expect(
        trainedWakeThreshold(scores: const <double>[0.99, 0.99, 0.99, 0.99, 0.99]),
        0.70,
      );
    });

    test('stays above the measured room noise', () {
      // noise 0.55 raises the floor to 0.65; lowest 0.80 -> 0.68 stays above.
      expect(
        trainedWakeThreshold(
          scores: const <double>[0.8, 0.85, 0.9, 0.82, 0.87],
          noise: 0.55,
        ),
        closeTo(0.68, 1e-9),
      );
      // A noisy room (0.70 -> floor 0.80) lifts the threshold over 0.68.
      expect(
        trainedWakeThreshold(
          scores: const <double>[0.85, 0.9, 0.88, 0.86, 0.92],
          noise: 0.70,
        ),
        closeTo(0.8, 1e-9),
      );
    });

    test('a session is accepted only when the lowest sample clears the floor', () {
      // lowest 0.80: 0.80 - 0.12 = 0.68 >= 0.50 -> accepted.
      expect(
        trainingAcceptable(scores: const <double>[0.8, 0.85, 0.9, 0.82, 0.87]),
        isTrue,
      );
      // lowest 0.55: 0.55 - 0.12 = 0.43 < 0.50 -> not accepted, so the
      // threshold can never end up above the user's own voice.
      expect(
        trainingAcceptable(scores: const <double>[0.55, 0.6, 0.58, 0.61, 0.57]),
        isFalse,
      );
      // Too few samples is not a training result either.
      expect(trainingAcceptable(scores: const <double>[0.9, 0.9]), isFalse);
      // A noisy room can make an otherwise good session unacceptable.
      expect(
        trainingAcceptable(
          scores: const <double>[0.8, 0.85, 0.9, 0.82, 0.87],
          noise: 0.70,
        ),
        isFalse,
      );
      expect(trainingRequiredLowest(), closeTo(0.62, 1e-9));
      expect(trainingRequiredLowest(noise: 0.55), closeTo(0.77, 1e-9));
    });
  });

  group('saved training profile', () {
    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
    });

    test('no saved training means the default threshold', () async {
      expect(await VoiceTrainingProfile.load(), isNull);
      expect(await VoiceTrainingProfile.storedThreshold(), kDefaultWakeThreshold);
    });

    test('saving remembers trained flag, mean, lowest and threshold', () async {
      final VoiceTrainingProfile profile = VoiceTrainingProfile.fromSamples(
        samples: const <double>[0.90, 0.86, 0.82, 0.94, 0.88],
        noise: 0.05,
      );
      await VoiceTrainingProfile.save(profile);

      final VoiceTrainingProfile? loaded = await VoiceTrainingProfile.load();
      expect(loaded, isNotNull);
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(VoiceTrainingProfile.trainedKey), isTrue);
      expect(loaded!.mean, closeTo(profile.mean, 1e-9));
      expect(loaded.lowest, closeTo(0.82, 1e-9));
      expect(loaded.threshold, closeTo(0.70, 1e-9));
      // The wake threshold stays at the default whatever the saved profile says.
      expect(await VoiceTrainingProfile.storedThreshold(), kDefaultWakeThreshold);

      // Retraining replaces the saved result.
      final VoiceTrainingProfile again = VoiceTrainingProfile.fromSamples(
        samples: const <double>[0.95, 0.93, 0.90, 0.96, 0.94],
        noise: 0.02,
      );
      await VoiceTrainingProfile.save(again);
      expect(
        (await VoiceTrainingProfile.load())!.threshold,
        closeTo(0.70, 1e-9),
      );

      // Clearing goes back to the default.
      await VoiceTrainingProfile.clear();
      expect(await VoiceTrainingProfile.load(), isNull);
      expect(await VoiceTrainingProfile.storedThreshold(), kDefaultWakeThreshold);
    });

    test('an old 0.78 saved threshold is ignored: default 0.65 is used', () async {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setBool(VoiceTrainingProfile.trainedKey, true);
      await prefs.setString(
        VoiceTrainingProfile.profileKey,
        '{"samples":[0.9,0.9,0.9,0.9,0.9],"mean":0.9,"lowest":0.9,"noise":0.05,"threshold":0.78}',
      );
      expect(await VoiceTrainingProfile.storedThreshold(), kDefaultWakeThreshold);
    });
  });

  group('training phrases and voice-above-noise check', () {
    test('there are five short lines, each starting with Nexus', () {
      expect(kVoiceTrainingPhrases.length, kVoiceTrainingSamples);
      for (final String line in kVoiceTrainingPhrases) {
        expect(line.toLowerCase().startsWith('nexus'), isTrue, reason: line);
        expect(line.length, lessThan(32), reason: line);
      }
      // Real commands or questions, not just the wake word.
      expect(kVoiceTrainingPhrases, contains('Nexus, scroll down'));
      expect(kVoiceTrainingPhrases, contains('Nexus, what time is it'));
      expect(kVoiceTrainingPhrases.any((String l) => l.contains('open')), isTrue);
    });

    test('silence and room noise are not a voice', () {
      final Int16List silent = Int16List(48000);
      expect(pcmRms(silent), 0);
      expect(trainingSampleHasVoice(audio: silent, noiseRms: 0), isFalse);
      // Quiet room hum at RMS 40 is not a voice either.
      final Int16List hum = Int16List(16000);
      for (int i = 0; i < hum.length; i++) {
        hum[i] = (40 * math.sin(2 * math.pi * 120 * i / 16000)).round();
      }
      expect(trainingSampleHasVoice(audio: hum, noiseRms: 50), isFalse);
    });

    test('a spoken line clearly above the room noise counts', () {
      final Int16List speech = Int16List(48000);
      // 1.5 s of a 300 Hz voice-like tone at amplitude 3000, noise floor 40.
      for (int i = 12000; i < 36000; i++) {
        speech[i] = (3000 * math.sin(2 * math.pi * 300 * i / 16000)).round();
      }
      expect(pcmRms(speech), greaterThan(0));
      expect(trainingSampleHasVoice(audio: speech, noiseRms: 40), isTrue);
      // But not when the room is nearly as loud as the speech.
      expect(trainingSampleHasVoice(audio: speech, noiseRms: 2000), isFalse);
    });

    test('the recognizer must hear at least half of the line', () {
      const String line = 'Nexus, what time is it';
      expect(lineMatchesTranscript(line, 'Nexus what time is it'), isTrue);
      expect(lineMatchesTranscript(line, 'what time is it'), isTrue);
      expect(lineMatchesTranscript(line, 'Nexus time it'), isTrue);
      expect(lineMatchesTranscript(line, 'Nexus'), isFalse);
      expect(lineMatchesTranscript(line, 'what time'), isFalse);
      expect(lineMatchesTranscript(line, 'hello there'), isFalse);
      expect(lineMatchesTranscript(line, ''), isFalse);
      expect(lineMatchesTranscript(line, null), isFalse);
      expect(lineWordMatchCount(line, 'nexus what time is it'), 5);
      expect(lineWordMatchCount(line, 'what time is it'), 4);
    });
  });
}
