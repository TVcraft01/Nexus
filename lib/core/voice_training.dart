// Training Nexus to the user's voice.
//
// The user says five short lines in their own voice (each starts with "Nexus"
// and is also a real command or question). Training builds the voiceprint from
// the TitaNet embeddings of those five recordings; the wake-word model only
// scores the single word "Nexus" and is not a speech recogniser, so its scores
// on a whole line are kept in the log for reference and no longer decide
// whether training passes.
//
// The wake threshold stays at [kDefaultWakeThreshold] (0.65). Build 177 learned
// 0.78 from high scores and it made normal speech harder to catch. A threshold
// learned from whole-line scores was not reliable either. The wake model keeps
// its default until there is evidence from "Nexus" alone that a change helps.
//
// A sample counts when:
// * it has a voice clearly above the room noise,
// * it has a TitaNet embedding, and
// * the phone's speech recognizer can understand at least half the words of
//   the line (the same recognizer the commands use). A sample the recognizer
//   cannot understand is asked for again; see [lineMatchesTranscript].
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

/// The wake threshold with no voice training: the value tuned for most voices.
const double kDefaultWakeThreshold = 0.65;

/// Never train the threshold under this, whatever the samples say.
const double kMinTrainedWakeThreshold = 0.5;

/// Never train the threshold over this, so a very high score cannot make the
/// wake word deaf to small variations in how the user says it.
/// Was 0.85; build 177 saved 0.78 on TV's phone and it made normal speech
/// harder to catch, so the cap is now 0.70.
const double kMaxTrainedWakeThreshold = 0.70;

/// The five short lines the training flow asks for. Every one starts with
/// "Nexus" and is also a real command or question, so the voiceprint learns
/// how the user speaks in sentences, not one word in isolation.
const List<String> kVoiceTrainingPhrases = <String>[
  'Nexus, what time is it',
  'Nexus, scroll down',
  'Nexus, open my apps',
  'Nexus, what is the date',
  'Nexus, scroll up',
];

/// Smallest speech level that counts as a voice: the loudest 20 ms frame of a
/// sample must be at least this RMS (in 16-bit samples), about -48 dBFS.
const double kVoiceSampleFloorRms = 120.0;

/// RMS of [pcm] in 16-bit sample units; 0 for empty audio.
double pcmRms(Int16List pcm) {
  if (pcm.isEmpty) return 0;
  double sum = 0;
  for (int i = 0; i < pcm.length; i++) {
    final double s = pcm[i].toDouble();
    sum += s * s;
  }
  return math.sqrt(sum / pcm.length);
}

/// Loudest 20 ms frame RMS of [pcm]; 0 for audio shorter than one frame.
double pcmPeakFrameRms(Int16List pcm) {
  const int frame = 320; // 20 ms at 16 kHz
  double peak = 0;
  for (int start = 0; start + frame <= pcm.length; start += frame) {
    double sum = 0;
    for (int i = start; i < start + frame; i++) {
      final double s = pcm[i].toDouble();
      sum += s * s;
    }
    final double rms = math.sqrt(sum / frame);
    if (rms > peak) peak = rms;
  }
  return peak;
}

/// Whether a training sample has a real voice in it: its loudest frame must be
/// clearly above the room noise measured before the first line (3x the RMS,
/// about +10 dB) and above [kVoiceSampleFloorRms]. Silence and room sound fail
/// this, so they can never become a voiceprint.
bool trainingSampleHasVoice({
  required Int16List audio,
  required double noiseRms,
}) {
  final double floor = math.max(noiseRms * 3.0, kVoiceSampleFloorRms);
  return pcmPeakFrameRms(audio) >= floor;
}

/// How far below the lowest training sample the threshold sits.
const double kTrainedThresholdMargin = 0.12;

/// How far above the measured room noise the threshold sits.
const double kNoiseThresholdMargin = 0.10;

/// How many times the training flow asks for "Nexus".
const int kVoiceTrainingSamples = 5;

