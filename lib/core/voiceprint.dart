// The voice check: "is this really TV?"
//
// The wake word model only finds the word "Nexus"; it does not know who said
// it. This file adds a speaker check on the phone:
//
// * Model: TitaNet-S (NVIDIA NeMo small speaker model), the variant tuned for
//   short speech, converted to ONNX. File assets/voice/titanet_s_tuned.onnx,
//   23.8 MB, Apache-2.0. It takes mono 16 kHz audio and returns 192 numbers
//   (a voice embedding). It runs fully on the phone with the ONNX Runtime the
//   wake word already uses. No cloud, no key, no network.
// * During training, each of the 5 "Nexus" samples is turned into a 192-number
//   vector. Each sample is also mixed with the room noise measured at the
//   start of training (10 dB signal-to-noise) and turned into a second vector,
//   so the voiceprint learns what the owner sounds like in a normal room, not
//   only in perfect silence. All vectors are averaged and L2-normalized into
//   one voiceprint. Only that voiceprint is saved (SharedPreferences); the
//   audio is not kept.
// * After a wake word, the same short utterance is turned into a vector and
//   compared with the saved voiceprint by cosine similarity. At or above
//   [kVoiceprintThreshold] the command is accepted; below it the wake is
//   refused: nothing is opened and nothing is sent.
// * With no saved voiceprint the check is skipped and Nexus behaves as before.
// * The end of training shows a match score from 0 to 100: how closely the 5
//   recorded lines agree with the saved voiceprint.
//
// The bar is 0.47. Measured with the bundled model on 5 synthetic owners and
// 11 other synthetic voices (clean, room noise at 10 dB, speed and pitch
// variants): owner scores with room noise were 0.62 to 0.85 and other voices
// were at most 0.39. 0.47 sits between the worst other voice and the worst
// owner case (pitch down 2 semitones, 0.51) with a clear gap on both sides.
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:open_wake_word/open_wake_word.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'secret_store.dart';

/// Asset path of the on-device speaker model (TitaNet-S tuned, ONNX, 23.8 MB).
const String kVoiceprintModelAsset = 'assets/voice/titanet_s_tuned.onnx';

/// The model name the UI and logs use.
const String kVoiceprintModelName = 'TitaNet-S (short-speech tuned)';

/// Size of the saved voiceprint: one 192-number vector.
const int kVoiceprintDimensions = 192;

/// Smallest cosine similarity between the saved voiceprint and a new utterance
/// that still counts as the trained speaker.
const double kVoiceprintThreshold = 0.47;

/// Signal-to-noise ratio used to make a noisy copy of each training line from
/// the measured room noise. 10 dB is a normal room with some background sound.
const double kVoiceprintTrainingNoiseSnrDb = 10.0;

/// Match score (0 to 100) at or above which training shows "Good".
const int kVoiceprintGoodScore = 80;

/// Match score (0 to 100) at or above which training shows "Fair".
const int kVoiceprintFairScore = 65;

/// Simple word for a training match [score] from 0 to 100.
String voiceMatchBand(int score) {
  if (score >= kVoiceprintGoodScore) return 'Good';
  if (score >= kVoiceprintFairScore) return 'Fair';
  return 'Weak';
}

/// Match score from 0 to 100: mean cosine similarity between [profile] and the
/// training [samples], times 100. Shows TV how well the 5 lines agree with the
/// saved voiceprint. 0 when there is nothing usable.
double voiceprintMatchScore(List<double> profile, List<List<double>> samples) {
  if (profile.isEmpty || samples.isEmpty) return 0;
  double sum = 0;
  int used = 0;
  for (final List<double> sample in samples) {
    if (sample.length != profile.length) continue;
    sum += cosineSimilarity(profile, sample);
    used++;
  }
  if (used == 0) return 0;
  final double score = (sum / used) * 100.0;
  if (!score.isFinite) return 0;
  return score.clamp(0.0, 100.0).toDouble();
}

/// The sample range the speaker model accepts (0.25 s to 10 s at 16 kHz).
const int kVoiceprintMinSamples = 4000;
const int kVoiceprintMaxSamples = 160000;

