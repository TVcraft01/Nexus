// Bounded WAV decoding for the Dart voice path.
//
// Phone speech normally arrives as 16-bit PCM from the platform recognizer,
// but clips and imports can be untrusted WAV bytes. A cut-off file, a bad
// header, a huge file or the wrong sample format must never allocate without
// limit, crash, or reach the audio/STT boundary as garbage.
import 'dart:io' show File, FileSystemEntity, FileSystemEntityType;
import 'dart:typed_data';

/// Largest WAV decoded in memory. 16 MB is about 8.7 minutes of 16 kHz mono.
const int kMaxWavBytes = 16 * 1024 * 1024;

/// Longest accepted clip. One voice utterance is capped at 60 seconds.
const int kMaxWavSeconds = 60;

/// Supported sample-rate bounds for real recordings and imports.
const int kMinWavSampleRate = 4000;
const int kMaxWavSampleRate = 192000;

const int _targetRate = 16000;
const int _maxOutputSamples = kMaxWavSeconds * _targetRate;

class WavFormatException implements Exception {
  const WavFormatException(this.message);
  final String message;

  @override
  String toString() => 'WavFormatException: $message';
}

class _RawWav {
  const _RawWav(this.channels, this.rate, this.data);
  final int channels;
  final int rate;
  final Uint8List data;
}

int _u16(ByteData view, int at) => view.getUint16(at, Endian.little);
int _u32(ByteData view, int at) => view.getUint32(at, Endian.little);

_RawWav _parseWav(Uint8List bytes) {
  if (bytes.length < 12 ||
      bytes[0] != 0x52 ||
      bytes[1] != 0x49 ||
      bytes[2] != 0x46 ||
      bytes[3] != 0x46 ||
      bytes[8] != 0x57 ||
      bytes[9] != 0x41 ||
      bytes[10] != 0x56 ||
      bytes[11] != 0x45) {
    throw const WavFormatException('not a RIFF/WAVE file');
  }
  final ByteData view = ByteData.sublistView(bytes);
  final int riffSize = _u32(view, 4);
  if (riffSize + 8 != bytes.length) {
    throw const WavFormatException(
      'RIFF length does not match the file length',
    );
  }
  int offset = 12;
  int? channels;
  int? rate;
  Uint8List? data;
  while (offset < bytes.length) {
    if (offset + 8 > bytes.length) {
      throw const WavFormatException('cut-off chunk header');
    }
    final int id0 = bytes[offset];
    final int id1 = bytes[offset + 1];
    final int id2 = bytes[offset + 2];
    final int id3 = bytes[offset + 3];
    final int size = _u32(view, offset + 4);
    final int body = offset + 8;
    final int end = body + size;
    if (end < body || end > bytes.length) {
      throw const WavFormatException('cut-off chunk body');
    }
    final int paddedEnd = size.isOdd ? end + 1 : end;
    if (paddedEnd > bytes.length) {
      throw const WavFormatException('missing chunk padding');
    }
    final bool isFmt =
        id0 == 0x66 && id1 == 0x6d && id2 == 0x74 && id3 == 0x20;
    final bool isData =
        id0 == 0x64 && id1 == 0x61 && id2 == 0x74 && id3 == 0x61;
    if (isFmt) {
      if (channels != null || rate != null) {
        throw const WavFormatException('WAV has more than one fmt chunk');
      }
      if (size < 16) {
        throw const WavFormatException('fmt chunk is too short');
      }
      final int format = _u16(view, body);
      final int ch = _u16(view, body + 2);
      final int sampleRate = _u32(view, body + 4);
      final int byteRate = _u32(view, body + 8);
      final int blockAlign = _u16(view, body + 12);
      final int bits = _u16(view, body + 14);
      if (format != 1 || bits != 16) {
        throw const WavFormatException('not 16-bit PCM WAV');
      }
      // A header that says 16-bit PCM but describes 8-bit framing (or wrong
      // byte rate) must not be read as 16-bit samples.
      final int expectedAlign = ch * 2;
      final int expectedRate = sampleRate * expectedAlign;
      if (blockAlign != expectedAlign || byteRate != expectedRate) {
        throw const WavFormatException(
          'WAV format fields disagree with 16-bit PCM',
        );
      }
      if (ch != 1 && ch != 2) {
        throw const WavFormatException('WAV must be mono or stereo');
      }
      if (sampleRate < kMinWavSampleRate || sampleRate > kMaxWavSampleRate) {
        throw const WavFormatException('sample rate is outside range');
      }
      channels = ch;
      rate = sampleRate;
    } else if (isData) {
      if (data != null) {
        throw const WavFormatException('WAV has more than one data chunk');
      }
      data = Uint8List.sublistView(bytes, body, end);
    }
    offset = paddedEnd;
  }
  if (channels == null || rate == null) {
    throw const WavFormatException('WAV has no fmt chunk');
  }
  if (data == null) {
    throw const WavFormatException('WAV has no data chunk');
  }
  if (data.isEmpty) {
    throw const WavFormatException('WAV has no audio');
  }
  final int frame = channels * 2;
  if (data.length % frame != 0) {
    throw const WavFormatException('WAV data is not whole frames');
  }
  return _RawWav(channels, rate, data);
}