bool _validTrainingScore(Object? value) =>
    value is num && value.isFinite && value >= 0 && value <= 1;

/// Largest score list a single training result may carry. A flood of fake
/// wake scores cannot become a training result or a saved profile.
const int kMaxTrainingSamples = 64;

/// Mean of the finite scores in [scores]; 0 for no usable scores.
double trainingMean(List<double> scores) {
  double sum = 0;
  int count = 0;
  for (final double s in scores) {
    if (!s.isFinite) continue;
    sum += s;
    count++;
  }
  return count == 0 ? 0 : sum / count;
}

/// Lowest finite score in [scores]; 0 for no usable scores.
double trainingLowest(List<double> scores) {
  double? lowest;
  for (final double s in scores) {
    if (!s.isFinite) continue;
    if (lowest == null || s < lowest) lowest = s;
  }
  return lowest ?? 0;
}

/// The floor the threshold may not go under: 0.50, raised above the room noise.
double _thresholdFloor(double noise) =>
    math.max(kMinTrainedWakeThreshold, noise + kNoiseThresholdMargin);

/// The wake threshold for this voice: [kTrainedThresholdMargin] under the
/// lowest sample, kept between the floor (0.50 or the room noise plus margin)
/// and [kMaxTrainedWakeThreshold]. No samples keeps [kDefaultWakeThreshold].
double trainedWakeThreshold({required List<double> scores, double noise = 0}) {
  if (scores.isEmpty || scores.length > kMaxTrainingSamples) {
    return kDefaultWakeThreshold;
  }
  if (scores.any((double s) => !_validTrainingScore(s)) ||
      !_validTrainingScore(noise)) {
    return kDefaultWakeThreshold;
  }
  final double floor = math.min(_thresholdFloor(noise), 0.99);
  final double upper = math.max(floor, kMaxTrainedWakeThreshold);
  final double raw = trainingLowest(scores) - kTrainedThresholdMargin;
  return raw.clamp(floor, upper).toDouble();
}

/// The lowest sample score a session needs to be accepted: the threshold
/// floor plus the margin, so the saved threshold can still sit below it.
double trainingRequiredLowest({double noise = 0}) =>
    _thresholdFloor(noise) + kTrainedThresholdMargin;

/// Whether [scores] and [noise] make a useful training result: the lowest
/// sample must reach the threshold floor with the margin still under it, so
/// every sample the user gave would have woken Nexus.
bool trainingAcceptable({required List<double> scores, double noise = 0}) {
  if (scores.length < kVoiceTrainingSamples ||
      scores.length > kMaxTrainingSamples) {
    return false;
  }
  if (scores.any((double s) => !_validTrainingScore(s)) ||
      !_validTrainingScore(noise)) {
    return false;
  }
  final double floor = _thresholdFloor(noise);
  return trainingLowest(scores) - kTrainedThresholdMargin >= floor;
}

/// One saved training result. Only the scores are kept; the audio itself is
/// never written anywhere.
class VoiceTrainingProfile {
  const VoiceTrainingProfile({
    required this.samples,
    required this.mean,
    required this.lowest,
    required this.noise,
    required this.threshold,
  });

  factory VoiceTrainingProfile.fromSamples({
    required List<double> samples,
    double noise = 0,
  }) => VoiceTrainingProfile(
    samples: List<double>.unmodifiable(samples),
    mean: trainingMean(samples),
    lowest: trainingLowest(samples),
    noise: noise,
    threshold: trainedWakeThreshold(scores: samples, noise: noise),
  );

  final List<double> samples;
  final double mean;
  final double lowest;
  final double noise;
  final double threshold;

  Map<String, Object?> toJson() => <String, Object?>{
    'samples': samples,
    'mean': mean,
    'lowest': lowest,
    'noise': noise,
    'threshold': threshold,
  };