/// Longest window given to the speaker model for one utterance (3 s).
const int kVoiceprintWindowSamples = 48000;

/// Mean of [embeddings] (skipping any with a different length), then
/// L2-normalized so cosine similarity is a plain dot product. Returns an empty
/// list when there is nothing usable.
List<double> averageVoiceprints(List<List<double>> embeddings) {
  if (embeddings.isEmpty) return const <double>[];
  final int dim = embeddings.first.length;
  if (dim == 0) return const <double>[];
  final List<double> mean = List<double>.filled(dim, 0);
  int used = 0;
  for (final List<double> e in embeddings) {
    if (e.length != dim) continue;
    bool finite = true;
    for (final double v in e) {
      if (!v.isFinite) {
        finite = false;
        break;
      }
    }
    if (!finite) continue;
    for (int i = 0; i < dim; i++) {
      mean[i] += e[i];
    }
    used++;
  }
  if (used == 0) return const <double>[];
  double normSq = 0;
  for (int i = 0; i < dim; i++) {
    mean[i] /= used;
    normSq += mean[i] * mean[i];
  }
  if (normSq <= 0 || !normSq.isFinite) return const <double>[];
  final double norm = math.sqrt(normSq);
  return List<double>.unmodifiable(
    mean.map((double v) => v / norm).toList(growable: false),
  );
}

/// Cosine similarity of two equal-length vectors, from -1 to 1. Returns 0 for
/// empty, mismatched or zero vectors.
double cosineSimilarity(List<double> a, List<double> b) {
  if (a.isEmpty || a.length != b.length) return 0;
  double dot = 0;
  double normA = 0;
  double normB = 0;
  for (int i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    normA += a[i] * a[i];
    normB += b[i] * b[i];
  }
  if (normA <= 0 || normB <= 0) return 0;
  final double sim = dot / (math.sqrt(normA) * math.sqrt(normB));
  if (sim.isNaN) return 0;
  return sim.clamp(-1.0, 1.0).toDouble();
}

/// What the voice check decided for one wake.
enum VoiceVerdict {
  /// No voiceprint is saved: the check is skipped (Nexus behaves as today).
  noVoiceprint,

  /// The utterance matched the saved voiceprint.
  accept,

  /// The utterance did not match (or could not be checked): do not obey it.
  reject,
}

class VoiceCheckResult {
  const VoiceCheckResult(this.verdict, this.similarity);

  final VoiceVerdict verdict;

  /// Cosine similarity, or null when the check did not run.
  final double? similarity;
}

/// Decides whether [query] (a new utterance's vector) matches [enrolled] (the
/// saved voiceprint). With no voiceprint the verdict is
/// [VoiceVerdict.noVoiceprint] so the caller behaves exactly as before.
VoiceCheckResult checkVoice({
  List<double>? enrolled,
  List<double>? query,
  double threshold = kVoiceprintThreshold,
}) {
  if (enrolled == null || enrolled.isEmpty) {
    return const VoiceCheckResult(VoiceVerdict.noVoiceprint, null);
  }
  if (query == null || query.isEmpty || query.length != enrolled.length) {
    return const VoiceCheckResult(VoiceVerdict.reject, null);
  }
  for (final double v in query) {
    if (!v.isFinite) return const VoiceCheckResult(VoiceVerdict.reject, null);
  }
  final double similarity = cosineSimilarity(enrolled, query);
  return VoiceCheckResult(
    similarity >= threshold ? VoiceVerdict.accept : VoiceVerdict.reject,
    similarity,
  );
}

/// The saved voiceprint: one L2-normalized 192-number vector on the phone.
/// Replaced when TV trains again; never contains audio.
class Voiceprint {
  const Voiceprint({required this.embedding});

  final List<double> embedding;

  static const String storeKey = 'nexus.voice.voiceprint';

