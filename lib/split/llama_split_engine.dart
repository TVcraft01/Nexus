// Real Llama 3.2 1B GGUF split compute, behind the split lab's model interfaces.
//
// A tiny native helper (native/split_engine, built from a pinned llama.cpp
// source with a layer-range patch) loads only the layers a device owns. Dart
// calls it through FFI inside a worker isolate, so loading weights and running
// a token never block the UI isolate. Only hidden-state tensors and token ids
// cross the isolate boundary; no prompt text or tensor value is logged.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../core/llm.dart' show kLlamaModel, verifyLlmModelFile;
import '../core/on_device_model.dart';
import 'split_models.dart';
import 'split_protocol.dart';

/// Model identity and split constants for Llama 3.2 1B Instruct Q4_K_M.
const String kRealModelLabel = 'Llama 3.2 1B Instruct';
const String kRealModelFile = 'llama-3.2-1b-instruct-q4_k_m.gguf';
final String kRealModelHash = kLlamaModel.sha256;
const String kRealTokenizerHash =
    '2231f06cfd3114fbb90adf9aa65017319f661d8d0458b18dc266c18bff820703';
const int kRealTotalLayers = 16;
const int kRealLayerCut = 8;
const int kRealHiddenDim = 2048;
const int kRealVocabSize = 128256;
const int kRealEosToken = 128009;
const int kRealContextSize = 512;
const int kRealMaxPromptTokens = 64;
const int kRealMaxTokens = 32;
const String kRealDefaultPrompt =
    'Name the capital of France in one short sentence.';

/// Free memory the phone or PC must have before loading its half. The phone
/// holds about 470 MB of weights for the prefix plus KV/compute overhead.
const int kRealPhoneNeedBytes = 650 * 1024 * 1024;
const int kRealPcSuffixNeedBytes = 650 * 1024 * 1024;
const int kRealPcFullNeedBytes = 1300 * 1024 * 1024;

/// Returns the GGUF file the lab should use: an explicit environment path for
/// tests/tools, or the file the model gallery downloads.
Future<File> realSplitModelFile() async {
  final String env =
      (Platform.environment['NEXUS_SPLIT_MODEL_PATH'] ?? '').trim();
  if (env.isNotEmpty) return File(env);
  return OnDeviceModel(choice: OnDeviceModelChoice.llama).file();
}

Future<bool> realSplitModelPresent() async {
  try {
    final File file = await realSplitModelFile();
    // Size and SHA-256, not just existence: the split worker maps this file
    // into native memory and must never load a swapped or edited model.
    return verifyLlmModelFile(
      file,
      kLlamaModel,
      fullHash: true,
      removeOnMismatch: false,
    );
  } catch (_) {
    return false;
  }
}

Future<int?> readMemAvailableBytes() async {
  try {
    final String info = await File('/proc/meminfo').readAsString();
    final RegExpMatch? m = RegExp(
      r'^MemAvailable:\s+(\d+) kB',
      multiLine: true,
    ).firstMatch(info);
    if (m == null) return null;
    return int.parse(m.group(1)!) * 1024;
  } catch (_) {
    return null;
  }
}

Future<void> ensureFreeMemory(int neededBytes) async {
  final int? free = await readMemAvailableBytes();
  if (free == null) return;
  if (free < neededBytes) {
    throw const SplitModelException(
      SplitErrorCode.notEnoughMemory,
      'Not enough free memory to load the model layers. Close other apps and '
      'try again.',
    );
  }
}

int realSplitThreads() {
  // A split run has two processes on one machine in the Linux lab; keep each
  // to 4 threads so the two stages do not oversubscribe the CPU.
  final int cpus = Platform.numberOfProcessors;
  return math.min(4, cpus);
}

// ---------------------------------------------------------------------------
// FFI bindings
// ---------------------------------------------------------------------------