  /// True when this profile is a small, finite result from real scores.
  bool get isValid {
    if (samples.length < kVoiceTrainingSamples ||
        samples.length > kMaxTrainingSamples) {
      return false;
    }
    if (samples.any((double s) => !_validTrainingScore(s))) return false;
    return _validTrainingScore(mean) &&
        _validTrainingScore(lowest) &&
        _validTrainingScore(noise) &&
        _validTrainingScore(threshold);
  }

  static VoiceTrainingProfile? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? list = raw['samples'];
    if (list is! List ||
        list.length < kVoiceTrainingSamples ||
        list.length > kMaxTrainingSamples) {
      return null;
    }
    final List<double> samples = <double>[];
    for (final Object? value in list) {
      if (!_validTrainingScore(value)) return null;
      samples.add((value as num).toDouble());
    }
    final Object? rawMean = raw['mean'];
    final Object? rawLowest = raw['lowest'];
    final Object? rawThreshold = raw['threshold'];
    final Object? rawNoise = raw['noise'] ?? 0;
    if (!_validTrainingScore(rawMean) ||
        !_validTrainingScore(rawLowest) ||
        !_validTrainingScore(rawThreshold) ||
        !_validTrainingScore(rawNoise)) {
      return null;
    }
    return VoiceTrainingProfile(
      samples: List<double>.unmodifiable(samples),
      mean: (rawMean as num).toDouble(),
      lowest: (rawLowest as num).toDouble(),
      noise: (rawNoise as num).toDouble(),
      threshold: (rawThreshold as num).toDouble(),
    );
  }

  static const String trainedKey = 'nexus.voice.trained';
  static const String profileKey = 'nexus.voice.training';

  /// The saved training result, or null when this phone has none. Never
  /// throws: a device with no preferences answers "not trained".
  static Future<VoiceTrainingProfile?> load() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      if (!(prefs.getBool(trainedKey) ?? false)) return null;
      final String? raw = prefs.getString(profileKey);
      if (raw == null || raw.isEmpty) return null;
      return fromJson(jsonDecode(raw));
    } catch (_) {
      return null;
    }
  }

  /// Saves the result and marks this phone as trained. An invalid or flooded
  /// result is ignored and never replaces a good saved result.
  static Future<void> save(VoiceTrainingProfile profile) async {
    if (!profile.isValid) return;
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setBool(trainedKey, true);
    await prefs.setString(profileKey, jsonEncode(profile.toJson()));
  }

  /// Forgets the training: the phone goes back to the default threshold.
  static Future<void> clear() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.remove(trainedKey);
    await prefs.remove(profileKey);
  }

  /// Explicit way back to the safe defaults.
  static Future<void> resetToDefaults() => clear();

  /// The threshold the wake engine should use right now.
  ///
  /// Always [kDefaultWakeThreshold] (0.65) for now: training no longer changes
  /// the wake threshold, so an old saved value (such as build 177's 0.78)
  /// cannot keep the wake word deaf.
  static Future<double> storedThreshold() async => kDefaultWakeThreshold;
}

/// Words of a phrase or transcript: lower-case, punctuation dropped.
List<String> lineWords(String text) => text
    .toLowerCase()
    .replaceAll(RegExp(r"[^a-z0-9\s']"), ' ')
    .split(RegExp(r'\s+'))
    .where((String w) => w.isNotEmpty)
    .toList(growable: false);

/// How many different words of [expected] the recognizer heard in [heard].
int lineWordMatchCount(String expected, String? heard) {
  if (heard == null || heard.trim().isEmpty) return 0;
  final Set<String> said = lineWords(heard).toSet();
  int matched = 0;
  for (final String word in lineWords(expected).toSet()) {
    if (said.contains(word)) matched++;
  }
  return matched;
}

/// Whether the recognizer heard at least half the words of the training line.
/// A sample the recognizer could not understand is not a good speech sample.
bool lineMatchesTranscript(String expected, String? heard) {
  final int total = lineWords(expected).toSet().length;
  if (total == 0) return false;
  return lineWordMatchCount(expected, heard) * 2 >= total;
}