  /// Format version. Saves from the old auto-run training (builds 177/178)
  /// have no version: they were built while the flow ran through its steps on
  /// a timer, so some were made from silence or room noise and refused the
  /// owner's own voice (similarity about 0). Those are read as "no voiceprint"
  /// so the wake word works without a bad check until the user retrains.
  /// Version 3 adds the room-noise copy of each training line (10 dB) to the
  /// averaged voiceprint. Version 2 profiles were built from clean lines only
  /// and accept noisy speech poorly, so they are ignored; TV retrains once
  /// from Settings to turn the voice check back on.
  static const int formatVersion = 3;

  Map<String, Object?> toJson() => <String, Object?>{
    'version': formatVersion,
    'model': kVoiceprintModelName,
    'dim': embedding.length,
    'embedding': embedding,
  };

  static Voiceprint? fromJson(Object? raw) {
    if (raw is! Map) return null;
    if (raw['version'] != formatVersion) return null;
    final Object? list = raw['embedding'];
    if (list is! List || list.length != kVoiceprintDimensions) return null;
    final List<double> values = <double>[];
    for (final Object? item in list) {
      if (item is! num || !item.toDouble().isFinite) return null;
      values.add(item.toDouble());
    }
    double normSq = 0;
    for (final double v in values) {
      normSq += v * v;
    }
    if (normSq <= 0) return null;
    return Voiceprint(embedding: List<double>.unmodifiable(values));
  }

  static Voiceprint? _decode(String raw, {required bool logOld}) {
    try {
      final Object? decoded = jsonDecode(raw);
      final Voiceprint? saved = fromJson(decoded);
      if (saved == null &&
          logOld &&
          decoded is Map &&
          decoded['version'] != formatVersion) {
        debugPrint(
          'NEXUS voice: old-style voiceprint ignored — retrain to turn the '
          'voice check back on',
        );
      }
      return saved;
    } on FormatException {
      return null;
    }
  }

  /// The saved voiceprint, or null when this phone has none. Never throws.
  ///
  /// The Keystore-backed copy is authoritative. A plain SharedPreferences
  /// copy from an older build is moved once, read back, and then deleted.
  static Future<Voiceprint?> load() async {
    try {
      final SecretStore secure = SecureSecrets.store;
      final String? savedRaw = await secure.read(SecureSecrets.keyVoiceprint);
      if (savedRaw != null && savedRaw.isNotEmpty) {
        final Voiceprint? saved = _decode(savedRaw, logOld: true);
        // A restored old backup can bring the plain copy back even when the
        // secure copy is already present. Always scrub it on every launch.
        await _removeLegacyPlain();
        return saved;
      }
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final String? legacy = prefs.getString(storeKey);
      if (legacy == null || legacy.isEmpty) return null;
      final Voiceprint? migrated = _decode(legacy, logOld: true);
      if (migrated == null) {
        await prefs.remove(storeKey);
        return null;
      }
      try {
        await SecureSecrets.writeVerified(SecureSecrets.keyVoiceprint, legacy);
        await prefs.remove(storeKey);
        return migrated;
      } catch (_) {
        // Never leave the old plain voiceprint behind on a secure-store
        // failure; fail cleanly as "no voiceprint".
        await prefs.remove(storeKey);
        return null;
      }
    } catch (_) {
      await _removeLegacyPlain();
      return null;
    }
  }

  static Future<void> _removeLegacyPlain() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      if (prefs.containsKey(storeKey)) await prefs.remove(storeKey);
    } catch (_) {}
  }

  /// Saves this voiceprint, replacing any earlier one, in secure storage only.
  static Future<void> save(Voiceprint voiceprint) async {
    final String raw = jsonEncode(voiceprint.toJson());
    await SecureSecrets.writeVerified(SecureSecrets.keyVoiceprint, raw);
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      if (prefs.containsKey(storeKey)) await prefs.remove(storeKey);
    } catch (_) {}
  }

  static Future<void> clear() async {
    try {
      await SecureSecrets.store.delete(SecureSecrets.keyVoiceprint);
    } catch (_) {}
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      if (prefs.containsKey(storeKey)) await prefs.remove(storeKey);
    } catch (_) {}
  }
}