typedef _LoadC = Pointer<Void> Function(
  Pointer<Utf8>,
  Int32,
  Int32,
  Int32,
  Int32,
  Pointer<Utf8>,
  Int,
);
typedef _LoadDart = Pointer<Void> Function(
  Pointer<Utf8>,
  int,
  int,
  int,
  int,
  Pointer<Utf8>,
  int,
);
typedef _HandleC = Int32 Function(Pointer<Void>);
typedef _HandleDart = int Function(Pointer<Void>);
typedef _FreeC = Void Function(Pointer<Void>);
typedef _FreeDart = void Function(Pointer<Void>);
typedef _HandleOut64C = Uint64 Function(Pointer<Void>);
typedef _HandleOut64Dart = int Function(Pointer<Void>);
typedef _TokenizeC = Int32 Function(
  Pointer<Void>,
  Pointer<Utf8>,
  Pointer<Int32>,
  Int32,
  Pointer<Utf8>,
  Int,
);
typedef _TokenizeDart = int Function(
  Pointer<Void>,
  Pointer<Utf8>,
  Pointer<Int32>,
  int,
  Pointer<Utf8>,
  int,
);
typedef _DetokenizeC = Int32 Function(
  Pointer<Void>,
  Pointer<Int32>,
  Int32,
  Pointer<Utf8>,
  Int32,
);
typedef _DetokenizeDart = int Function(
  Pointer<Void>,
  Pointer<Int32>,
  int,
  Pointer<Utf8>,
  int,
);
typedef _PrefillPrefixC = Int32 Function(
  Pointer<Void>,
  Pointer<Int32>,
  Int32,
  Pointer<Float>,
  Int32,
  Pointer<Utf8>,
  Int,
);
typedef _PrefillPrefixDart = int Function(
  Pointer<Void>,
  Pointer<Int32>,
  int,
  Pointer<Float>,
  int,
  Pointer<Utf8>,
  int,
);
typedef _StepPrefixC = Int32 Function(
  Pointer<Void>,
  Int32,
  Int32,
  Pointer<Float>,
  Int32,
  Pointer<Utf8>,
  Int,
);
typedef _StepPrefixDart = int Function(
  Pointer<Void>,
  int,
  int,
  Pointer<Float>,
  int,
  Pointer<Utf8>,
  int,
);
typedef _SuffixPrefillC = Int32 Function(
  Pointer<Void>,
  Pointer<Float>,
  Int32,
  Pointer<Int32>,
  Pointer<Utf8>,
  Int,
);
typedef _SuffixPrefillDart = int Function(
  Pointer<Void>,
  Pointer<Float>,
  int,
  Pointer<Int32>,
  Pointer<Utf8>,
  int,
);
typedef _SuffixStepC = Int32 Function(
  Pointer<Void>,
  Pointer<Float>,
  Int32,
  Pointer<Int32>,
  Pointer<Utf8>,
  Int,
);
typedef _SuffixStepDart = int Function(
  Pointer<Void>,
  Pointer<Float>,
  int,
  Pointer<Int32>,
  Pointer<Utf8>,
  int,
);
typedef _FullPrefillC = Int32 Function(
  Pointer<Void>,
  Pointer<Int32>,
  Int32,
  Pointer<Int32>,
  Pointer<Utf8>,
  Int,
);
typedef _FullPrefillDart = int Function(
  Pointer<Void>,
  Pointer<Int32>,
  int,
  Pointer<Int32>,
  Pointer<Utf8>,
  int,
);
typedef _FullStepC = Int32 Function(
  Pointer<Void>,
  Int32,
  Int32,
  Pointer<Int32>,
  Pointer<Utf8>,
  Int,
);
typedef _FullStepDart = int Function(
  Pointer<Void>,
  int,
  int,
  Pointer<Int32>,
  Pointer<Utf8>,
  int,
);

