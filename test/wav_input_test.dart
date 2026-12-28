// Bad voice input in Dart must fail closed: no crash, no huge allocation, no
// garbage sent to the platform audio/speech boundary, and no temp files.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/speech.dart';
import 'package:nexus/core/wav_input.dart';

Uint8List makeWav({
  required int rate,
  int channels = 1,
  required List<int> samples,
}) {
  final int dataLen = samples.length * 2;
  final ByteData out = ByteData(44 + dataLen);
  const String riff = 'RIFF';
  const String wave = 'WAVE';
  const String fmt = 'fmt ';
  const String data = 'data';
  for (int i = 0; i < 4; i++) {
    out.setUint8(i, riff.codeUnitAt(i));
    out.setUint8(8 + i, wave.codeUnitAt(i));
    out.setUint8(12 + i, fmt.codeUnitAt(i));
    out.setUint8(36 + i, data.codeUnitAt(i));
  }
  out.setUint32(4, 36 + dataLen, Endian.little);
  out.setUint32(16, 16, Endian.little);
  out.setUint16(20, 1, Endian.little);
  out.setUint16(22, channels, Endian.little);
  out.setUint32(24, rate, Endian.little);
  out.setUint32(28, rate * channels * 2, Endian.little);
  out.setUint16(32, channels * 2, Endian.little);
  out.setUint16(34, 16, Endian.little);
  out.setUint32(40, dataLen, Endian.little);
  for (int i = 0; i < samples.length; i++) {
    out.setInt16(44 + i * 2, samples[i], Endian.little);
  }
  return out.buffer.asUint8List();
}

List<int> tone(int frames, [int amplitude = 10000]) => <int>[
  for (int i = 0; i < frames; i++) i.isEven ? amplitude : -amplitude,
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const MethodChannel channel = MethodChannel('dev.nexus.nexus/speech');

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('cut-off WAV is rejected', () {
    final Uint8List full = makeWav(rate: 16000, samples: tone(1600));
    final Uint8List cut = Uint8List.sublistView(full, 0, full.length - 777);
    expect(
      () => decodeWavToPcm16kMono(cut),
      throwsA(isA<WavFormatException>()),
    );
  });

  test('wrong sample rate is resampled and extreme rate is rejected', () {
    final Int16List eight = decodeWavToPcm16kMono(
      makeWav(rate: 8000, samples: tone(800)),
    );
    expect(eight.length, 1600);
    expect(eight.any((int s) => s.abs() > 5000), isTrue);

    final Int16List fortyEight = decodeWavToPcm16kMono(
      makeWav(rate: 48000, samples: tone(4800)),
    );
    expect(fortyEight.length, 1600);

    final Stopwatch watch = Stopwatch()..start();
    expect(
      () => decodeWavToPcm16kMono(makeWav(rate: 1, samples: tone(16))),
      throwsA(isA<WavFormatException>()),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));

    expect(
      () => decodeWavToPcm16kMono(
        makeWav(rate: 16000, samples: tone(kMaxWavSeconds * 16000 + 1)),
      ),
      throwsA(isA<WavFormatException>()),
    );
  });

  test('mono/stereo mismatch downmixes stereo and rejects bad channels', () {
    final List<int> stereo = <int>[
      for (int i = 0; i < 800; i++) ...<int>[10000, -10000],
    ];
    final Int16List mixed = decodeWavToPcm16kMono(
      makeWav(rate: 16000, channels: 2, samples: stereo),
    );
    expect(mixed.length, 800);
    expect(mixed.every((int s) => s == 0), isTrue);

    final Int16List mono = decodeWavToPcm16kMono(
      makeWav(rate: 16000, samples: tone(800)),
    );
    expect(mono.length, 800);

    expect(
      () => decodeWavToPcm16kMono(
        makeWav(rate: 16000, channels: 3, samples: tone(900)),
      ),
      throwsA(isA<WavFormatException>()),
    );
  });

  test('0-byte WAV and non-audio bytes are rejected', () {
    expect(
      () => decodeWavToPcm16kMono(Uint8List(0)),
      throwsA(isA<WavFormatException>()),
    );
    expect(
      () => decodeWavToPcm16kMono(
        Uint8List.fromList('this is not audio'.codeUnits),
      ),
      throwsA(isA<WavFormatException>()),
    );
  });

  test('200 MB sparse file is rejected from its size without reading', () async {
    final Directory dir = await Directory.systemTemp.createTemp('nexus-r46-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final File file = File('${dir.path}${Platform.pathSeparator}big.wav');
    final RandomAccessFile raf = await file.open(mode: FileMode.write);
    await raf.writeFrom(makeWav(rate: 16000, samples: tone(16)), 0, 44);
    await raf.setPosition(200 * 1024 * 1024 - 1);
    await raf.writeByte(0);
    await raf.close();
    final Stopwatch watch = Stopwatch()..start();
    await expectLater(
      decodeWavFileToPcm16kMono(file),
      throwsA(isA<WavFormatException>()),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
  });

  test('header length mismatch is rejected both ways', () {
    final Uint8List base = makeWav(rate: 16000, samples: tone(800));

    final Uint8List short = Uint8List.sublistView(base, 0, base.length - 101);
    expect(
      () => decodeWavToPcm16kMono(short),
      throwsA(isA<WavFormatException>()),
    );

    final Uint8List extra = Uint8List(base.length + 64)
      ..setRange(0, base.length, base);
    expect(
      () => decodeWavToPcm16kMono(extra),
      throwsA(isA<WavFormatException>()),
    );

    final ByteData badRiff = ByteData.sublistView(Uint8List.fromList(base));
    badRiff.setUint32(4, base.length - 8 - 4, Endian.little);
    expect(
      () => decodeWavToPcm16kMono(badRiff.buffer.asUint8List()),
      throwsA(isA<WavFormatException>()),
    );
  });

  test('bad WAV never reaches the speech boundary or creates a file', () async {
    int calls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (MethodCall call) async {
          calls++;
          return true;
        });

    final SpeechInput speech = const SpeechInput();
    expect(
      await speech.playWavClip(Uint8List.fromList('not audio'.codeUnits)),
      isFalse,
    );
    final Uint8List cut = Uint8List.sublistView(
      makeWav(rate: 16000, samples: tone(1600)),
      0,
      2000,
    );
    expect(await speech.playWavClip(cut), isFalse);
    expect(calls, 0, reason: 'bad input must not reach the platform channel');

    final Uint8List good = makeWav(
      rate: 48000,
      channels: 2,
      samples: <int>[
        for (int i = 0; i < 4800; i++) ...<int>[12000, 8000],
      ],
    );
    expect(await speech.playWavClip(good), isTrue);
    expect(calls, 1);
  });
}
