import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/mesh/wake_word.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A 192-number voice vector pointing along [axis] (1 unit there, 0 elsewhere).
Float32List unitVector(int axis) {
  final Float32List v = Float32List(192);
  v[axis] = 1;
  return v;
}

/// Fake engine: no ONNX, no microphone. Each chunk either trips the latch
/// ([fireOnChunk]) or clears it, mirroring isActivated's latch-then-clear
/// read.
class FakeEngine implements WakeWordEngine {
  bool initResult = true;
  bool fireOnChunk = false;
  bool _activated = false;
  bool destroyed = false;

  @override
  Future<bool> init() async => initResult;

  @override
  void processAudio(Int16List chunk) {
    _activated = fireOnChunk;
  }

  @override
  bool get isActivated => _activated;

  @override
  void destroy() {
    destroyed = true;
    _activated = false;
  }
}

/// Fake platform: no MethodChannel, no EventChannel — calls are counted and
/// audio is a test-owned broadcast stream.
class FakePlatform extends WakeWordPlatform {
  FakePlatform()
    : super(
        channel: const MethodChannel('wake_word_test'),
        audio: const EventChannel('wake_word_test_audio'),
      );

  final StreamController<dynamic> incoming =
      StreamController<dynamic>.broadcast();
  int startCalls = 0;
  int stopCalls = 0;
  bool startResult = true;
  bool? listeningWhenStarted;

  @override
  Future<bool> start() async {
    startCalls++;
    listeningWhenStarted = incoming.hasListener;
    return startResult;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }

  @override
  Stream<dynamic> audioStream() => incoming.stream;
}

/// 80 ms of silence at 16 kHz mono — shape is what matters, not content.
Uint8List silentChunk() => Uint8List(1280 * 2);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('toggle off: the native loop is never started', () async {
    final engine = FakeEngine();
    final platform = FakePlatform();
    final controller = WakeWordController(
      engine: engine,
      platform: platform,
    );
    addTearDown(() async {
      await controller.stop();
      await platform.incoming.close();
    });

    // Never started: stopping is a no-op that touches nothing native.
    await controller.stop();
    expect(controller.running, isFalse);
    expect(platform.startCalls, 0);
    expect(platform.stopCalls, 0);
    expect(engine.destroyed, isFalse);
  });

  test('toggle on: engine init then the native loop, running', () async {
    final engine = FakeEngine();
    final platform = FakePlatform();
    final controller = WakeWordController(
      engine: engine,
      platform: platform,
    );
    addTearDown(() async {
      await controller.stop();
      await platform.incoming.close();
    });

    expect(await controller.start(), isTrue);
    expect(controller.running, isTrue);
    expect(platform.startCalls, 1);
    // The audio stream must already be subscribed when the native loop starts:
    // Kotlin refuses to open the mic while the event sink is null.
    expect(platform.listeningWhenStarted, isTrue);

    // A refused engine never reaches the microphone.
    final deadEngine = FakeEngine()..initResult = false;
    final deadPlatform = FakePlatform();
    final dead = WakeWordController(
      engine: deadEngine,
      platform: deadPlatform,
    );
    addTearDown(() async {
      await dead.stop();
      await deadPlatform.incoming.close();
    });
    expect(await dead.start(), isFalse);
    expect(deadPlatform.startCalls, 0);

    // A refused native loop releases the audio subscription again.
    final refusedPlatform = FakePlatform()..startResult = false;
    final refused = WakeWordController(
      engine: FakeEngine(),
      platform: refusedPlatform,
    );
    addTearDown(() async {
      await refused.stop();
      await refusedPlatform.incoming.close();
    });
    expect(await refused.start(), isFalse);
    expect(refused.running, isFalse);
    expect(refusedPlatform.incoming.hasListener, isFalse);
  });

  test('detection: one wake arms listening, cooldown eats the echo', () async {
    final engine = FakeEngine()..fireOnChunk = true;
    final platform = FakePlatform();
    final controller = WakeWordController(
      engine: engine,
      platform: platform,
    );
    var wakes = 0;
    controller.onWake = () => wakes++;
    addTearDown(() async {
      await controller.stop();
      await platform.incoming.close();
    });

    expect(await controller.start(), isTrue);
    platform.incoming.add(silentChunk());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(wakes, 1);

    // Same utterance still scoring: the cooldown suppresses the re-fire.
    platform.incoming.add(silentChunk());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(wakes, 1);
  });

  test('no voiceprint: a wake behaves as before, no refusal', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final engine = FakeEngine()..fireOnChunk = true;
    final platform = FakePlatform();
    final controller = WakeWordController(
      engine: engine,
      platform: platform,
    );
    var wakes = 0;
    var refusals = 0;
    controller.onWake = () => wakes++;
    controller.onVoiceRefused = (_) => refusals++;
    // Even if the embedder would say "different", without a voiceprint the
    // check must not run.
    controller.voiceEmbedderForTest = (_) => unitVector(1);
    addTearDown(() async {
      await controller.stop();
      await platform.incoming.close();
    });

    expect(await controller.start(), isTrue);
    expect(controller.voiceprint, isNull);
    platform.incoming.add(silentChunk());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(wakes, 1);
    expect(refusals, 0);
  });

  test('voiceprint: a similar voice wakes, a different voice is refused', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final engine = FakeEngine()..fireOnChunk = true;
    final platform = FakePlatform();
    final controller = WakeWordController(
      engine: engine,
      platform: platform,
      cooldown: Duration.zero,
    );
    var wakes = 0;
    var refusals = 0;
    double? lastSimilarity;
    controller.onWake = () => wakes++;
    controller.onVoiceRefused = (double? sim) {
      refusals++;
      lastSimilarity = sim;
    };
    addTearDown(() async {
      await controller.stop();
      await platform.incoming.close();
    });

    expect(await controller.start(), isTrue);
    controller.setVoiceprintForTest(unitVector(0).toList());

    // Same voice (same direction): similarity 1.0 -> accepted, wake fires.
    controller.voiceEmbedderForTest = (_) => unitVector(0);
    platform.incoming.add(silentChunk());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(wakes, 1);
    expect(refusals, 0);

    // Different voice (orthogonal): similarity 0 -> refused, no wake, no mic.
    controller.voiceEmbedderForTest = (_) => unitVector(1);
    platform.incoming.add(silentChunk());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(wakes, 1);
    expect(refusals, 1);
    // The score is never exposed to callers or logs any more.
    expect(lastSimilarity, isNull);

    // Embedder failed (null query): refused, no wake.
    controller.voiceEmbedderForTest = (_) => null;
    platform.incoming.add(silentChunk());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(wakes, 1);
    expect(refusals, 2);
    expect(lastSimilarity, isNull);
  });

  test('silence: an unanswered wake goes idle, speech cancels it', () async {
    final engine = FakeEngine();
    final platform = FakePlatform();
    final controller = WakeWordController(
      engine: engine,
      platform: platform,
      listenWindow: const Duration(milliseconds: 50),
    );
    var timeouts = 0;
    controller.onSilenceTimeout = () => timeouts++;
    addTearDown(() async {
      await controller.stop();
      await platform.incoming.close();
    });

    // Nobody answers the armed mic: the window expires silently.
    controller.beginUtteranceWindow();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(timeouts, 1);

    // Speech arrived this time: the window is cancelled, no second timeout.
    controller.beginUtteranceWindow();
    controller.heardSpeech();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(timeouts, 1);
  });
}