class _Bindings {
  _Bindings(this.lib)
    : load = lib.lookupFunction<_LoadC, _LoadDart>('nexus_split_load'),
      free = lib.lookupFunction<_FreeC, _FreeDart>('nexus_split_free'),
      reset = lib.lookupFunction<_HandleC, _HandleDart>('nexus_split_reset'),
      layers = lib.lookupFunction<_HandleC, _HandleDart>(
        'nexus_split_model_layers',
      ),
      layerStart = lib.lookupFunction<_HandleC, _HandleDart>(
        'nexus_split_model_layer_start',
      ),
      hidden = lib.lookupFunction<_HandleC, _HandleDart>(
        'nexus_split_model_hidden',
      ),
      vocab = lib.lookupFunction<_HandleC, _HandleDart>(
        'nexus_split_model_vocab',
      ),
      eos = lib.lookupFunction<_HandleC, _HandleDart>('nexus_split_model_eos'),
      modelBytes = lib.lookupFunction<_HandleOut64C, _HandleOut64Dart>(
        'nexus_split_model_bytes',
      ),
      kvBytes = lib.lookupFunction<_HandleOut64C, _HandleOut64Dart>(
        'nexus_split_kv_bytes',
      ),
      tokenize = lib.lookupFunction<_TokenizeC, _TokenizeDart>(
        'nexus_split_tokenize',
      ),
      detokenize = lib.lookupFunction<_DetokenizeC, _DetokenizeDart>(
        'nexus_split_detokenize',
      ),
      prefixPrefill = lib
          .lookupFunction<_PrefillPrefixC, _PrefillPrefixDart>(
            'nexus_split_prefix_prefill',
          ),
      prefixStep = lib.lookupFunction<_StepPrefixC, _StepPrefixDart>(
        'nexus_split_prefix_step',
      ),
      suffixPrefill = lib
          .lookupFunction<_SuffixPrefillC, _SuffixPrefillDart>(
            'nexus_split_suffix_prefill',
          ),
      suffixStep = lib.lookupFunction<_SuffixStepC, _SuffixStepDart>(
        'nexus_split_suffix_step',
      ),
      fullPrefill = lib.lookupFunction<_FullPrefillC, _FullPrefillDart>(
        'nexus_split_full_prefill',
      ),
      fullStep = lib.lookupFunction<_FullStepC, _FullStepDart>(
        'nexus_split_full_step',
      );

  final DynamicLibrary lib;
  final _LoadDart load;
  final _FreeDart free;
  final _HandleDart reset;
  final _HandleDart layers;
  final _HandleDart layerStart;
  final _HandleDart hidden;
  final _HandleDart vocab;
  final _HandleDart eos;
  final _HandleOut64Dart modelBytes;
  final _HandleOut64Dart kvBytes;
  final _TokenizeDart tokenize;
  final _DetokenizeDart detokenize;
  final _PrefillPrefixDart prefixPrefill;
  final _StepPrefixDart prefixStep;
  final _SuffixPrefillDart suffixPrefill;
  final _SuffixStepDart suffixStep;
  final _FullPrefillDart fullPrefill;
  final _FullStepDart fullStep;
}

DynamicLibrary _openLibrary() {
  final String env = (Platform.environment['NEXUS_SPLIT_LIBRARY'] ?? '').trim();
  if (env.isNotEmpty) return DynamicLibrary.open(env);
  if (Platform.isAndroid || Platform.isIOS) {
    return DynamicLibrary.open('libnexus_split.so');
  }
  try {
    return DynamicLibrary.open('libnexus_split.so');
  } catch (_) {
    final Directory exeDir = File(Platform.resolvedExecutable).parent;
    final List<String> candidates = <String>[
      '${exeDir.path}/lib/libnexus_split.so',
      '${Directory.current.path}/build/split_engine_linux/libnexus_split.so',
    ];
    for (final String path in candidates) {
      if (File(path).existsSync()) {
        try {
          return DynamicLibrary.open(path);
        } catch (_) {}
      }
    }
    rethrow;
  }
}

String _takeError(Pointer<Utf8> buf, String fallback) {
  final String text = buf.toDartString().trim();
  return text.isEmpty ? fallback : text;
}

// ---------------------------------------------------------------------------
// Worker isolate
// ---------------------------------------------------------------------------

class _WorkerReply {
  _WorkerReply(this.id, this.ok, this.value);
  final int id;
  final bool ok;
  final Object? value;
}

class LoadResult {
  LoadResult({
    required this.layers,
    required this.layerStart,
    required this.hidden,
    required this.vocab,
    required this.eos,
    required this.bytes,
    this.kvBytes = 0,
  });
  final int layers;
  final int layerStart;
  final int hidden;
  final int vocab;
  final int eos;
  final int bytes;
  final int kvBytes;
}


