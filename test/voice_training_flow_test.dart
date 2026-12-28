// The voice training flow must wait for a real line on every step.
//
// Build 177/178 ran through its five steps on a timer and saved a voiceprint
// made from whatever the microphone heard (often silence). This test drives
// the real training page with a fake microphone that returns silence: the flow
// must stay on line 1, say so plainly, and move on only after a tap on Record
// records a voice.
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/device_capabilities.dart';
import 'package:nexus/core/mic_access.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/speech.dart';
import 'package:nexus/core/voice_training.dart';
import 'package:nexus/core/voiceprint.dart';
import 'package:nexus/main_ui.dart' show HomeTab, NexusTheme;
import 'package:nexus/mesh/wake_word.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeEngine implements WakeWordEngine {
  @override
  Future<bool> init() async => true;

  @override
  void processAudio(Int16List chunk) {}

  @override
  bool get isActivated => false;

  @override
  void destroy() {}
}

/// A microphone that emits one short chunk every 50 ms: silence until
/// [loud] is set, then a voice-like tone above any room noise.
class _FakeMicPlatform extends WakeWordPlatform {
  _FakeMicPlatform()
    : super(
        channel: const MethodChannel('voice_training_flow_test'),
        audio: const EventChannel('voice_training_flow_test_audio'),
      );

  bool loud = false;
  StreamController<dynamic>? _controller;
  Timer? _timer;

  Uint8List _chunk() {
    // 800 samples every 50 ms = real-time 16 kHz audio.
    final ByteData data = ByteData(1600);
    if (loud) {
      for (int i = 0; i < 800; i++) {
        final double s = 3000 * math.sin(2 * math.pi * 300 * i / 16000);
        data.setInt16(i * 2, s.round(), Endian.little);
      }
    }
    return data.buffer.asUint8List();
  }

  @override
  Stream<dynamic> audioStream() {
    final StreamController<dynamic> controller =
        StreamController<dynamic>.broadcast();
    _controller = controller;
    _timer = Timer.periodic(const Duration(milliseconds: 50), (_) {
      if (controller.hasListener) controller.add(_chunk());
    });
    return controller.stream;
  }

  @override
  Future<bool> start() async => true;

  /// Cancels the chunk timer at once, without awaiting any stream close.
  void dispose() {
    _timer?.cancel();
    _timer = null;
    final StreamController<dynamic>? c = _controller;
    _controller = null;
    if (c != null && !c.isClosed) unawaited(c.close());
  }

  @override
  Future<void> stop() async {
    dispose();
  }
}

/// A stand-in for the system speech recognizer: it returns [transcript] and
/// records the clips played to it.
class _FakeSpeech extends SpeechInput {
  _FakeSpeech(this.transcript);
  String? transcript;
  final List<int> clips = <int>[];

  @override
  bool get available => true;

  @override
  Future<String?> listen() async => transcript;

  @override
  Future<bool> playClip(Int16List pcm) async {
    clips.add(pcm.length);
    return true;
  }
}