/// The one-time "Teach Nexus your voice" prompt on the Home screen.
///
/// Shown once: when the app has never asked before and no voiceprint is saved.
/// "Not now", entering the training flow, or an existing voiceprint all write
/// the same flag, so the prompt never returns on its own. Training later from
/// Settings still works exactly as before — the flag only controls the prompt.
abstract final class VoicePrompt {
  /// Stable: a build that renames it would ask every existing user again.
  static const String key = 'nexus.voice.first_prompt_seen';

  /// True when the prompt has been answered (or cannot be read).
  static Future<bool> isDone() async {
    try {
      return (await SharedPreferences.getInstance()).getBool(key) ?? false;
    } on Object catch (error) {
      debugPrint('NEXUS voice: could not read prompt flag (${error.runtimeType})');
      return true;
    }
  }

  /// Records that the prompt is finished, however it was answered.
  static Future<void> complete() async {
    try {
      await (await SharedPreferences.getInstance()).setBool(key, true);
    } on Object catch (error) {
      debugPrint('NEXUS voice: could not save prompt flag (${error.runtimeType})');
    }
  }

  /// True when the Home screen should show the prompt: not answered yet and no
  /// voiceprint saved. A saved voiceprint also finishes the prompt for good.
  static Future<bool> shouldShow() async {
    if (await isDone()) return false;
    if (await Voiceprint.load() != null) {
      await complete();
      return false;
    }
    return true;
  }
}

/// Mixes [speech] with [noise] at [snrDb] (speech RMS over noise RMS) and
/// returns 16-bit PCM, or null when either has no usable signal. Used during
/// training to make a noisy copy of each line from the measured room noise.
/// The noise repeats if it is shorter than the speech, starting [offsetSamples]
/// into the noise buffer so two lines do not get the same noise pattern. Pure
/// and testable.
Int16List? mixVoiceNoise(
  Int16List speech,
  Int16List noise, {
  double snrDb = kVoiceprintTrainingNoiseSnrDb,
  int offsetSamples = 0,
}) {
  if (speech.isEmpty || noise.isEmpty) return null;
  double speechSum = 0;
  for (int i = 0; i < speech.length; i++) {
    final double s = speech[i].toDouble();
    speechSum += s * s;
  }
  double noiseSum = 0;
  for (int i = 0; i < noise.length; i++) {
    final double n = noise[i].toDouble();
    noiseSum += n * n;
  }
  final double speechRms = math.sqrt(speechSum / speech.length);
  final double noiseRms = math.sqrt(noiseSum / noise.length);
  if (speechRms < 1.0 || noiseRms < 1.0) return null;
  final double scale =
      (speechRms / (math.pow(10.0, snrDb / 20.0) * noiseRms)).toDouble();
  final Int16List out = Int16List(speech.length);
  for (int i = 0; i < speech.length; i++) {
    final int at = (i + offsetSamples) % noise.length;
    final double mixed = speech[i] + noise[at] * scale;
    out[i] = mixed.round().clamp(-32768, 32767).toInt();
  }
  return out;
}

