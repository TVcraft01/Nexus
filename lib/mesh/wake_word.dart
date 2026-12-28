import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter/services.dart' show EventChannel, MethodChannel;
import 'package:open_wake_word/open_wake_word.dart';

import '../core/device_capabilities.dart' show DeviceCapabilities;
import '../core/voice_training.dart';
import '../core/voiceprint.dart';

/// The wake word ("Nexus", trained locally with openWakeWord).
///
/// Fully offline: audio is captured on the phone, scored on the phone by the
/// openWakeWord ONNX engine, and discarded chunk by chunk. Nothing is
/// recorded, uploaded, or kept — a detection is the only thing that ever
/// leaves this controller, as a callback.
///
/// Asset layout: [melAsset], [embAsset], and [keywordAsset] name Flutter
/// assets declared in pubspec.yaml.
class WakeWordModels {
  static const melAsset = 'assets/wake/melspectrogram.onnx';
  static const embAsset = 'assets/wake/embedding_model.onnx';

  /// Trained openWakeWord model for the word "Nexus".
  static const keywordAsset = 'assets/wake/nexus.onnx';

  /// What the Settings row names and the logs print.
  static const keywordSpoken = 'Nexus';
}

/// The inference engine behind [WakeWordController], extracted so tests can
/// drive detection without a microphone, ONNX runtime, or platform channel.
abstract class WakeWordEngine {
  Future<bool> init();
  void processAudio(Int16List chunk);
  bool get isActivated;
  void destroy();
}

/// The real on-device openWakeWord engine (FFI + ONNX Runtime).
class OpenWakeWordEngine implements WakeWordEngine {
  @override
  Future<bool> init() => OpenWakeWord.init(
    melModelAssetPath: WakeWordModels.melAsset,
    embModelAssetPath: WakeWordModels.embAsset,
    wwModelAssetPaths: [WakeWordModels.keywordAsset],
  );

  @override
  void processAudio(Int16List chunk) => OpenWakeWord.processAudio(chunk);

  @override
  bool get isActivated => OpenWakeWord.isActivated();

  /// The peak score of the chunk that crossed the threshold, for the
  /// detection log.
  double probability() => OpenWakeWord.getProbability();

  /// Sets the probability that triggers a detection.
  void setThreshold(double threshold) => OpenWakeWord.setThreshold(threshold);

  @override
  void destroy() => OpenWakeWord.destroy();
}

/// Platform side of the wake word: the Kotlin AudioRecord loop. The same
/// channel name the tests mock, so toggle/start/stop are provable headlessly.
class WakeWordPlatform {
  WakeWordPlatform({MethodChannel? channel, EventChannel? audio})
    : channel = channel ?? const MethodChannel('dev.nexus.nexus/wake_word'),
      // Default StandardMethodCodec — the same codec the Kotlin
      // EventChannel uses, so PCM bytes cross unchanged.
      audio = audio ?? const EventChannel('dev.nexus.nexus/wake_word_audio');

  final MethodChannel channel;
  final EventChannel audio;

  /// The PCM chunk stream, as a method (not a field read) so tests can
  /// substitute a fake without touching a real EventChannel.
  Stream<dynamic> audioStream() => audio.receiveBroadcastStream();