void _workerMain(List<Object?> args) {
  // Isolates do not inherit the main isolate's print hook. Suppress worker
  // print output instead of letting it reach the platform log unredacted.
  runZonedGuarded(
    () => _workerMainBody(args),
    (Object error, StackTrace stackTrace) {},
    zoneSpecification: ZoneSpecification(
      print: (Zone self, ZoneDelegate parent, Zone zone, String line) {},
    ),
  );
}

void _workerMainBody(List<Object?> args) {
  final SendPort handshake = args[0] as SendPort;
  final SendPort replyPort = args[1] as SendPort;
  final ReceivePort commands = ReceivePort();
  handshake.send(commands.sendPort);
  _Bindings? bindings;
  Pointer<Void>? handle;

  void disposeHandle() {
    if (handle != null && handle != nullptr && bindings != null) {
      bindings!.free(handle!);
    }
    handle = null;
  }

  commands.listen((Object? message) {
    final List<Object?> msg = message as List<Object?>;
    final int id = msg[0] as int;
    final String op = msg[1] as String;
    try {
      if (op == 'quit') {
        disposeHandle();
        replyPort.send(_WorkerReply(id, true, null));
        commands.close();
        return;
      }
      if (bindings == null) {
        try {
          bindings = _Bindings(_openLibrary());
        } catch (_) {
          throw const SplitModelException(
            SplitErrorCode.nativeUnavailable,
            'The Llama split engine is not available in this build.',
          );
        }
      }
      final _Bindings b = bindings!;
      switch (op) {
        case 'load':
          disposeHandle();
          final String path = msg[2] as String;
          final int layerStart = msg[3] as int;
          final int layerEnd = msg[4] as int;
          final int nCtx = msg[5] as int;
          final int threads = msg[6] as int;
          final Pointer<Utf8> err = calloc<Uint8>(512).cast<Utf8>();
          try {
            final Pointer<Utf8> cPath = path.toNativeUtf8();
            final Pointer<Void> h = b.load(
              cPath,
              layerStart,
              layerEnd,
              nCtx,
              threads,
              err,
              512,
            );
            calloc.free(cPath);
            if (h == nullptr) {
              throw SplitModelException(
                SplitErrorCode.modelLoadFailed,
                _takeError(err, 'The model file could not be loaded.'),
              );
            }
            handle = h;
            replyPort.send(
              _WorkerReply(id, true, <String, Object?>{
                'layers': b.layers(h),
                'layerStart': b.layerStart(h),
                'hidden': b.hidden(h),
                'vocab': b.vocab(h),
                'eos': b.eos(h),
                'bytes': b.modelBytes(h),
                'kvBytes': b.kvBytes(h),
              }),
            );
          } finally {
            calloc.free(err);
          }
          return;
        case 'reset':
          if (b.reset(handle!) != 0) {
            throw const SplitModelException(
              SplitErrorCode.stageError,
              'The model context could not be reset.',
            );
          }
          replyPort.send(_WorkerReply(id, true, null));
          return;
        case 'tokenize':
          {
            final String text = msg[2] as String;
            final int maxTokens = msg[3] as int;
            final Pointer<Utf8> cText = text.toNativeUtf8();
            final Pointer<Int32> out = calloc<Int32>(maxTokens);
            final Pointer<Utf8> err = calloc<Uint8>(512).cast<Utf8>();
            try {
              final int n = b.tokenize(handle!, cText, out, maxTokens, err, 512);
              if (n < 0) {
                throw SplitModelException(
                  SplitErrorCode.modelLoadFailed,
                  _takeError(err, 'The prompt could not be tokenized.'),
                );
              }
              final List<int> ids = <int>[
                for (int i = 0; i < n; i++) out[i],
              ];
              replyPort.send(_WorkerReply(id, true, ids));
            } finally {
              calloc.free(cText);
              calloc.free(out);
              calloc.free(err);
            }
            return;
          }
        case 'detokenize':
          {
            final List<int> ids = (msg[2] as List<Object?>).cast<int>();
            final int cap = msg[3] as int;
            final Pointer<Int32> cIds = calloc<Int32>(math.max(1, ids.length));
            final Pointer<Utf8> out = calloc<Uint8>(cap).cast<Utf8>();
            try {
              for (int i = 0; i < ids.length; i++) {
                cIds[i] = ids[i];
              }
              final int n = b.detokenize(
                handle!,
                cIds,
                ids.length,
                out,
                cap,
              );
              if (n < 0) {
                throw const SplitModelException(
                  SplitErrorCode.stageError,
                  'The answer could not be decoded.',
                );
              }
              final Uint8List bytes = Uint8List.fromList(
                out.cast<Uint8>().asTypedList(n).toList(),
              );
              replyPort.send(
                _WorkerReply(
                  id,
                  true,
                  utf8.decode(bytes, allowMalformed: true),
                ),
              );
            } finally {
              calloc.free(cIds);
              calloc.free(out);
            }
            return;
          }
        case 'prefixPrefill':
          {
            final int hidden = b.hidden(handle!);
            final List<int> tokens = (msg[2] as List<Object?>).cast<int>();
            final int rows = msg[3] as int;
            final Pointer<Int32> cTok = calloc<Int32>(math.max(1, tokens.length));
            final Pointer<Float> out = calloc<Float>(rows * hidden);
            final Pointer<Utf8> err = calloc<Uint8>(512).cast<Utf8>();
            try {
              for (int i = 0; i < tokens.length; i++) {
                cTok[i] = tokens[i];
              }
              final int r = b.prefixPrefill(
                handle!,
                cTok,
                tokens.length,
                out,
                rows,
                err,
                512,
              );
              if (r < 0) {
                throw SplitModelException(
                  SplitErrorCode.stageError,
                  _takeError(err, 'The phone stage could not run the prompt.'),
                );
              }
              final Float32List values = Float32List(r * hidden);
              values.setAll(0, out.asTypedList(r * hidden));
              replyPort.send(_WorkerReply(id, true, values));
            } finally {
              calloc.free(cTok);
              calloc.free(out);
              calloc.free(err);
            }
            return;
          }
        case 'prefixStep':
          {
            final int hidden = b.hidden(handle!);
            final int token = msg[2] as int;
            final int pos = msg[3] as int;
            final Pointer<Float> out = calloc<Float>(hidden);
            final Pointer<Utf8> err = calloc<Uint8>(512).cast<Utf8>();
            try {
              final int r = b.prefixStep(
                handle!,
                token,
                pos,
                out,
                1,
                err,
                512,
              );
              if (r < 0) {
                throw SplitModelException(
                  SplitErrorCode.stageError,
                  _takeError(err, 'The phone stage could not run a token.'),
                );
              }
              final Float32List values = Float32List(hidden);
              values.setAll(0, out.asTypedList(hidden));
              replyPort.send(_WorkerReply(id, true, values));
            } finally {
              calloc.free(out);
              calloc.free(err);
            }
            return;
          }
        case 'suffixPrefill':
        case 'suffixStep':
          {
            final Float32List values = msg[2] as Float32List;
            final int rows = op == 'suffixPrefill' ? (msg[3] as int) : 1;
            final int pos = op == 'suffixStep' ? (msg[3] as int) : 0;
            final Pointer<Float> input = calloc<Float>(values.length);
            final Pointer<Int32> outTok = calloc<Int32>(1);
            final Pointer<Utf8> err = calloc<Uint8>(512).cast<Utf8>();
            try {
              input.asTypedList(values.length).setAll(0, values);
              final int rc = op == 'suffixPrefill'
                  ? b.suffixPrefill(handle!, input, rows, outTok, err, 512)
                  : b.suffixStep(handle!, input, pos, outTok, err, 512);
              if (rc != 0) {
                throw SplitModelException(
                  SplitErrorCode.stageError,
                  _takeError(err, 'The PC stage could not run the request.'),
                );
              }
              replyPort.send(_WorkerReply(id, true, outTok.value));
            } finally {
              calloc.free(input);
              calloc.free(outTok);
              calloc.free(err);
            }
            return;
          }
        case 'fullPrefill':
        case 'fullStep':
          {
            final Pointer<Int32> outTok = calloc<Int32>(1);
            final Pointer<Utf8> err = calloc<Uint8>(512).cast<Utf8>();
            if (op == 'fullPrefill') {
              final List<int> tokens = (msg[2] as List<Object?>).cast<int>();
              final Pointer<Int32> cTok = calloc<Int32>(
                math.max(1, tokens.length),
              );
              try {
                for (int i = 0; i < tokens.length; i++) {
                  cTok[i] = tokens[i];
                }
                final int rc = b.fullPrefill(
                  handle!,
                  cTok,
                  tokens.length,
                  outTok,
                  err,
                  512,
                );
                if (rc != 0) {
                  throw SplitModelException(
                    SplitErrorCode.stageError,
                    _takeError(err, 'The model could not run the prompt.'),
                  );
                }
                replyPort.send(_WorkerReply(id, true, outTok.value));
              } finally {
                calloc.free(cTok);
                calloc.free(outTok);
                calloc.free(err);
              }
            } else {
              final int token = msg[2] as int;
              final int pos = msg[3] as int;
              try {
                final int rc = b.fullStep(
                  handle!,
                  token,
                  pos,
                  outTok,
                  err,
                  512,
                );
                if (rc != 0) {
                  throw SplitModelException(
                    SplitErrorCode.stageError,
                    _takeError(err, 'The model could not run a token.'),
                  );
                }
                replyPort.send(_WorkerReply(id, true, outTok.value));
              } finally {
                calloc.free(outTok);
                calloc.free(err);
              }
            }
            return;
          }
        default:
          throw StateError('unknown worker op $op');
      }
    } catch (error) {
      if (error is SplitModelException) {
        replyPort.send(_WorkerReply(id, false, <String, String>{
          'code': error.code,
          'message': error.message,
        }));
      } else {
        replyPort.send(_WorkerReply(id, false, <String, String>{
          'code': SplitErrorCode.modelLoadFailed,
          'message': 'The Llama split engine stopped.',
        }));
      }
    }
  });
}

