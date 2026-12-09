import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter/services.dart' show EventChannel, MethodChannel;
import 'package:open_wake_word/open_wake_word.dart';

import '../core/device_capabilities.dart' show DeviceCapabilities;
import '../core/device_actions.dart' show gapAnswer;

/// The wake word ("Hey Jarvis" placeholder; a trained `nexus.onnx` later).
///
/// Fully offline: audio is captured on the phone, scored on the phone by the
/// openWakeWord ONNX engine, and discarded chunk by chunk. Nothing is
/// recorded, uploaded, or kept — a detection is the only thing that ever
/// leaves this controller, as a callback.
///
/// Asset layout: [melAsset], [embAsset], and [keywordAsset] name Flutter
/// assets declared in pubspec.yaml. Swapping the placeholder for the custom
/// model is a one-line change: point [keywordAsset] at `nexus.onnx`.
class WakeWordModels {
  static const melAsset = 'assets/wake/melspectrogram.onnx';
  static const embAsset = 'assets/wake/embedding_model.onnx';

  /// One-line swap path: replace with 'assets/wake/nexus.onnx' when the
  /// custom model is trained. Everything else stays the same.
  static const keywordAsset = 'assets/wake/hey_jarvis_v0.1.onnx';

  /// What the Settings row names while the placeholder is in use.
  static const keywordSpoken = 'Hey Jarvis';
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
///
/// Android only. The plugin's native half is not in the iOS build — the copy in
/// `third_party/open_wake_word` declares no iOS platform, because upstream's
/// iOS podspec needs the `onnxruntime-c` pod and that pod's archive URL is dead
/// (404), which stopped `pod install`. So on iOS the FFI symbols this class
/// looks up do not exist, and [UnsupportedWakeWordEngine] is the engine that
/// gets built instead.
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

  @override
  void destroy() => OpenWakeWord.destroy();
}

/// The engine on a platform that has none: no FFI, no ONNX, no microphone.
///
/// This is the second line of defence. [WakeWord.startIfSupported] refuses
/// before a controller is built, so the app never gets here; a controller built
/// directly — by a test, or by a future caller that forgot the gate — still
/// reports the truth once and touches nothing native. `init` returning false is
/// what every other failure path returns, so [WakeWordController.start] stops
/// with the same sentence it would use for a denied microphone.
///
/// The sentence is [gapAnswer], not a bare verdict: it names what could not
/// happen and the system that can do it, which is the rule every "Nexus cannot
/// do that here" answer in this app follows (`test/platform_gap_test.dart`).
class UnsupportedWakeWordEngine implements WakeWordEngine {
  const UnsupportedWakeWordEngine();

  @override
  Future<bool> init() async {
    debugPrint(
      'NEXUS wake: ${gapAnswer('listen for "${WakeWordModels.keywordSpoken}"', 'your phone')}',
    );
    return false;
  }

  @override
  void processAudio(Int16List chunk) {}

  @override
  bool get isActivated => false;

  @override
  void destroy() {}
}

/// The engine this build can actually run.
///
/// One question, asked once: does this platform carry the openWakeWord native
/// half ([DeviceCapabilities.supportsWakeWord])? Android builds the real
/// engine; every other platform gets the stub, which is honest about it and
/// loads no library. Choosing here, rather than inside
/// [OpenWakeWordEngine.init], keeps the FFI lookup itself out of reach on a
/// platform that has no library to look it up in.
WakeWordEngine wakeWordEngineFor([DeviceCapabilities? capabilities]) {
  final onDevice = capabilities ?? DeviceCapabilities.current;
  return onDevice.supportsWakeWord
      ? OpenWakeWordEngine()
      : const UnsupportedWakeWordEngine();
}

/// Platform side of the wake word: the Kotlin AudioRecord loop. The same
/// channel name the tests mock, so toggle/start/stop are provable headlessly.
class WakeWordPlatform {
  WakeWordPlatform({MethodChannel? channel, EventChannel? audio})
    : channel =
          channel ?? const MethodChannel('dev.nexus.nexus/wake_word'),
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

/// Listens for the wake word and fires [onWake]; owns the 5-second silence
/// timeout that returns an unanswered wake to idle.
///
/// Lifecycle: [start] inits the engine and the native loop; audio chunks
/// arriving on the event channel are scored until [isActivated], which fires
/// [onWake] once per detection (a short cooldown suppresses re-fires while
/// the user is already talking). [beginUtteranceWindow] starts the 5-second
/// timer after arming the mic; [heardSpeech] cancels it. [stop] releases
/// everything. All native calls funnel through [WakeWordPlatform], which is
/// why the four contract tests can run with no microphone.
class WakeWordController {
  WakeWordController({
    WakeWordEngine? engine,
    WakeWordPlatform? platform,
    this.cooldown = const Duration(seconds: 3),
    this.listenWindow = const Duration(seconds: 5),
  }) : engine = engine ?? wakeWordEngineFor(),
       platform = platform ?? WakeWordPlatform();

  final WakeWordEngine engine;
  final WakeWordPlatform platform;

  /// Re-fire guard after a detection, so one utterance wakes once.
  final Duration cooldown;

  /// How long the armed mic waits for speech before going idle silently.
  final Duration listenWindow;

  /// Fired on each detection (after cooldown). The owner arms the mic.
  void Function()? onWake;

  /// Fired when the listen window expired with no speech. The owner stops.
  void Function()? onSilenceTimeout;

  bool _running = false;
  bool get running => _running;

  StreamSubscription<dynamic>? _audioSub;
  DateTime? _lastFire;
  Timer? _windowTimer;

  /// Starts detection: engine init, then the native audio loop. False when
  /// either half refused (permission denied, no mic, engine failed).
  Future<bool> start() async {
    if (_running) return true;
    final ready = await engine.init();
    if (!ready) {
      debugPrint('NEXUS wake: engine init failed');
      return false;
    }
    final loop = await platform.start();
    if (!loop) {
      engine.destroy();
      debugPrint('NEXUS wake: native audio loop refused');
      return false;
    }
    _audioSub = platform.audioStream().listen(
      _onAudio,
      onError: (_) {},
    );
    _running = true;
    debugPrint('NEXUS wake: listening for "${WakeWordModels.keywordSpoken}"');
    return true;
  }

  /// Stops the loop and releases the engine. Safe to call when idle.
  Future<void> stop() async {
    _windowTimer?.cancel();
    _windowTimer = null;
    await _audioSub?.cancel();
    _audioSub = null;
    if (_running) {
      await platform.stop();
      engine.destroy();
      _running = false;
      debugPrint('NEXUS wake: stopped');
    }
  }

  void _onAudio(dynamic event) {
    if (!_running || event is! Uint8List || event.isEmpty) return;
    final bytes = event;
    final chunk = Int16List(bytes.length ~/ 2);
    final data = ByteData.sublistView(bytes);
    for (var i = 0; i < chunk.length; i++) {
      chunk[i] = data.getInt16(i * 2, Endian.little);
    }
    engine.processAudio(chunk);
    if (!engine.isActivated) return;
    final now = DateTime.now();
    if (_lastFire != null && now.difference(_lastFire!) < cooldown) return;
    _lastFire = now;
    debugPrint('NEXUS wake: detected "${WakeWordModels.keywordSpoken}"');
    onWake?.call();
  }

  /// Arms the 5-second window after the mic is listening. Silence (no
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