  /// Starts the native audio loop (requests RECORD_AUDIO first on the
  /// platform side). Returns true when the loop is running.
  Future<bool> start() async {
    try {
      return await channel.invokeMethod<bool>('start') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> stop() async {
    try {
      await channel.invokeMethod<void>('stop');
    } catch (_) {
      // Stopping is best-effort; the loop also dies with the service.
    }
  }

  /// Best-effort: brings the app to the front so the Listening state is
  /// visible. Detection still arms the mic even when this returns false.
  Future<bool> bringToFront() async {
    try {
      return await channel.invokeMethod<bool>('bringToFront') ?? false;
    } catch (_) {
      return false;
    }
  }
}

/// Listens for the wake word and fires [onWake]; owns the 8-second silence
/// timeout that returns an unanswered wake to idle.
///
/// Lifecycle: [start] inits the engine and the native loop; audio chunks
/// arriving on the event channel are scored until [isActivated], which fires
/// [onWake] once per detection (a short cooldown suppresses re-fires while
/// the user is already talking). [beginUtteranceWindow] starts the 8-second
/// timer after arming the mic; [heardSpeech] cancels it. [stop] releases
/// everything. All native calls funnel through [WakeWordPlatform], which is
/// why the four contract tests can run with no microphone.
class WakeWordController {
  WakeWordController({
    WakeWordEngine? engine,
    WakeWordPlatform? platform,
    this.cooldown = const Duration(seconds: 6),
    this.listenWindow = const Duration(seconds: 8),
  }) : engine = engine ?? OpenWakeWordEngine(),
       platform = platform ?? WakeWordPlatform();

  final WakeWordEngine engine;
  final WakeWordPlatform platform;

  /// Re-fire guard after a detection, so one utterance wakes once.
  final Duration cooldown;

  /// How long the armed mic waits for speech before going idle silently.
  final Duration listenWindow;

  /// Fired on each detection (after cooldown) whose utterance passed the
  /// voice check (or when no voiceprint is saved). The owner arms the mic.
  void Function()? onWake;

  /// Fired when the wake word was heard but the utterance did not match the
  /// saved voiceprint. The owner shows a quiet line and does nothing else.
  void Function(double? similarity)? onVoiceRefused;

  /// Fired when the listen window expired with no speech. The owner stops.
  void Function()? onSilenceTimeout;

  bool _running = false;
  bool get running => _running;

  /// True while another app or a call owns the microphone. Chunks that still
  /// arrive are ignored until [resumeAfterMicBusy]. The Android foreground
  /// service also releases its AudioRecord, so the other app gets the mic.
  bool _paused = false;
  bool get paused => _paused;

  /// Pauses scoring when the phone reports the microphone is busy (a call or
  /// another app took audio focus). Logs the reason once.
  void pauseForMicBusy() {
    if (_paused) return;
    _paused = true;
    debugPrint('NEXUS wake: mic busy, paused');
  }

  /// Resumes scoring when audio focus comes back. Logs once.
  void resumeAfterMicBusy() {
    if (!_paused) return;
    _paused = false;
    debugPrint('NEXUS wake: mic free, resumed');
  }

  StreamSubscription<dynamic>? _audioSub;
  DateTime? _lastFire;
  DateTime? _quietUntil;
  Timer? _windowTimer;

  /// True during a voice-training session: chunks are still scored, but no
  /// wake fires until the session ends.
  bool _training = false;
  _TrainingScore? _sample;

  /// The saved voiceprint, or null when this phone has none (then the voice
  /// check is skipped and Nexus behaves as before).
  List<double>? _voiceprint;
  List<double>? get voiceprint => _voiceprint;

  /// Every wake must pass the one-use spoken liveness challenge before any
  /// command is accepted. A voiceprint adds a speaker check; it is not what
  /// turns the spoken challenge on. With no voiceprint (fresh install, old
  /// data after upgrade) the challenge still stops a played-back command.
  bool get requiresVoiceChallenge => true;

  /// The last ~3 s of audio, so the wake word's own utterance (and the start
  /// of the phrase around it) can be checked against the voiceprint. Holds
  /// 16-bit PCM only in memory.
  final List<Int16List> _recent = <Int16List>[];
  int _recentSamples = 0;
  static const int _recentLimit = 48000; // 3 s at 16 kHz

  /// The threshold in use: the saved trained value, or the default.
  double _threshold = kDefaultWakeThreshold;
  double get threshold => _threshold;

  /// Ignores detections for [window], so the tail of the phrase that just
  /// woke the phone (or the answer to it) cannot wake it a second time.
  void suppress(Duration window) {
    _quietUntil = DateTime.now().add(window);
  }

  /// Starts detection: engine init, then the native audio loop. False when
  /// either half refused (permission denied, no mic, engine failed).
  Future<bool> start() async {
    if (_running) return true;
    final ready = await engine.init();
    if (!ready) {
      debugPrint('NEXUS wake: engine init failed');
      return false;
    }
    await applyStoredThreshold();
    await reloadVoiceprint();
    // Listen before starting the native loop: the Kotlin side only opens the
    // microphone once the EventChannel sink exists, so it refuses a start
    // that arrives before Dart subscribes.
    _audioSub = platform.audioStream().listen(_onAudio, onError: (_) {});
    final loop = await platform.start();
    if (!loop) {
      await _audioSub?.cancel();
      _audioSub = null;
      engine.destroy();
      debugPrint('NEXUS wake: native audio loop refused');
      return false;
    }
    _running = true;
    _paused = false;
    debugPrint('NEXUS wake: listening for "${WakeWordModels.keywordSpoken}"');
    return true;
  }

  /// Reads the saved voice-training threshold and gives it to the engine.
  /// With no training this is [kDefaultWakeThreshold].
  Future<void> applyStoredThreshold() async {
    final double next = await VoiceTrainingProfile.storedThreshold();
    _threshold = next;
    final WakeWordEngine scorer = engine;
    if (scorer is OpenWakeWordEngine) {
      scorer.setThreshold(next);
      debugPrint(
        'NEXUS wake: threshold ${next.toStringAsFixed(2)}'
        '${next == kDefaultWakeThreshold ? ' (default)' : ' (trained)'}',
      );
    }
  }

  /// Re-reads the saved voiceprint. When one exists, the speaker model is
  /// loaded so a wake can be checked. If the model cannot load, the wake is
  /// refused (fail closed) and the failure is logged; the saved voiceprint
  /// stays on the phone for the next start.
  Future<void> reloadVoiceprint() async {
    final Voiceprint? saved = await Voiceprint.load();
    if (saved == null || saved.embedding.length != kVoiceprintDimensions) {
      _voiceprint = null;
      debugPrint('NEXUS voice: no voiceprint saved (wake only)');
      return;
    }
    final bool ready = await SpeakerModel.ensureReady();
    if (!ready) {
      // Fail closed: a saved voiceprint without a working speaker model must
      // never silently become "no voiceprint, accept anyone". Keep the
      // enrolled vector so checkVoice rejects when embed() returns null.
      _voiceprint = saved.embedding;
      debugPrint(
        'NEXUS voice: speaker model unavailable — wakes refused until it loads',
      );
      return;
    }
    _voiceprint = saved.embedding;
    debugPrint(
      'NEXUS voice: voiceprint ready (${saved.embedding.length} numbers, '
      'bar ${kVoiceprintThreshold.toStringAsFixed(2)})',
    );
  }

  /// Starts a voice-training session: chunks are scored for the samples, but
  /// none of them may fire a wake.
  void beginTrainingSession() {
    _training = true;
    _sample = null;
  }

  /// Ends the session: stale activations are drained and a short cooldown
  /// keeps the room from waking the phone straight away.
  void endTrainingSession() {
    _training = false;
    _sample = null;
    engine.isActivated; // drain a latch set while training
    _lastFire = DateTime.now();
  }

  /// One training sample: the highest score the model gives during [window],
  /// plus the audio heard in that window (in memory only, for the voiceprint).
  /// Returns a zero score and empty audio when the loop is not running.
  Future<TrainingSample> captureTrainingSample(Duration window) async {
    if (!_running) return TrainingSample(score: 0, audio: Int16List(0));
    // Start from zero: drop any peak left over from the gap before the prompt.
    _readProbability();
    final _TrainingScore cap = _TrainingScore();
    _sample = cap;
    await Future<void>.delayed(window);
    if (identical(_sample, cap)) _sample = null;
    // Clear any peak left over so the next prompt starts from zero.
    _readProbability();
    return TrainingSample(score: cap.max, audio: _joinChunks(cap.chunks));
  }

  /// One spoken training line, kept open until the user really stops.
  ///
  /// Recording starts at once (after the tap on Record) and ends when:
  /// * speech has been heard (a chunk clearly above [noiseRms]),
  /// * at least [minDuration] has passed, and
  /// * [silence] of quiet has followed the last speech,
  /// or when [maxDuration] is reached, whichever comes first. A fixed window
  /// would cut a slow sentence off mid-line; this waits for the pause instead.
  /// [onLevel] receives the loudest frame RMS of each chunk for the live bar.
  /// Returns empty audio when the loop is not running.
  Future<TrainingSample> captureTrainingUtterance({
    required double noiseRms,
    Duration minDuration = const Duration(seconds: 1),
    Duration maxDuration = const Duration(seconds: 8),
    Duration silence = const Duration(milliseconds: 800),
    void Function(double rms, bool voice)? onLevel,
  }) async {
    if (!_running) return TrainingSample(score: 0, audio: Int16List(0));
    _readProbability();
    final _TrainingScore cap = _TrainingScore();
    cap.noiseRms = noiseRms;
    cap.onLevel = onLevel;
    _sample = cap;
    while (identical(_sample, cap)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (!identical(_sample, cap)) break;
      final Duration total = _samplesDuration(cap.samples);
      if (cap.voice && total >= minDuration) {
        final Duration quiet = total - _samplesDuration(cap.lastVoiceSample);
        if (quiet >= silence) break;
      }
      if (total >= maxDuration) break;
    }
    if (identical(_sample, cap)) _sample = null;
    _readProbability();
    return TrainingSample(score: cap.max, audio: _joinChunks(cap.chunks));
  }

  /// Audio length of [samples] 16-bit mono samples at 16 kHz.
  static Duration _samplesDuration(int samples) =>
      Duration(microseconds: samples * 1000000 ~/ 16000);

  static Int16List _joinChunks(List<Int16List> chunks) {
    int total = 0;
    for (final Int16List c in chunks) {
      total += c.length;
    }
    final Int16List out = Int16List(total);
    int at = 0;
    for (final Int16List c in chunks) {
      out.setAll(at, c);
      at += c.length;
    }
    return out;
  }

  /// The last ~2 s of audio as one PCM buffer, oldest first.
  Int16List _recentAudio() {
    if (_recent.isEmpty) return Int16List(0);
    return _joinChunks(_recent);
  }

  /// The voice check for one wake. With no saved voiceprint it does not run.
  VoiceCheckResult _checkVoice() {
    final List<double>? enrolled = _voiceprint;
    if (enrolled == null || enrolled.isEmpty) {
      return const VoiceCheckResult(VoiceVerdict.noVoiceprint, null);
    }
    final Float32List? query = voiceEmbedderForTest != null
        ? voiceEmbedderForTest!(_recentAudio())
        : SpeakerModel.embed(_recentAudio());
    return checkVoice(enrolled: enrolled, query: query);
  }

  /// Test seam: replaces the on-device speaker model in tests.
  @visibleForTesting
  Float32List? Function(Int16List pcm)? voiceEmbedderForTest;

  /// Test seam: sets the voiceprint without SharedPreferences.
  @visibleForTesting
  void setVoiceprintForTest(List<double>? embedding) {
    _voiceprint = embedding;
  }

  double _readProbability() {
    final WakeWordEngine scorer = engine;
    return scorer is OpenWakeWordEngine ? scorer.probability() : 0;
  }

  /// Stops the loop and releases the engine. Safe to call when idle.
  Future<void> stop() async {
    _windowTimer?.cancel();
    _windowTimer = null;
    _training = false;
    _sample = null;
    _paused = false;
    _recent.clear();
    _recentSamples = 0;
    final sub = _audioSub;
    _audioSub = null;
    if (_running) {
      // Flip the flag before releasing the loop so any late chunk is ignored.
      _running = false;
      await platform.stop();
      engine.destroy();
      debugPrint('NEXUS wake: stopped');
    }
    unawaited(sub?.cancel());
  }

  void _onAudio(dynamic event) {
    if (!_running || _paused || event is! Uint8List || event.isEmpty) return;
    final bytes = event;
    final chunk = Int16List(bytes.length ~/ 2);
    final data = ByteData.sublistView(bytes);
    for (var i = 0; i < chunk.length; i++) {
      chunk[i] = data.getInt16(i * 2, Endian.little);
    }
    engine.processAudio(chunk);
    if (_training) {
      final _TrainingScore? cap = _sample;
      if (cap != null) {
        cap.chunks.add(chunk);
        cap.samples += chunk.length;
        final double p = _readProbability();
        if (p > cap.max) cap.max = p;
        final double rms = chunk.length >= 320
            ? pcmPeakFrameRms(chunk)
            : pcmRms(chunk);
        final bool voice = trainingSampleHasVoice(
          audio: chunk,
          noiseRms: cap.noiseRms,
        );
        if (voice) {
          cap.voice = true;
          cap.lastVoiceSample = cap.samples;
        }
        cap.onLevel?.call(rms, voice);
      }
      return;
    }
    // Keep the last ~2 s so the utterance that says "Nexus" can be checked
    // against the saved voiceprint when it fires.
    _recent.add(chunk);
    _recentSamples += chunk.length;
    while (_recentSamples > _recentLimit && _recent.isNotEmpty) {
      _recentSamples -= _recent.first.length;
      _recent.removeAt(0);
    }
    if (!engine.isActivated) return;
    final now = DateTime.now();
    if (_quietUntil != null && now.isBefore(_quietUntil!)) return;
    if (_lastFire != null && now.difference(_lastFire!) < cooldown) return;
    _lastFire = now;
    final VoiceCheckResult check = _checkVoice();
    if (check.verdict == VoiceVerdict.reject) {
      debugPrint(
        'NEXUS wake: heard "${WakeWordModels.keywordSpoken}" but voice refused',
      );
      onVoiceRefused?.call(null);
      return;
    }
    debugPrint('NEXUS wake: detected "${WakeWordModels.keywordSpoken}"');
    onWake?.call();
  }

  /// Arms the 8-second window after the mic is listening. Silence (no
  /// [heardSpeech]) fires [onSilenceTimeout] and the owner goes idle.
  void beginUtteranceWindow() {
    _windowTimer?.cancel();
    _windowTimer = Timer(listenWindow, () {
      debugPrint('NEXUS wake: silence timeout, back to idle');
      onSilenceTimeout?.call();
    });
  }

  /// Speech arrived: the window served its purpose.
  void heardSpeech() {
    _windowTimer?.cancel();
    _windowTimer = null;
  }

  @visibleForTesting
  void fireWakeForTest() => onWake?.call();
}

/// One sample's peak score while training listens.
class _TrainingScore {
  double max = 0;
  final List<Int16List> chunks = <Int16List>[];

  /// Total samples captured so far (16 kHz mono).
  int samples = 0;

  /// Room level used to decide whether a chunk holds a voice.
  double noiseRms = 0;

  /// True once a chunk clearly above the room noise arrived.
  bool voice = false;

  /// Value of [samples] when the last voice chunk arrived.
  int lastVoiceSample = 0;

  /// Live level callback for the training screen.
  void Function(double rms, bool voice)? onLevel;
}

/// One training sample: its peak wake score and the audio heard in the window.
/// The audio lives only in memory and is dropped after the voiceprint is built.
class TrainingSample {
  const TrainingSample({required this.score, required this.audio});
  final double score;
  final Int16List audio;
}

/// App-wide access to the one wake-word controller. Settings (which owns the
/// toggle but not the assistant) and the assistant (which owns the mic
/// callbacks) meet here instead of threading an instance through widgets.
/// [ensure] and [WakeWordController.start] are both idempotent, so the
/// toggle and the assistant's own startup can each call without coordinating.
class WakeWord {
  static WakeWordController? _current;

  static WakeWordController ensure() => _current ??= WakeWordController();

  /// The controller, if one has been built. Never builds one — for callers
  /// that only speak to a loop that is already running (unbinding the
  /// callbacks at dispose, reporting that speech arrived).
  static WakeWordController? get current => _current;

  /// Starts detection — but only on a build that can actually listen.
  ///
  /// The wake word is openWakeWord over ONNX Runtime, wired up for Android
  /// only ([DeviceCapabilities.supportsWakeWord]). Everywhere else this
  /// returns false *before* [ensure]: no controller, no engine init, no native
  /// audio loop, no microphone. That ordering is the whole point. A stored
  /// `wakeWord: true` can arrive on a phone that never had the feature (the
  /// setting syncs between devices), and a controller built first would have
  /// loaded the ONNX engine before the missing platform channel was ever
  /// reached — "it failed later" is not the same as "it never started".
  /// Whether this build can listen at all on this device — the same answer
  /// [startIfSupported] gates on, exposed so a boot path can skip building the
  /// controller without importing the capability object itself.
  static bool get supported => DeviceCapabilities.current.supportsWakeWord;

  static Future<bool> startIfSupported() async {
    if (!supported) {
      debugPrint('NEXUS wake: no wake word on this platform, not starting');
      return false;
    }
    return ensure().start();
  }

  /// Whether a controller exists. The gate above only means something if
  /// nothing was constructed, so the tests assert this stays false.
  @visibleForTesting
  static bool get isCreated => _current != null;

  @visibleForTesting
  static void debugSetCurrent(WakeWordController? controller) {
    _current = controller;
  }

  @visibleForTesting
  static void resetForTest() {
    _current = null;
  }
}