/// One worker isolate holding one loaded layer range (prefix, suffix or full).
class LlamaSplitWorker {
  LlamaSplitWorker._(this._isolate, this._incoming, this._reply);

  final Isolate _isolate;
  final ReceivePort _incoming;
  final SendPort _reply;
  final Map<int, Completer<Object?>> _pending = <int, Completer<Object?>>{};
  int _nextId = 1;
  bool _closed = false;
  LoadResult? _meta;

  LoadResult? get meta => _meta;

  static Future<LlamaSplitWorker> spawn() async {
    final ReceivePort incoming = ReceivePort();
    final ReceivePort handshake = ReceivePort();
    final Isolate isolate = await Isolate.spawn<List<Object?>>(
      _workerMain,
      <Object?>[handshake.sendPort, incoming.sendPort],
      errorsAreFatal: false,
    );
    final SendPort workerPort = await handshake.first.timeout(
      const Duration(seconds: 10),
    ) as SendPort;
    handshake.close();
    final LlamaSplitWorker worker = LlamaSplitWorker._(
      isolate,
      incoming,
      workerPort,
    );
    incoming.listen((Object? raw) {
      if (raw is! _WorkerReply) return;
      final Completer<Object?>? c = worker._pending.remove(raw.id);
      if (c == null || c.isCompleted) return;
      if (raw.ok) {
        c.complete(raw.value);
      } else if (raw.value is Map) {
        final Map<Object?, Object?> m = raw.value as Map<Object?, Object?>;
        c.completeError(
          SplitModelException(
            (m['code'] as String?) ?? SplitErrorCode.modelLoadFailed,
            (m['message'] as String?) ?? 'The Llama split engine stopped.',
          ),
        );
      } else {
        c.completeError(
          const SplitModelException(
            SplitErrorCode.modelLoadFailed,
            'The Llama split engine stopped.',
          ),
        );
      }
    });
    return worker;
  }

