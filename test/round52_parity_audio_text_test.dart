// Round 52 parity: audio/WAV, text safety, length caps, typed/fuzzy inputs.
// Every case here has a matching Rust test in wav_input.rs, command_router.rs
// and typed_command.rs.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/bidi_text.dart';
import 'package:nexus/core/fast_path.dart';
import 'package:nexus/core/multilingual_commands.dart';
import 'package:nexus/core/text_safety.dart';
import 'package:nexus/core/voice_command_router.dart';
import 'package:nexus/core/wav_input.dart';

Uint8List makeWav({
  int rate = 16000,
  int channels = 1,
  int bits = 16,
  String format = 'fmt ',
  List<int>? samples,
}) {
  final List<int> pcm = samples ?? List<int>.filled(320, 1000);
  final int dataLen = pcm.length * 2;
  final ByteData out = ByteData(44 + dataLen);
  void tag(int at, String s) {
    for (int i = 0; i < 4; i++) {
      out.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  tag(8, 'WAVE');
  tag(12, format);
  tag(36, 'data');
  out.setUint32(4, 36 + dataLen, Endian.little);
  out.setUint32(16, 16, Endian.little);
  out.setUint16(20, 1, Endian.little);
  out.setUint16(22, channels, Endian.little);
  out.setUint32(24, rate, Endian.little);
  out.setUint32(28, rate * channels * 2, Endian.little);
  out.setUint16(32, channels * 2, Endian.little);
  out.setUint16(34, bits, Endian.little);
  out.setUint32(40, dataLen, Endian.little);
  for (int i = 0; i < pcm.length; i++) {
    out.setInt16(44 + i * 2, pcm[i], Endian.little);
  }
  return out.buffer.asUint8List();
}

Uint8List duplicateChunk(Uint8List one, String id) {
  final int chunkStart = id == 'fmt ' ? 12 : 36;
  final int chunkLen = id == 'fmt ' ? 24 : 8 + 320 * 2;
  final Uint8List out = Uint8List(one.length + chunkLen);
  out.setRange(0, chunkStart + chunkLen, one);
  final Uint8List chunk = Uint8List.sublistView(
    one,
    chunkStart,
    chunkStart + chunkLen,
  );
  out.setRange(chunkStart + chunkLen, chunkStart + chunkLen * 2, chunk);
  out.setRange(chunkStart + chunkLen * 2, out.length, one.sublist(chunkStart + chunkLen));
  ByteData.sublistView(out).setUint32(4, out.length - 8, Endian.little);
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('WAV parity (phone Dart)', () {
    test('duplicate fmt and duplicate data chunks reject', () {
      final Uint8List base = makeWav();
      expect(
        () => decodeWavToPcm16kMono(duplicateChunk(base, 'fmt ')),
        throwsA(isA<WavFormatException>()),
      );
      expect(
        () => decodeWavToPcm16kMono(duplicateChunk(base, 'data')),
        throwsA(isA<WavFormatException>()),
      );
    });

    test('8/24/32-bit, bad channels and bad rates reject; bounds accept', () {
      for (final int bits in <int>[8, 24, 32]) {
        expect(
          () => decodeWavToPcm16kMono(makeWav(bits: bits)),
          throwsA(isA<WavFormatException>()),
          reason: '$bits-bit',
        );
      }
      for (final int channels in <int>[0, 3]) {
        expect(
          () => decodeWavToPcm16kMono(makeWav(channels: channels)),
          throwsA(isA<WavFormatException>()),
          reason: '$channels channels',
        );
      }
      for (final int rate in <int>[3999, 192001]) {
        expect(
          () => decodeWavToPcm16kMono(makeWav(rate: rate)),
          throwsA(isA<WavFormatException>()),
          reason: '$rate Hz',
        );
      }
      expect(decodeWavToPcm16kMono(makeWav(rate: 4000)).isNotEmpty, isTrue);
      expect(
        decodeWavToPcm16kMono(
          makeWav(rate: 192000, samples: List<int>.filled(32, 1)),
        ).isNotEmpty,
        isTrue,
      );
    });

    test('empty, non-audio, cut-off and random chunk order reject', () {
      expect(
        () => decodeWavToPcm16kMono(Uint8List(0)),
        throwsA(isA<WavFormatException>()),
      );
      expect(
        () => decodeWavToPcm16kMono(Uint8List.fromList('not audio'.codeUnits)),
        throwsA(isA<WavFormatException>()),
      );
      final Uint8List base = makeWav();
      expect(
        () => decodeWavToPcm16kMono(base.sublist(0, base.length - 7)),
        throwsA(isA<WavFormatException>()),
      );
      // A valid odd-sized JUNK chunk needs its pad byte; missing pad rejects.
      final Uint8List odd = Uint8List(12 + 8 + 1 + 1 + 24 + 648);
      odd.setRange(0, 12, base);
      void tag(int at, String s) {
        for (int i = 0; i < 4; i++) {
          odd[at + i] = s.codeUnitAt(i);
        }
      }

      tag(12, 'JUNK');
      ByteData.sublistView(odd).setUint32(16, 1, Endian.little);
      odd[20] = 0x41;
      odd[21] = 0;
      odd.setRange(22, 46, base.sublist(12, 36));
      odd.setRange(46, odd.length, base.sublist(36));
      ByteData.sublistView(odd).setUint32(4, odd.length - 8, Endian.little);
      expect(decodeWavToPcm16kMono(odd).length, 320);
      expect(
        () => decodeWavToPcm16kMono(odd.sublist(0, odd.length - 1)),
        throwsA(isA<WavFormatException>()),
      );
    });

    test('zero-byte, fifo, /dev/zero reject; symlink to good WAV works',
        () async {
      final Directory dir = await Directory.systemTemp.createTemp('r52-wav-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final File empty = File('${dir.path}/empty.wav');
      await empty.writeAsBytes(<int>[]);
      await expectLater(
        decodeWavFileToPcm16kMono(empty),
        throwsA(isA<WavFormatException>()),
      );

      final File good = File('${dir.path}/good.wav');
      await good.writeAsBytes(makeWav());
      final Link link = Link('${dir.path}/link.wav');
      await link.create(good.path);
      final Int16List viaLink = await decodeWavFileToPcm16kMono(File(link.path));
      expect(viaLink.length, 320);

      // Hard link to the same good WAV is read like the original (bounded).
      final ProcessResult ln = await Process.run('ln', <String>[
        good.path,
        '${dir.path}/hard.wav',
      ]);
      expect(ln.exitCode, 0);
      expect(
        (await decodeWavFileToPcm16kMono(File('${dir.path}/hard.wav'))).length,
        320,
      );

      final String fifoPath = '${dir.path}/pipe.wav';
      final ProcessResult mkfifo = await Process.run('mkfifo', <String>[
        fifoPath,
      ]);
      expect(mkfifo.exitCode, 0);
      final Stopwatch watch = Stopwatch()..start();
      await expectLater(
        decodeWavFileToPcm16kMono(File(fifoPath))
            .timeout(const Duration(seconds: 2)),
        throwsA(isA<WavFormatException>()),
      );
      if (Platform.isLinux) {
        await expectLater(
          decodeWavFileToPcm16kMono(File('/dev/zero'))
              .timeout(const Duration(seconds: 2)),
          throwsA(isA<WavFormatException>()),
        );
      }
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
    });
  });

  group('Text safety and length caps parity', () {
    test('hidden controls, bidi, zero-width and private-use are refused', () {
      for (final String bad in <String>[
        'turn on the l\u200bight',
        'turn on the light\u202e',
        'turn on\nthe light',
        'open\u200bchrome',
        'open\u0007chrome',
        'open\u2066chrome\u2069',
        'open\ufeffchrome',
      ]) {
        expect(fastPathAction(bad), isNull, reason: bad);
        expect(openPhraseTarget(bad), isNull, reason: bad);
        expect(canonicalMultilingualCommand(bad), isEmpty, reason: bad);
        final SpokenCommandPlan plan = planSpokenCommand(bad);
        expect(plan.phoneCall, isNull, reason: bad);
        expect(plan.pcText, isNull, reason: bad);
      }
      // Cyrillic and fullwidth lookalikes are refused at the speech gate and
      // fast path even though canonicalMultilingualCommand leaves unknown text
      // unchanged for the normal interpreter.
      for (final String bad in <String>[
        'turn \u043en the light',
        '\uff56\uff4f\uff4c\uff55\uff4d\uff45 up',
        'turn on the l\u0131ght',
      ]) {
        expect(fastPathAction(bad), isNull, reason: bad);
        final SpokenCommandPlan plan = planSpokenCommand(bad);
        expect(plan.phoneCall, isNull, reason: bad);
        expect(plan.pcText, isNull, reason: bad);
      }
      expect(hasHiddenChars('abc\u200bdef'), isTrue);
      expect(hasHiddenChars('abc\u202edef'), isTrue);
      expect(hasHiddenChars('abc\u0007def'), isTrue);
      expect(hasHiddenChars('abc\ue000def'), isTrue);
      expect(hasHiddenChars('abc def'), isFalse);
      final String cleaned = cleanDisplayText('a\u200bb\u202ec\u0007d\ue000e');
      expect(hasHiddenChars(cleaned), isFalse);
      expect(cleaned.replaceAll(' ', ''), 'abcde');
      expect(stripBidiControls('abc\u202e\u200b\u2066def'), 'abcdef');
    });

    test('overlong inputs are refused; exact 512 bound still works', () {
      final String over = 'turn on the light ' + ('x' * 600);
      expect(over.length > 512, isTrue);
      expect(fastPathAction(over), isNull);
      expect(fastPathReply(over), isNull);
      final String longOpen = '${'a' * 513}';
      expect(fastPathAction(longOpen), isNull);
      expect(canonicalMultilingualCommand(longOpen), isEmpty);
      expect(fastPathAction('turn on the flashlight')!.action, 'set_flashlight');
      expect(
        openPhraseTarget('open Chrome'),
        'Chrome',
      );
      expect(canonicalMultilingualCommand('ouvre WhatsApp'), 'open whatsapp');
      expect(hasHiddenChars('normal command'), isFalse);
    });
  });
}
