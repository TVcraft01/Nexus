// The local bridge to the Rust split core on the PC.
//
// The PC app still owns pairing, permissions, the shared iroh endpoint (UDP
// 51823) and every screen. For each inbound split connection it forwards raw
// iroh pipe bytes to `nexus-core` over a small binary record pipe; the core
// identifies the peer, owns the sealed protocol and stage state, runs the PC
// layers and sends sealed frame bytes back. If the binary is missing, the
// caller falls back to the existing Dart stage. Nothing here logs a key, a
// prompt, a token or a tensor.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

/// Which PC stage engine to prefer.
enum SplitEnginePreference {
  /// Rust core when the binary exists, Dart stage otherwise (the default).
  auto,

  /// Require the Rust core; a missing binary is treated as an error.
  rust,

  /// Force the original Dart stage (used by the old-path comparison).
  dart,
}

/// Reads `NEXUS_SPLIT_ENGINE`: `dart` forces the old path, `rust` requires the
/// binary, anything else is `auto`.
SplitEnginePreference splitEnginePreferenceFromEnvironment([
  Map<String, String>? environment,
]) {
  final String raw =
      ((environment ?? Platform.environment)['NEXUS_SPLIT_ENGINE'] ?? '')
          .trim()
          .toLowerCase();
  switch (raw) {
    case 'dart':
    case 'flutter':
      return SplitEnginePreference.dart;
    case 'rust':
    case 'core':
      return SplitEnginePreference.rust;
    default:
      return SplitEnginePreference.auto;
  }
}

/// Finds the `nexus-core` binary beside the PC app, in the build folder, or at
/// an explicit [NEXUS_CORE_BIN] path. Returns null when it is missing.
String? resolveRustCoreBinary({
  Map<String, String>? environment,
  String? executablePath,
  String? currentDirectory,
}) {
  final Map<String, String> env = environment ?? Platform.environment;
  final String exeSuffix = Platform.isWindows ? '.exe' : '';
  final String explicit = (env['NEXUS_CORE_BIN'] ?? '').trim();
  if (explicit.isNotEmpty) {
    return _isFile(explicit) ? explicit : null;
  }
  final String exe =
      executablePath ?? Platform.resolvedExecutable;
  final Directory exeDir = File(exe).parent;
  final String cwd = currentDirectory ?? Directory.current.path;
  final List<String> candidates = <String>[
    '${exeDir.path}/nexus-core$exeSuffix',
    '${exeDir.path}/lib/nexus-core$exeSuffix',
    '${exeDir.path}/build/nexus_core/nexus-core$exeSuffix',
    '$cwd/build/nexus_core/nexus-core$exeSuffix',
    '$cwd/nexus_core/target/release/nexus-core$exeSuffix',
    '$cwd/nexus_core/target/debug/nexus-core$exeSuffix',
  ];
  for (final String candidate in candidates) {
    if (_isFile(candidate)) return candidate;
  }
  return null;
}

bool _isFile(String path) {
  try {
    return FileSystemEntity.typeSync(path) == FileSystemEntityType.file;
  } catch (_) {
    return false;
  }
}

/// Bridge record types, matching `nexus_core/src/bridge.rs`.
const int kRustRecordInit = 0x10;
const int kRustRecordOpen = 0x11;
const int kRustRecordData = 0x12;
const int kRustRecordPermission = 0x13;
const int kRustRecordClose = 0x14;
const int kRustRecordOutData = 0x21;
const int kRustRecordOutClose = 0x22;

/// A bridge record is one split frame or one 64 KiB iroh chunk plus a header.
const int kRustMaxRecordBytes = 1024 * 1024 + 64 * 1024;

/// One decoded bridge record.
class RustCoreRecord {
  const RustCoreRecord(this.kind, this.body);

  final int kind;
  final Uint8List body;
}

/// Splits the core's stdout byte stream into bridge records.
class RustCoreRecordDecoder {
  final BytesBuilder _buffer = BytesBuilder(copy: false);

  void add(List<int> chunk) {
    if (_buffer.length + chunk.length > kRustMaxRecordBytes + 5) {
      _buffer.clear();
      throw const FormatException('rust core record too large');
    }
    _buffer.add(chunk);
  }

  RustCoreRecord? takeRecord() {
    final Uint8List bytes = _buffer.toBytes();
    if (bytes.length < 4) return null;
    final int length = ByteData.sublistView(bytes, 0, 4).getUint32(0);
    if (length == 0 || length > kRustMaxRecordBytes) {
      _buffer.clear();
      throw const FormatException('rust core record length');
    }
    if (bytes.length < 4 + length) {
      _buffer.clear();
      _buffer.add(bytes);
      return null;
    }
    final Uint8List kindAndBody = Uint8List.fromList(
      bytes.sublist(4, 4 + length),
    );
    final Uint8List rest = Uint8List.fromList(bytes.sublist(4 + length));
    _buffer.clear();
    if (rest.isNotEmpty) _buffer.add(rest);
    return RustCoreRecord(
      kindAndBody[0],
      Uint8List.fromList(kindAndBody.sublist(1)),
    );
  }
}

/// One event from the Rust core for a bridge connection.
class RustCoreEvent {
  const RustCoreEvent.data(this.connectionId, this.data) : closed = false;
  const RustCoreEvent.closed(this.connectionId)
    : data = null,
      closed = true;

  final int connectionId;
  final Uint8List? data;
  final bool closed;
}