  Future<Object?> _call(String op, List<Object?> args) async {
    if (_closed) {
      throw const SplitModelException(
        SplitErrorCode.disconnected,
        'The Llama split engine is closed.',
      );
    }
    final int id = _nextId++;
    final Completer<Object?> c = Completer<Object?>();
    _pending[id] = c;
    _reply.send(<Object?>[id, op, ...args]);
    return c.future;
  }

  Future<LoadResult> load({
    required String path,
    required int layerStart,
    required int layerEnd,
    int nCtx = kRealContextSize,
    int threads = 4,
  }) async {
    final Object? result = await _call('load', <Object?>[
      path,
      layerStart,
      layerEnd,
      nCtx,
      threads,
    ]);
    final Map<Object?, Object?> m = result! as Map<Object?, Object?>;
    final LoadResult meta = LoadResult(
      layers: (m['layers']! as num).toInt(),
      layerStart: (m['layerStart']! as num).toInt(),
      hidden: (m['hidden']! as num).toInt(),
      vocab: (m['vocab']! as num).toInt(),
      eos: (m['eos']! as num).toInt(),
      bytes: (m['bytes']! as num).toInt(),
      kvBytes: ((m['kvBytes'] as num?) ?? 0).toInt(),
    );
    _meta = meta;
    return meta;
  }