Future<void> _advance(WidgetTester tester, Duration total) async {
  const Duration step = Duration(milliseconds: 100);
  Duration done = Duration.zero;
  while (done < total) {
    await tester.pump(step);
    done += step;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  _FakeMicPlatform? platform;
  WakeWordController? controller;
  late _FakeSpeech speech;
  final List<int> embeddedLengths = <int>[];

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SecureSecrets.setStoreForTesting(MemorySecretStore());
    speech = _FakeSpeech('Nexus, what time is it');
    SpeechInput.override = () => speech;
    ChatLog.debugReset();
    DeviceCapabilities.override = () =>
        const DeviceCapabilities(platformOverride: TargetPlatform.android);
    MicrophoneAccess.debugRequestOverride = () async =>
        const MicrophonePermissionResult(granted: true);
    SpeakerModel.debugReadyOverride = true;
    embeddedLengths.clear();
    SpeakerModel.debugEmbedOverride = (Int16List pcm) {
      embeddedLengths.add(pcm.length);
      final Float32List v = Float32List(kVoiceprintDimensions);
      v[0] = 1;
      return v;
    };
  });

  tearDown(() async {
    platform?.dispose();
    unawaited(controller?.stop());
    WakeWord.resetForTest();
    SpeakerModel.debugReadyOverride = null;
    SpeakerModel.debugEmbedOverride = null;
    SpeechInput.override = null;
    MicrophoneAccess.debugRequestOverride = null;
    DeviceCapabilities.override = null;
    SecureSecrets.setStoreForTesting(null);
    ChatLog.debugReset();
  });

  Future<void> openTraining(WidgetTester tester) async {
    // Built inside the test's own zone so the fake clock drives the chunks.
    final _FakeMicPlatform mic = _FakeMicPlatform();
    final WakeWordController wake = WakeWordController(
      engine: _FakeEngine(),
      platform: mic,
    );
    platform = mic;
    controller = wake;
    await wake.start();
    WakeWord.debugSetCurrent(wake);
    await tester.pumpWidget(
      MaterialApp(
        theme: NexusTheme.dark(),
        home: const Scaffold(body: HomeTab()),
      ),
    );
    await tester.pump();
    await _advance(tester, const Duration(milliseconds: 300));
    // The first-open card offers the training flow.
    await tester.tap(find.byKey(const ValueKey<String>('voice-prompt-train')));
    await tester.pump();
    // Preparing (0.9 s), room-noise listen (1.5 s), then the first line waits.
    await _advance(tester, const Duration(seconds: 4));
  }

  Future<void> closePage(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    // Stop the fake microphone inside the fake zone; its stop awaits futures
    // that need the test clock, so it is not awaited here.
    unawaited(controller?.stop());
    await tester.pump();
  }

  testWidgets('training waits for Record, never advances on a timer alone', (
    tester,
  ) async {
    await openTraining(tester);

    // Line 1 is on screen with its Record button.
    expect(find.text('Nexus, what time is it'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('voice-record-button')), findsOneWidget);
    expect(find.textContaining('Line 1 of 5'), findsOneWidget);

    // Leave it alone for ten seconds: nothing advances.
    await _advance(tester, const Duration(seconds: 10));
    expect(find.text('Nexus, what time is it'), findsOneWidget);
    expect(find.text('Nexus, scroll down'), findsNothing);
    expect(find.text('Got it!'), findsNothing);
    expect(find.textContaining('Line 1 of 5'), findsOneWidget);
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(VoiceTrainingProfile.trainedKey), isNull);
    await closePage(tester);
  });

  testWidgets('a silent recording runs to the 8 s limit, keeps the line, and says so', (
    tester,
  ) async {
    await openTraining(tester);

    // Microphone returns silence (the fake platform's default).
    await tester.tap(find.byKey(const ValueKey<String>('voice-record-button')));
    await tester.pump();
    await _advance(tester, const Duration(seconds: 7));
    // Still recording up to the limit, with the live hint and bar.
    expect(find.byKey(const ValueKey<String>('voice-level-bar')), findsOneWidget);
    expect(find.text('Waiting for your voice'), findsOneWidget);
    expect(find.textContaining('Listening'), findsOneWidget);

    await _advance(tester, const Duration(seconds: 2));
    expect(
      find.text('I did not hear you, tap Record and say the whole line.'),
      findsOneWidget,
    );
    expect(find.text('Nexus, what time is it'), findsOneWidget);
    expect(find.textContaining('Line 1 of 5'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('voice-record-button')), findsOneWidget);
    expect(find.text('Got it!'), findsNothing);
    expect(find.text('Nexus, scroll down'), findsNothing);
    expect(embeddedLengths, isEmpty);

    // A second silent try still does not advance.
    await tester.tap(find.byKey(const ValueKey<String>('voice-record-button')));
    await tester.pump();
    await _advance(tester, const Duration(seconds: 9));
    expect(
      find.text('I did not hear you, tap Record and say the whole line.'),
      findsOneWidget,
    );
    expect(find.textContaining('Line 1 of 5'), findsOneWidget);
    await closePage(tester);
  });

  testWidgets('5 s of speech is kept whole and ends only after the pause', (
    tester,
  ) async {
    await openTraining(tester);
    final ValueKey<String> record = const ValueKey<String>(
      'voice-record-button',
    );
    platform!.loud = true;
    await tester.tap(find.byKey(record));
    await tester.pump();

    // He speaks for five seconds. The old fixed 3 s window cut this off.
    await _advance(tester, const Duration(seconds: 4));
    expect(find.byKey(const ValueKey<String>('voice-level-bar')), findsOneWidget);
    expect(find.text('I hear you'), findsOneWidget);
    expect(find.text('Hearing you… finish the line.'), findsOneWidget);
    // Still recording at 4 s: no "Got it!", no next line, no Record button.
    expect(find.text('Got it!'), findsNothing);
    expect(find.text('Nexus, scroll down'), findsNothing);
    expect(find.byKey(record), findsNothing);

    await _advance(tester, const Duration(seconds: 1));
    // Five seconds of speech, no pause yet: still recording.
    expect(find.text('Got it!'), findsNothing);
    expect(find.text('Nexus, scroll down'), findsNothing);
    expect(find.byKey(record), findsNothing);

    // He stops: after about 0.8 s of quiet the sample closes by itself, the
    // recognizer hears the line, and only then does "Got it!" show.
    platform!.loud = false;
    await _advance(tester, const Duration(milliseconds: 1000));
    // Capture closed; the speech check is running, not done yet.
    expect(find.text('Got it!'), findsNothing);
    await _advance(tester, const Duration(milliseconds: 700));
    expect(find.text('Got it!'), findsOneWidget);
    expect(find.byKey(record), findsNothing);
    await _advance(tester, const Duration(seconds: 1));
    expect(speech.clips, hasLength(1));
    expect(speech.clips.first, greaterThanOrEqualTo(5 * 16000));

    // The whole line was one sample: at least 5 s of audio, not cut at 3 s.
    expect(embeddedLengths, hasLength(1));
    expect(embeddedLengths.first, greaterThanOrEqualTo(5 * 16000));
    expect(embeddedLengths.first, lessThanOrEqualTo(8 * 16000));

    // Line 1 was captured, so line 2 is now waiting for its own tap.
    expect(find.text('Nexus, scroll down'), findsOneWidget);
    expect(find.textContaining('Line 2 of 5'), findsOneWidget);
    expect(find.byKey(record), findsOneWidget);
    expect(find.text('Nexus, what time is it'), findsNothing);
    await closePage(tester);
  });

  testWidgets('a short recording ends after the pause and advances to line 2', (
    tester,
  ) async {
    await openTraining(tester);
    final ValueKey<String> record = const ValueKey<String>(
      'voice-record-button',
    );
    platform!.loud = true;
    await tester.tap(find.byKey(record));
    await tester.pump();
    // 1.5 s of speech: below the 1 s minimum? No: 1.5 s is over the minimum,
    // so the pause closes it.
    await _advance(tester, const Duration(milliseconds: 1500));
    platform!.loud = false;
    await _advance(tester, const Duration(seconds: 2));

    expect(find.text('Nexus, scroll down'), findsOneWidget);
    expect(find.textContaining('Line 2 of 5'), findsOneWidget);
    expect(embeddedLengths, hasLength(1));
    expect(embeddedLengths.first, lessThan(5 * 16000));
    await closePage(tester);
  });

  testWidgets('a line the recognizer cannot hear keeps the same line', (
    tester,
  ) async {
    await openTraining(tester);
    final ValueKey<String> record = const ValueKey<String>(
      'voice-record-button',
    );
    speech.transcript = 'hello there';
    platform!.loud = true;
    await tester.tap(find.byKey(record));
    await tester.pump();
    await _advance(tester, const Duration(milliseconds: 1500));
    platform!.loud = false;
    await _advance(tester, const Duration(seconds: 4));

    // The sample was loud, but the words did not match: ask again, no sample.
    expect(find.text('I did not hear the whole line.'), findsOneWidget);
    expect(find.text('Nexus, what time is it'), findsOneWidget);
    expect(find.textContaining('Line 1 of 5'), findsOneWidget);
    expect(find.byKey(record), findsOneWidget);
    expect(find.text('Got it!'), findsNothing);
    expect(find.text('Nexus, scroll down'), findsNothing);
    expect(speech.clips, hasLength(1));
    expect(embeddedLengths, isEmpty);
    await closePage(tester);
  });

  testWidgets('five lines finish training, show a clear score and replace the old profile', (
    tester,
  ) async {
    await openTraining(tester);
    final ValueKey<String> record = const ValueKey<String>(
      'voice-record-button',
    );
    // An old saved voiceprint from an earlier training. The new training must
    // replace it cleanly when it finishes.
    final List<double> oldEmbedding = List<double>.filled(
      kVoiceprintDimensions,
      0,
    );
    oldEmbedding[5] = 1;
    await Voiceprint.save(Voiceprint(embedding: oldEmbedding));
    for (int i = 0; i < kVoiceTrainingSamples; i++) {
      expect(find.text('Line ${i + 1} of 5'), findsNothing);
      expect(find.textContaining('Line ${i + 1} of 5'), findsOneWidget);
      speech.transcript = kVoiceTrainingPhrases[i];
      platform!.loud = true;
      await tester.tap(find.byKey(record));
      await tester.pump();
      await _advance(tester, const Duration(milliseconds: 1500));
      platform!.loud = false;
      await _advance(tester, const Duration(seconds: 3));
    }

    // Done screen: a clear 0 to 100 score with a simple band.
    expect(find.text('Trained. Nexus now recognises your voice.'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('voice-match-score')), findsOneWidget);
    expect(find.text('100 / 100 — Good'), findsOneWidget);
    // The old profile was replaced by the new one (all fake vectors point at
    // axis 0, the old one pointed at axis 5).
    final Voiceprint? saved = await Voiceprint.load();
    expect(saved, isNotNull);
    expect(saved!.embedding[0], closeTo(1.0, 1e-6));
    expect(saved.embedding[5], closeTo(0.0, 1e-6));
    await closePage(tester);
  });
}