/// Turns 16 kHz mono PCM into the float input for the speaker model: trims
/// quiet audio around the speech, keeps at most [maxSamples], and returns
/// null when there is no usable speech. Pure and testable.
Float32List? pcmToVoiceprintInput(
  Int16List pcm, {
  int maxSamples = kVoiceprintWindowSamples,
}) {
  if (pcm.isEmpty) return null;
  const int frame = 320; // 20 ms at 16 kHz
  final int frames = pcm.length ~/ frame;
  if (frames == 0) return null;

  // Energy of each 20 ms frame; the loudest frame is the speech peak.
  final Float64List energy = Float64List(frames);
  double peak = 0;
  for (int f = 0; f < frames; f++) {
    double sum = 0;
    final int base = f * frame;
    for (int i = 0; i < frame; i++) {
      final double s = pcm[base + i].toDouble();
      sum += s * s;
    }
    final double e = sum / frame;
    energy[f] = e;
    if (e > peak) peak = e;
  }
  if (peak <= 0) return null;

  // Keep frames within about 13 dB of the peak; quieter frames are room noise.
  final double gate = math.max(peak * 0.05, 4.0);
  int first = -1;
  int last = -1;
  for (int f = 0; f < frames; f++) {
    if (energy[f] >= gate) {
      if (first < 0) first = f;
      last = f;
    }
  }
  if (first < 0) return null;

  // 100 ms of margin on each side keeps the start and end of the word.
  int start = math.max(0, first * frame - 1600);
  int end = math.min(pcm.length, (last + 1) * frame + 1600);
  final int limit = maxSamples.clamp(
    kVoiceprintMinSamples,
    kVoiceprintMaxSamples,
  );
  if (end - start > limit) {
    // Keep the window around the loudest frame.
    int centre = 0;
    for (int f = 1; f < frames; f++) {
      if (energy[f] > energy[centre]) centre = f;
    }
    start = centre * frame - limit ~/ 2;
    start = start.clamp(0, math.max(0, pcm.length - limit));
    end = math.min(pcm.length, start + limit);
  }
  if (end - start < kVoiceprintMinSamples) {
    // Too short for the model: widen around it.
    final int missing = kVoiceprintMinSamples - (end - start);
    start = math.max(0, start - missing ~/ 2);
    end = math.min(pcm.length, start + kVoiceprintMinSamples);
    if (end - start < kVoiceprintMinSamples) {
      start = math.max(0, end - kVoiceprintMinSamples);
      end = math.min(pcm.length, start + kVoiceprintMinSamples);
    }
  }
  if (end - start < kVoiceprintMinSamples) return null;

  final Float32List out = Float32List(end - start);
  for (int i = 0; i < out.length; i++) {
    out[i] = pcm[start + i] / 32768.0;
  }
  return out;
}

/// Runs the on-device speaker model. The model is loaded once per app run.
class SpeakerModel {
  SpeakerModel._();

  static bool _ready = false;
  static int _lastError = 0;

  static bool get isReady => _ready;
  static int get lastError => _lastError;

  /// Test seam: states that the model is (or is not) ready without loading
  /// the ONNX asset. The app never sets it.
  @visibleForTesting
  static bool? debugReadyOverride;

  /// Test seam: replaces the on-device speaker model with a fake embedder.
  /// The app never sets it.
  @visibleForTesting
  static Float32List? Function(Int16List pcm)? debugEmbedOverride;

  /// Loads the speaker model from its asset. Safe to call more than once.
  static Future<bool> ensureReady() async {
    final bool? forced = debugReadyOverride;
    if (forced != null) {
      _ready = forced;
      return forced;
    }
    if (_ready) return true;
    final int result = await OpenWakeWord.initSpeaker(kVoiceprintModelAsset);
    _lastError = result;
    _ready =
        result == 0 && OpenWakeWord.speakerDimension == kVoiceprintDimensions;
    debugPrint(
      'NEXUS voice: model ${_ready ? 'ready' : 'failed ($result)'}',
    );
    return _ready;
  }

  /// One normalized 192-number embedding for [pcm] (16 kHz mono), or null when
  /// the model is not ready or the audio has no usable speech.
  static Float32List? embed(Int16List pcm) {
    final Float32List? Function(Int16List)? fake = debugEmbedOverride;
    if (fake != null) return fake(pcm);
    if (!_ready) return null;
    final Float32List? input = pcmToVoiceprintInput(pcm);
    if (input == null) return null;
    try {
      final Float32List? raw = OpenWakeWord.speakerEmbedding(input);
      if (raw == null || raw.length != kVoiceprintDimensions) return null;
      return _normalize(raw);
    } catch (_) {
      return null;
    }
  }

  static Float32List? _normalize(Float32List v) {
    double normSq = 0;
    for (final double x in v) {
      if (!x.isFinite) return null;
      normSq += x * x;
    }
    if (normSq <= 0) return null;
    final double norm = math.sqrt(normSq);
    final Float32List out = Float32List(v.length);
    for (int i = 0; i < v.length; i++) {
      out[i] = v[i] / norm;
    }
    return out;
  }
}