  Future<void> reset() async => _call('reset', const <Object?>[]);

  Future<List<int>> tokenize(String prompt, {int maxTokens = kRealMaxPromptTokens}) async {
    final Object? r = await _call('tokenize', <Object?>[prompt, maxTokens]);
    return (r! as List<Object?>).cast<int>();
  }

  Future<String> detokenize(List<int> tokens) async {
    final Object? r = await _call('detokenize', <Object?>[
      tokens,
      4096,
    ]);
    return r! as String;
  }

  Future<Float32List> prefixPrefill(List<int> tokens, int hidden) async {
    final Object? r = await _call('prefixPrefill', <Object?>[
      tokens,
      tokens.length,
    ]);
    return r! as Float32List;
  }

  Future<Float32List> prefixStep(int token, int pos) async {
    final Object? r = await _call('prefixStep', <Object?>[token, pos]);
    return r! as Float32List;
  }

  Future<int> suffixPrefill(Float32List rows, int nRows) async {
    final Object? r = await _call('suffixPrefill', <Object?>[rows, nRows]);
    return r! as int;
  }

  Future<int> suffixStep(Float32List hidden, int pos) async {
    final Object? r = await _call('suffixStep', <Object?>[hidden, pos]);
    return r! as int;
  }

  Future<int> fullPrefill(List<int> tokens) async {
    final Object? r = await _call('fullPrefill', <Object?>[tokens]);
    return r! as int;
  }

  Future<int> fullStep(int token, int pos) async {
    final Object? r = await _call('fullStep', <Object?>[token, pos]);
    return r! as int;
  }

  Future<void> dispose() async {
    if (_closed) return;
    try {
      await _call('quit', const <Object?>[]).timeout(const Duration(seconds: 2));
    } catch (_) {}
    _closed = true;
    for (final Completer<Object?> c in _pending.values) {
      if (!c.isCompleted) {
        c.completeError(
          const SplitModelException(
            SplitErrorCode.disconnected,
            'The Llama split engine is closed.',
          ),
        );
      }
    }
    _pending.clear();
    _incoming.close();
    _isolate.kill(priority: Isolate.immediate);
  }
}

// ---------------------------------------------------------------------------
// Model adapters
// ---------------------------------------------------------------------------

/// The phone half: Llama 3.2 1B tokenizer, embedding and layers 0-7.
class LlamaSplitPrefix implements SplitPrefixCompute {
  LlamaSplitPrefix(this.worker);

  final LlamaSplitWorker worker;

  @override
  String get modelHash => kRealModelHash;

  @override
  String get tokenizerHash => kRealTokenizerHash;

  @override
  int get layerCut => kRealLayerCut;

  @override
  int get totalLayers => kRealTotalLayers;

  @override
  int get hiddenDim => kRealHiddenDim;

  @override
  int get vocabSize => kRealVocabSize;

  @override
  SplitTensor specTensor() =>
      SplitTensor(<int>[hiddenDim], Float32List(hiddenDim));

  int get loadedBytes => worker.meta?.bytes ?? 0;
  int get loadedKvBytes => worker.meta?.kvBytes ?? 0;