Int16List _decodeMono(_RawWav raw) {
  final ByteData view = ByteData.sublistView(raw.data);
  final int step = raw.channels * 2;
  final int frames = raw.data.length ~/ step;
  final Int16List mono = Int16List(frames);
  if (raw.channels == 1) {
    for (int i = 0; i < frames; i++) {
      mono[i] = view.getInt16(i * 2, Endian.little);
    }
  } else {
    // If one channel is completely silent (a dead microphone side), use the
    // live channel at full level instead of halving it with silence.
    bool leftAny = false;
    bool rightAny = false;
    for (int i = 0; i < frames; i++) {
      if (view.getInt16(i * 4, Endian.little) != 0) leftAny = true;
      if (view.getInt16(i * 4 + 2, Endian.little) != 0) rightAny = true;
    }
    final bool leftOnly = leftAny && !rightAny;
    final bool rightOnly = rightAny && !leftAny;
    for (int i = 0; i < frames; i++) {
      final int left = view.getInt16(i * 4, Endian.little);
      final int right = view.getInt16(i * 4 + 2, Endian.little);
      mono[i] = leftOnly
          ? left
          : rightOnly
          ? right
          : (left + right) ~/ 2;
    }
  }
  return mono;
}

Int16List _resampleTo16k(Int16List mono, int rate) {
  final int target = (mono.length * _targetRate + rate ~/ 2) ~/ rate;
  if (target == 0) {
    throw const WavFormatException('WAV is too short');
  }
  if (target > _maxOutputSamples) {
    throw const WavFormatException('WAV is too long for voice input');
  }
  if (rate == _targetRate) return mono;
  final Int16List out = Int16List(target);
  for (int i = 0; i < target; i++) {
    final double src = i * rate / _targetRate;
    final int idx = src.floor();
    final double frac = src - idx;
    final int a = idx < mono.length ? mono[idx] : 0;
    final int b = idx + 1 < mono.length ? mono[idx + 1] : a;
    out[i] = (a + (b - a) * frac).round();
  }
  return out;
}

/// Strictly decodes a WAV byte buffer to mono 16 kHz 16-bit PCM.
Int16List decodeWavToPcm16kMono(Uint8List bytes) {
  if (bytes.isEmpty) {
    throw const WavFormatException('WAV file is empty');
  }
  if (bytes.length > kMaxWavBytes) {
    throw const WavFormatException('WAV file is too large');
  }
  final _RawWav raw = _parseWav(bytes);
  return _resampleTo16k(_decodeMono(raw), raw.rate);
}

/// Reads a WAV file after checking its size on disk, so a 200 MB file is
/// refused without reading it into memory.
Future<Int16List> decodeWavFileToPcm16kMono(File file) async {
  // A named pipe, device node or socket is not a WAV file. Check the type
  // before length/open so /dev/zero or a FIFO cannot block or read forever.
  final FileSystemEntityType type = await FileSystemEntity.type(file.path);
  if (type != FileSystemEntityType.file) {
    throw const WavFormatException('WAV path is not a regular file');
  }
  final int length = await file.length();
  if (length == 0) {
    throw const WavFormatException('WAV file is empty');
  }
  if (length > kMaxWavBytes) {
    throw const WavFormatException('WAV file is too large');
  }
  // Read with a hard cap even if the file grows after the length check.
  final BytesBuilder builder = BytesBuilder(copy: false);
  int total = 0;
  await for (final List<int> chunk in file.openRead()) {
    total += chunk.length;
    if (total > kMaxWavBytes) {
      throw const WavFormatException('WAV file is too large');
    }
    builder.add(chunk);
  }
  if (total == 0) {
    throw const WavFormatException('WAV file is empty');
  }
  return decodeWavToPcm16kMono(builder.takeBytes());
}