/// Startup config sent once to `nexus-core bridge`.
class RustCoreInit {
  const RustCoreInit({
    this.modelPath,
    this.layerStart = 8,
    this.layerEnd = 16,
    this.context = 512,
    this.threads = 4,
  });

  final String? modelPath;
  final int layerStart;
  final int layerEnd;
  final int context;
  final int threads;

  Map<String, Object?> toJson() => <String, Object?>{
    'modelPath': modelPath,
    'layerStart': layerStart,
    'layerEnd': layerEnd,
    'context': context,
    'threads': threads,
  };
}

/// One paired peer's split key and current permission, sent on open.
class RustCoreCandidate {
  const RustCoreCandidate({
    required this.peerId,
    required this.key,
    required this.allowed,
  });

  final String peerId;
  final List<int> key;
  final bool allowed;
}

/// The local `nexus-core bridge` process.
class RustCoreBridge {
  RustCoreBridge._(this._process) {
    _outSub = _process.stdout.listen(
      _onStdout,
      onError: (Object _) => unawaited(_finish()),
      onDone: () => unawaited(_finish()),
      cancelOnError: false,
    );
    _errSub = _process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((String line) {
          // The core prints fixed codes only, never a key, prompt or tensor.
          if (line.startsWith('NEXUS core:')) debugPrint(line);
        });
    unawaited(_process.exitCode.then((_) => _finish()));
  }

  final Process _process;
  final RustCoreRecordDecoder _decoder = RustCoreRecordDecoder();
  final StreamController<RustCoreEvent> _events =
      StreamController<RustCoreEvent>.broadcast();
  late final StreamSubscription<List<int>> _outSub;
  late final StreamSubscription<String> _errSub;
  bool _disposed = false;
  bool _finished = false;

  Stream<RustCoreEvent> get events => _events.stream;

  static Future<RustCoreBridge> start({
    required String binary,
    required RustCoreInit init,
  }) async {
    final Process process = await Process.start(binary, const <String>[
      'bridge',
    ]);
    final RustCoreBridge bridge = RustCoreBridge._(process);
    bridge.sendInit(init);
    return bridge;
  }

  void sendInit(RustCoreInit init) {
    _write(kRustRecordInit, utf8.encode(jsonEncode(init.toJson())));
  }

  void sendOpen(int connectionId, List<RustCoreCandidate> candidates) {
    final Uint8List header = _connectionHeader(connectionId);
    final List<int> json = utf8.encode(
      jsonEncode(<String, Object?>{
        'candidates': <Map<String, Object?>>[
          for (final RustCoreCandidate candidate in candidates)
            <String, Object?>{
              'peerId': candidate.peerId,
              'key': base64Encode(candidate.key),
              'allowed': candidate.allowed,
            },
        ],
      }),
    );
    _write(kRustRecordOpen, Uint8List.fromList(<int>[...header, ...json]));
  }

  void sendData(int connectionId, List<int> chunk) {
    final Uint8List header = _connectionHeader(connectionId);
    _write(kRustRecordData, Uint8List.fromList(<int>[...header, ...chunk]));
  }

  void sendPermission(int connectionId, String peerId, bool allowed) {
    final Uint8List header = _connectionHeader(connectionId);
    _write(
      kRustRecordPermission,
      Uint8List.fromList(<int>[
        ...header,
        ...utf8.encode(peerId),
        allowed ? 1 : 0,
      ]),
    );
  }

  void sendClose(int connectionId) {
    _write(kRustRecordClose, _connectionHeader(connectionId));
  }

  Uint8List _connectionHeader(int connectionId) {
    final Uint8List out = Uint8List(4);
    ByteData.sublistView(out).setUint32(0, connectionId);
    return out;
  }

  void _write(int kind, List<int> body) {
    if (_disposed || _finished) return;
    final int length = body.length + 1;
    final Uint8List record = Uint8List(4 + length);
    ByteData.sublistView(record).setUint32(0, length);
    record[4] = kind;
    record.setRange(5, record.length, body);
    try {
      _process.stdin.add(record);
    } catch (_) {
      unawaited(_finish());
    }
  }

  void _onStdout(List<int> chunk) {
    if (_disposed) return;
    try {
      _decoder.add(chunk);
      while (true) {
        final RustCoreRecord? record = _decoder.takeRecord();
        if (record == null) return;
        if (record.kind == kRustRecordOutData && record.body.length >= 4) {
          final int connId = ByteData.sublistView(
            record.body,
            0,
            4,
          ).getUint32(0);
          _events.add(
            RustCoreEvent.data(
              connId,
              Uint8List.fromList(record.body.sublist(4)),
            ),
          );
        } else if (record.kind == kRustRecordOutClose &&
            record.body.length >= 4) {
          final int connId = ByteData.sublistView(
            record.body,
            0,
            4,
          ).getUint32(0);
          _events.add(RustCoreEvent.closed(connId));
        }
      }
    } on FormatException {
      unawaited(_finish());
    }
  }

  Future<void> _finish() async {
    if (_finished || _disposed) return;
    _finished = true;
    if (!_events.isClosed) await _events.close();
  }

  @visibleForTesting
  bool get isRunning => !_finished && !_disposed;

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _finished = true;
    try {
      await _process.stdin.close();
    } catch (_) {}
    try {
      _process.kill();
    } catch (_) {}
    await _outSub.cancel();
    await _errSub.cancel();
    if (!_events.isClosed) await _events.close();
  }
}