  @override
  Future<List<int>> tokenize(String prompt) async =>
      worker.tokenize(prompt, maxTokens: kRealMaxPromptTokens);

  @override
  Future<List<Float32List>> hiddenForPrompt(List<int> tokens) async {
    final Float32List flat = await worker.prefixPrefill(
      tokens,
      tokens.length,
    );
    if (flat.length != tokens.length * hiddenDim) {
      throw const SplitModelException(
        SplitErrorCode.tensorMismatch,
        'The phone stage returned the wrong hidden-state shape.',
      );
    }
    return <Float32List>[
      for (int r = 0; r < tokens.length; r++)
        Float32List.sublistView(
          flat,
          r * hiddenDim,
          (r + 1) * hiddenDim,
        ),
    ];
  }

  @override
  Future<Float32List> hiddenForToken(int token, int pos) async {
    final Float32List h = await worker.prefixStep(token, pos);
    if (h.length != hiddenDim) {
      throw const SplitModelException(
        SplitErrorCode.tensorMismatch,
        'The phone stage returned the wrong hidden-state shape.',
      );
    }
    return h;
  }

  @override
  Future<List<int>?> runOneDevice(
    List<int> tokens, {
    required int maxTokens,
  }) async => null;

  @override
  Future<void> reset() async => worker.reset();

  @override
  Future<String> detokenize(List<int> tokens) async =>
      worker.detokenize(tokens);

  @override
  Future<void> dispose() async => worker.dispose();
}

/// The PC half: Llama 3.2 1B layers 8-15, final norm, output head and sampling.
class LlamaSplitSuffix implements SplitSuffixCompute {
  LlamaSplitSuffix(this.worker);

  final LlamaSplitWorker worker;

  @override
  String get modelHash => kRealModelHash;

  @override
  String get tokenizerHash => kRealTokenizerHash;

  @override
  int get layerCut => kRealLayerCut;

  @override
  int get totalLayers => kRealTotalLayers;

  @override
  int get hiddenDim => kRealHiddenDim;

  @override
  int get vocabSize => kRealVocabSize;

  @override
  int get eosToken => kRealEosToken;

  int get loadedBytes => worker.meta?.bytes ?? 0;
  int get loadedKvBytes => worker.meta?.kvBytes ?? 0;

  @override
  Future<void> reset() async => worker.reset();

  @override
  Future<int> samplePrefill(List<Float32List> rows) async {
    final Float32List flat = Float32List(rows.length * hiddenDim);
    for (int r = 0; r < rows.length; r++) {
      flat.setRange(r * hiddenDim, (r + 1) * hiddenDim, rows[r]);
    }
    return worker.suffixPrefill(flat, rows.length);
  }

  @override
  Future<int> sampleStep(Float32List hidden, int pos) async =>
      worker.suffixStep(hidden, pos);

  @override
  Future<void> dispose() async => worker.dispose();
}

/// One-device Llama 3.2 1B run on the PC, used for the baseline.
class LlamaSplitFull {
  LlamaSplitFull(this.worker);

  final LlamaSplitWorker worker;

  int get loadedBytes => worker.meta?.bytes ?? 0;
  int get loadedKvBytes => worker.meta?.kvBytes ?? 0;

  Future<List<int>> generate(
    String prompt, {
    int maxTokens = kRealMaxTokens,
    void Function(String phase, int tokens)? onProgress,
  }) async {
    await worker.reset();
    final List<int> tokens = await worker.tokenize(
      prompt,
      maxTokens: kRealMaxPromptTokens,
    );
    onProgress?.call('prefilling', 0);
    final int first = await worker.fullPrefill(tokens);
    final List<int> out = <int>[first];
    onProgress?.call('generating', 1);
    if (first == kRealEosToken) return out;
    final int promptLen = tokens.length;
    while (out.length < maxTokens) {
      final int pos = promptLen + out.length - 1;
      final int next = await worker.fullStep(out.last, pos);
      out.add(next);
      onProgress?.call('generating', out.length);
      if (next == kRealEosToken) break;
    }
    return out;
  }

  Future<String> detokenize(List<int> tokens) async =>
      worker.detokenize(tokens);

  Future<void> dispose() async => worker.dispose();
}
