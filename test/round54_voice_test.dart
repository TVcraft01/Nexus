// Round 54 voice identity checks on the phone side, paired with the real
// audio fixtures used by the PC voiceprint test.
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/voiceprint.dart';
import 'package:nexus/mesh/wake_word.dart';

List<double> _vectorAt(double target) {
  final List<double> v = List<double>.filled(kVoiceprintDimensions, 0);
  v[0] = target;
  v[1] = math.sqrt(1 - target * target);
  return v;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('real audio fixtures are present and valid WAV files', () {
    const List<String> names = <String>[
      'owner_a.wav',
      'owner_replay.wav',
      'owner_noisy.wav',
      'owner_pitch_up.wav',
      'owner_pitch_down.wav',
      'owner_cut.wav',
      'owner_loop.wav',
      'tts_siwis_nexus.wav',
      'other_siwis.wav',
    ];
    final Directory dir = Directory('test/fixtures/r54_voice');
    for (final String name in names) {
      final File f = File('${dir.path}/$name');
      expect(f.existsSync(), isTrue, reason: name);
      final Uint8List bytes = f.readAsBytesSync();
      expect(bytes.length, greaterThan(1000), reason: name);
      expect(String.fromCharCodes(bytes.sublist(0, 4)), 'RIFF', reason: name);
      expect(String.fromCharCodes(bytes.sublist(8, 12)), 'WAVE', reason: name);
    }
    // A replay copy is byte-identical to the recording it came from.
    expect(
      File('${dir.path}/owner_replay.wav').readAsBytesSync(),
      File('${dir.path}/owner_a.wav').readAsBytesSync(),
    );
    // The different synthetic voice is a different recording.
    expect(
      File('${dir.path}/tts_siwis_nexus.wav').readAsBytesSync(),
      isNot(File('${dir.path}/owner_a.wav').readAsBytesSync()),
    );
  });

  test('a similar voice just below the voiceprint bar fails', () {
    final List<double> enrolled = _vectorAt(1.0);
    // A similar voice close to the bar but below it must be rejected.
    final VoiceCheckResult similar =
        checkVoice(enrolled: enrolled, query: _vectorAt(0.46));
    expect(similar.verdict, VoiceVerdict.reject);
    expect(similar.similarity!, closeTo(0.46, 1e-9));
    // A clearly different voice is rejected too.
    final VoiceCheckResult other =
        checkVoice(enrolled: enrolled, query: _vectorAt(0.20));
    expect(other.verdict, VoiceVerdict.reject);
    // The owner at or above the bar is accepted.
    expect(
      checkVoice(enrolled: enrolled, query: _vectorAt(kVoiceprintThreshold))
          .verdict,
      VoiceVerdict.accept,
    );
  });

  test('with no voiceprint the phone still requires the spoken challenge', () {
    final WakeWordController controller = WakeWordController();
    addTearDown(controller.stop);
    expect(controller.voiceprint, isNull);
    expect(controller.requiresVoiceChallenge, isTrue);
  });

  test('an enrolled voiceprint refuses a similar voice in the wake gate', () {
    // The same decision the wake path uses: close but below the bar is a
    // refusal, not a wake.
    final VoiceCheckResult close = checkVoice(
      enrolled: _vectorAt(1.0),
      query: _vectorAt(kVoiceprintThreshold - 0.01),
    );
    expect(close.verdict, VoiceVerdict.reject);
  });
}
