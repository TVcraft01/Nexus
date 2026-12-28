// The on-device model: a small language model that runs *inside* Nexus — in
// this process, on this device, through llama.cpp. No server, no cloud, no
// account, no network once the model file is here. This is the brain the
// assistant already knows how to talk to (the same seam Ollama fills on a
// desktop and the tiny-model channel fills on a phone), with a real model
// behind it.
//
// Three jobs, and nothing else:
//   * keep a model file — fetch it once from a pinned URL, prove the bytes are
//     the file we asked for (sha256), cache it, never fetch it twice;
//   * run it — load lazily on the first question, unload when idle so a phone
//     is not holding weights nobody is using;
//   * pick the right one — the small model on a phone, the larger one on a
//     machine that can afford it: one rule, stated once, in [modelForDevice].
//
// Everything about *how* a model is run lives behind [LlmRuntime], so the
// decisions that matter here — laziness, the idle unload, the serial queue,
// the download-and-verify — are provable in tests with no native library and
// no model file. Guards: test/llm_test.dart.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugPrint, defaultTargetPlatform, visibleForTesting;
import 'package:llamadart/llamadart.dart';
import 'package:path_provider/path_provider.dart';

import 'brain.dart' show ChatTurn;
import 'chat_limits.dart' show boundChatTurns;

/// One model file Nexus can run: what it is called, exactly where it comes
/// from, and the hash that proves the download is that exact file.
///
/// [url] is pinned to a commit, not a branch: `main` on a model hub can move
/// under us, and a hash pins the bytes but says nothing about *where* they
/// came from — together they mean the same file, from the same place, every
/// time. [bytes] is what the download reports against; [sha256] is what makes
/// a truncated or swapped file a failed download instead of a model.
class LlmModel {
  final String name;
  final String url;
  final String sha256;
  final int bytes;

  const LlmModel({
    required this.name,
    required this.url,
    required this.sha256,
    required this.bytes,
  });

  /// What the user sees where the model is named — brand, size class, and the
  /// quantization, because "0.5b" alone does not say what runs.
  String get label => name
      .replaceFirst('-instruct-', ' ')
      .replaceFirst('q4_k_m', 'q4')
      .replaceFirst('qwen2.5-', 'Qwen2.5 ');

  /// Megabytes, rounded — for logs and status lines, never for a decision.
  int get megabytes => (bytes + 1024 * 1024 - 1) ~/ (1024 * 1024);
}

/// True when [name] is a plain model file stem, never a path. A model file is
/// `<models dir>/<name>.gguf`; dots, slashes, traversal and control characters
/// in the name would let a catalog entry write outside that folder.
bool isSafeModelFileName(String name) {
  if (name.isEmpty || name.length > 128) return false;
  if (name == '.' || name == '..' || name.startsWith('.')) return false;
  if (name.contains('..')) return false;
  return RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$').hasMatch(name);
}

/// True when a GGUF model header can be read from [path]: the 4-byte `GGUF`
/// magic, a supported format version (1-3), a non-zero sane tensor count and a
/// bounded metadata count. Arbitrary bytes are not a model and must never reach
/// the loader, even if a test or a bad pin happened to match their hash.
bool isValidGgufHeaderSync(String path) {
  RandomAccessFile? raf;
  try {
    raf = File(path).openSync(mode: FileMode.read);
    final List<int> head = raf.readSync(24);
    if (head.length != 24) return false;
    if (head[0] != 0x47 || head[1] != 0x47 ||
        head[2] != 0x55 || head[3] != 0x46) {
      return false;
    }
    final ByteData view = ByteData.sublistView(Uint8List.fromList(head));
    final int version = view.getUint32(4, Endian.little);
    if (version < 1 || version > 3) return false;
    final int tensors = view.getUint64(8, Endian.little);
    final int metadata = view.getUint64(16, Endian.little);
    if (tensors == 0 || tensors > 1000000) return false;
    if (metadata > 1000000) return false;
    return true;
  } on Object {
    return false;
  } finally {
    try {
      raf?.closeSync();
    } catch (_) {}
  }
}

/// True when [path] contains no `..` segment and no NUL byte, so a models
/// folder or name cannot escape upwards with a traversal path.
bool isSafeModelPath(String path) {
  if (path.isEmpty || path.contains('\u0000')) return false;
  for (final String part in path.split(RegExp(r'[/\\]'))) {
    if (part == '..') return false;
  }
  return true;
}

/// A directory that is a real directory (not a link) and is not writable by
/// group or others. A models folder another local user can write is not a
/// place a verified model can be trusted from.
bool isPrivateModelDirectorySync(String path) {
  try {
    if (!isSafeModelPath(path)) return false;
    final FileSystemEntityType type = FileSystemEntity.typeSync(
      path,
      followLinks: false,
    );
    if (type != FileSystemEntityType.directory) return false;
    if (!Platform.isLinux && !Platform.isAndroid) return true;
    final int mode = FileStat.statSync(path).mode & 0x1ff;
    return (mode & 0x012) == 0;
  } on Object {
    return false;
  }
}

/// How many bytes must stay free besides the model itself: one small page of
/// headroom for filesystem metadata and the app while the fetch runs.
const int kModelDownloadHeadroomBytes = 16 * 1024 * 1024;

Future<int?> _availableModelSpaceBytes(String directory) async {
  final Future<int?> Function(String)? probe = Llm.debugFreeSpaceProbe;
  if (probe != null) {
    try {
      return await probe(directory);
    } on Object {
      return null;
    }
  }
  if (!Platform.isLinux && !Platform.isAndroid && !Platform.isMacOS) {
    return null;
  }
  try {
    final ProcessResult result = Process.runSync('df', <String>['-Pk', directory]);
    if (result.exitCode != 0) return null;
    final List<String> lines = (result.stdout as String)
        .split('\n')
        .where((String l) => l.trim().isNotEmpty)
        .toList();
    if (lines.length < 2) return null;
    final List<String> parts = lines.last.trim().split(RegExp(r'\s+'));
    if (parts.length < 4) return null;
    final int? kb = int.tryParse(parts[3]);
    if (kb == null || kb < 0) return null;
    return kb * 1024;
  } on Object {
    return null;
  }
}

/// The fixed chat template Nexus applies, chosen by the model file name. A GGUF
/// carries its own `tokenizer.chat_template`, and a model file from anywhere
/// else could use that metadata to add instructions or roles. These templates
/// are constants in the app and replace the model metadata at load time.
const String kNexusChatMlTemplate =
    "{% for message in messages %}{{ '<|im_start|>' + message['role'] + '\\n' + "
    "message['content'] + '<|im_end|>\\n' }}{% endfor %}{% if add_generation_prompt "
    "%}{{ '<|im_start|>assistant\\n' }}{% endif %}";

const String kNexusLlama3Template =
    "{% for message in messages %}{{ '<|start_header_id|>' + message['role'] + "
    "'<|end_header_id|>\\n\\n' + message['content'] + '<|eot_id|>' }}{% endfor "
    "%}{% if add_generation_prompt %}{{ '<|start_header_id|>assistant<|end_header_id|>\\n\\n' "
    "}}{% endif %}";

/// Template for [modelPath], ignoring anything in the model file itself.
String fixedChatTemplateForModelPath(String modelPath) {
  final String name = modelPath.split(RegExp(r'[/\\]')).last.toLowerCase();
  if (name.startsWith('llama-3') || name.contains('llama-3.')) {
    return kNexusLlama3Template;
  }
  // Qwen2.5, SmolLM2, Dolphin (ChatML fine-tunes) and the legacy model.gguf.
  return kNexusChatMlTemplate;
}

/// True when [file] is exactly [model.bytes] long and, when [fullHash] is true,
/// its SHA-256 matches [model.sha256]. A mismatch can delete the bad file so it
/// is never loaded by a later call.
///
/// Verified files are remembered by path, size, modification time and change
/// time: a status check stays cheap, while replacing or editing the file
/// changes the stamp and forces the full hash again. Change time cannot be set
/// by the caller, so a same-size same-mtime swap still re-hashes.
final Map<String, String> _verifiedModelStamps = <String, String>{};

/// True when [path] is a regular file, not a symlink, and is not sparse (its
/// allocated blocks cover its full apparent size). A sparse file of the right
/// length is not a model that was really downloaded.
bool isStrictRegularModelFileSync(String path) {
  final FileSystemEntityType type = FileSystemEntity.typeSync(
    path,
    followLinks: false,
  );
  if (type != FileSystemEntityType.file) return false;
  if (path.startsWith('/proc/') || path.startsWith('/sys/')) return false;
  if (!Platform.isLinux) return true;
  try {
    if (File(path).lengthSync() <= 0) return false;
    final ProcessResult result = Process.runSync('stat', <String>[
      '-c',
      '%b %B %h',
      path,
    ]);
    if (result.exitCode != 0) return false;
    final List<String> parts = (result.stdout as String).trim().split(' ');
    if (parts.length != 3) return false;
    final int blocks = int.tryParse(parts[0]) ?? -1;
    final int blockSize = int.tryParse(parts[1]) ?? -1;
    final int links = int.tryParse(parts[2]) ?? -1;
    if (blocks < 0 || blockSize <= 0 || links != 1) return false;
    final int size = File(path).lengthSync();
    return blocks * blockSize >= size;
  } on Object {
    return false;
  }
}

Future<bool> verifyLlmModelFile(
  File file,
  LlmModel model, {
  bool fullHash = true,
  bool removeOnMismatch = false,
  bool requireGguf = true,
}) async {
  try {
    if (!await file.exists()) return false;
    final FileSystemEntityType type = await FileSystemEntity.type(
      file.path,
      followLinks: false,
    );
    if (type != FileSystemEntityType.file) {
      if (removeOnMismatch && type == FileSystemEntityType.link) {
        try {
          await file.delete();
        } catch (_) {}
      }
      _verifiedModelStamps.remove(file.path);
      return false;
    }
    if (!await file.exists()) return false;
    final FileStat stat = await file.stat();
    if (stat.size != model.bytes || !isStrictRegularModelFileSync(file.path)) {
      if (removeOnMismatch) {
        try {
          await file.delete();
        } catch (_) {}
      }
      _verifiedModelStamps.remove(file.path);
      return false;
    }
    if (requireGguf && !isValidGgufHeaderSync(file.path)) {
      if (removeOnMismatch) {
        try {
          await file.delete();
        } catch (_) {}
      }
      _verifiedModelStamps.remove(file.path);
      return false;
    }
    if (!fullHash) return true;
    final String stamp =
        '${stat.size}:${stat.modified.microsecondsSinceEpoch}:'
        '${stat.changed.microsecondsSinceEpoch}:${model.sha256}';
    if (_verifiedModelStamps[file.path] == stamp) return true;
    final digest = Sha256().toSync().newHashSink();
    await for (final List<int> chunk in file.openRead()) {
      digest.add(chunk);
    }
    digest.close();
    final String actual = digest
        .hashSync()
        .bytes
        .map((int b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    if (actual != model.sha256) {
      if (removeOnMismatch) {
        try {
          await file.delete();
        } catch (_) {}
      }
      _verifiedModelStamps.remove(file.path);
      return false;
    }
    // The file can still be swapped between the stat above and the hash read;
    // only cache it when the metadata still agrees with what was hashed.
    final FileStat after = await file.stat();
    if (after.size != model.bytes ||
        after.modified.microsecondsSinceEpoch !=
            stat.modified.microsecondsSinceEpoch ||
        after.changed.microsecondsSinceEpoch !=
            stat.changed.microsecondsSinceEpoch ||
        !isStrictRegularModelFileSync(file.path)) {
      _verifiedModelStamps.remove(file.path);
      return false;
    }
    _verifiedModelStamps[file.path] = stamp;
    return true;
  } catch (_) {
    return false;
  }
}

/// Deletes a model path without following a symlink at that path. A regular
/// file is removed; a link is removed as a link, never its target; a directory
/// or special file is left alone.
void _deleteModelPath(File file) {
  try {
    final FileSystemEntityType type = FileSystemEntity.typeSync(
      file.path,
      followLinks: false,
    );
    if (type == FileSystemEntityType.link) {
      Link(file.path).deleteSync();
    } else if (type == FileSystemEntityType.file) {
      file.deleteSync();
    }
  } catch (_) {}
}

/// The phone model: Qwen2.5 0.5B Instruct, Q4_K_M — 470 MB of weights that
/// leave room for the rest of the phone. Published by Qwen, Apache-2.0.
const kPhoneModel = LlmModel(
  name: 'qwen2.5-0.5b-instruct-q4_k_m',
  url:
      'https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/'
      '9217f5db79a29953eb74d5343926648285ec7e67/'
      'qwen2.5-0.5b-instruct-q4_k_m.gguf',
  sha256: '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db',
  bytes: 491400032,
);

/// The second model a phone can run: Llama 3.2 1B Instruct, Q4_K_M — 770 MiB.
///
/// Bigger, slower and noticeably better at instructions a 0.5B model treats as
/// suggestions, which is why it exists: the action JSON in
/// `system_actions.dart` is a formatting rule, and formatting rules are the
/// first thing a tiny model drops. Published by Meta under the Llama 3.2
/// Community License, mirrored as GGUF by Unsloth; the commit is pinned and the
/// hash is the file's, so the bytes this app installs are the bytes that were
/// checked.
const kLlamaModel = LlmModel(
  name: 'llama-3.2-1b-instruct-q4_k_m',
  url:
      'https://huggingface.co/unsloth/Llama-3.2-1B-Instruct-GGUF/resolve/'
      'b69aef112e9f895e6f98d7ae0949f72ff09aa401/'
      'Llama-3.2-1B-Instruct-Q4_K_M.gguf',
  sha256: '3f5a22426976ab26cfe84dba63c1d08391717abb1af893e10f1b2968d862dcc1',
  bytes: 807694368,
);

/// The desktop model: Qwen2.5 1.5B Instruct, Q4_K_M — 1.04 GiB, which a real
/// machine has and a phone should not be asked for.
const kDesktopModel = LlmModel(
  name: 'qwen2.5-1.5b-instruct-q4_k_m',
  url:
      'https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/'
      '91cad51170dc346986eccefdc2dd33a9da36ead9/'
      'qwen2.5-1.5b-instruct-q4_k_m.gguf',
  sha256: '6a1a2eb6d15622bf3c96857206351ba97e1af16c30d7a74ee38970e434e9407e',
  bytes: 1117320736,
);

/// SmolLM2 360M Instruct, Q8_0 — 369 MiB from Hugging Face. The smallest model
/// in the gallery, for quick chat on a phone with little free memory.
const kSmolLmModel = LlmModel(
  name: 'smollm2-360m-instruct-q8_0',
  url:
      'https://huggingface.co/HuggingFaceTB/SmolLM2-360M-Instruct-GGUF/resolve/'
      '593b5a2e04c8f3e4ee880263f93e0bd2901ad47f/'
      'smollm2-360m-instruct-q8_0.gguf',
  sha256: '48ab3034d0dd401fbc721eb1df3217902fee7dab9078992d66431f09b7750201',
  bytes: 386404992,
);

/// Llama 3.2 3B Instruct, Q4_K_M — 1.88 GiB from Hugging Face. Too big for this
/// class of phone, so the gallery lists it greyed out at the end.
const kLlama3bModel = LlmModel(
  name: 'llama-3.2-3b-instruct-q4_k_m',
  url:
      'https://huggingface.co/bartowski/Llama-3.2-3B-Instruct-GGUF/resolve/'
      '5ab33fa94d1d04e903623ae72c95d1696f09f9e8/'
      'Llama-3.2-3B-Instruct-Q4_K_M.gguf',
  sha256: '6c1a2b41161032677be168d354123594c0e6e67d2b9227c84f296ad037c728ff',
  bytes: 2019377696,
);

/// Dolphin 3.0 Llama 3.2 1B, Q4_K_M — 771 MiB, a real uncensored fine-tune by
/// cognitivecomputations, quantized by bartowski. The base card links to the
/// Dolphin uncensored-model series; commit and hash are pinned.
const kDolphinLlamaModel = LlmModel(
  name: 'dolphin3.0-llama3.2-1b-q4_k_m',
  url:
      'https://huggingface.co/bartowski/Dolphin3.0-Llama3.2-1B-GGUF/resolve/'
      '617f94be9dfb802a3fa0ec64b12d7d085482a308/'
      'Dolphin3.0-Llama3.2-1B-Q4_K_M.gguf',
  sha256: '7ed39ee0638e18d3e47bf12e60e917c792ca5332606a72bd1882ab1f62a13a7a',
  bytes: 807697440,
);

/// Dolphin 3.0 Qwen 2.5 0.5B, Q4_K_M — 380 MiB, the smallest uncensored model
/// in the gallery, quantized by bartowski from cognitivecomputations' release.
const kDolphinQwenModel = LlmModel(
  name: 'dolphin3.0-qwen2.5-0.5b-q4_k_m',
  url:
      'https://huggingface.co/bartowski/Dolphin3.0-Qwen2.5-0.5B-GGUF/resolve/'
      '2a4428efa5a7377c4404d0b9ff16ce41e52047b8/'
      'Dolphin3.0-Qwen2.5-0.5B-Q4_K_M.gguf',
  sha256: '6a53689e2cb91027fdc9e366142eba8e35f56c14ee353e0a4d64de981efbfffa',
  bytes: 397811008,
);

/// Below this much physical memory a machine gets the small model even if it
/// is a desktop: 1.5B Q4_K_M plus its context wants about 1.6 GB of RAM while
/// it is loaded, and a machine with less cannot hold it next to its own work.
const int kLlmRamFloorBytes = 4 * 1024 * 1024 * 1024;

/// Which model this device should run.
///
/// Phones get the small one, full stop: on a phone the memory is shared with
/// everything else the user is doing, and the larger model's advantage is not
/// one a phone can spend. Desktops get the larger one when the machine really
/// has the memory for it, the small one when it does not — and when we cannot
/// tell, the small one, because a model that fits is worth more than a model
/// that does not.
LlmModel modelForDevice({
  required TargetPlatform platform,
  required int? ramBytes,
}) {
  if (platform == TargetPlatform.android || platform == TargetPlatform.iOS) {
    return kPhoneModel;
  }
  if (ramBytes != null && ramBytes >= kLlmRamFloorBytes) return kDesktopModel;
  return kPhoneModel;
}

/// Total physical memory, or null where there is no way to ask.
///
/// Read straight from /proc/meminfo rather than through a plugin: it is the
/// same file on Android and Linux, it needs no permission, and it keeps this
/// decision free of platform channels. Windows and macOS return null and get
/// the small model — the honest answer to "how much memory does this machine
/// have" is not one we can get here, and guessing high is the one wrong guess
/// that breaks the app.
int? totalRamBytes() {
  try {
    final info = File('/proc/meminfo').readAsStringSync();
    final match = RegExp(
      r'^MemTotal:\s+(\d+) kB',
      multiLine: true,
    ).firstMatch(info);
    if (match == null) return null;
    return int.parse(match.group(1)!) * 1024;
  } catch (_) {
    return null;
  }
}

/// What the model is doing right now, for a status line and for tests.
///
/// [downloading] and [loading] are the honest middle states: the model is
/// coming, and a question asked now cannot be answered by it.
enum LlmStatus {
  /// Nothing loaded, nothing in flight. The file may or may not be cached.
  idle,

  /// Fetching the model file (first run, or a cleared cache).
  downloading,

  /// Reading weights into memory.
  loading,

  /// Loaded and able to answer.
  ready,

  /// No model, and no way to get one (no download, failed hash, no runtime).
  unavailable,
}

/// The inference runtime, as far as [Llm] is concerned: load a GGUF, answer
/// messages, unload. [LlamaCppRuntime] is the real one; tests inject a fake so
/// the lifecycle here is provable without a native library or a model file.
abstract class LlmRuntime {
  /// Load [modelPath] and be ready to generate. Throwing is allowed — the
  /// caller treats a throw as "no model", never as "try again harder".
  Future<void> load(
    String modelPath, {
    required int contextSize,
    required int threads,
  });

  /// One answer to one exchange, complete. [messages] is the whole prompt:
  /// a system turn (if any) first, then user/assistant turns in order.
  Future<String> generate(
    List<ChatTurn> messages, {
    required int maxTokens,
    required double temperature,
  });

  /// The same exchange as [generate], token by token.
  ///
  /// It is required rather than defaulted on purpose: every implementation of
  /// this seam is inside this repository, and a runtime that quietly answered a
  /// stream request with one big piece would be a streaming regression nobody
  /// could see in a passing test. A runtime that has no stream to offer yields
  /// its whole answer as its only piece — that is a decision each fake makes in
  /// one line, not a default that hides a missing implementation.
  Stream<String> generateStream(
    List<ChatTurn> messages, {
    required int maxTokens,
    required double temperature,
  });

  /// Free the loaded model. The runtime object stays usable: a later
  /// [load] must work, because that is exactly what the idle unload does.
  Future<void> unload();

  /// Free everything, for good.
  Future<void> dispose();
}

/// The real runtime: llama.cpp through llamadart, in a worker isolate, with
/// the model's own chat template applied by the engine (Qwen2.5-Instruct's
/// ChatML) rather than hand-rendered here — the template is a property of the
/// model, and the packaging knows it better than this file does.
class LlamaCppRuntime implements LlmRuntime {
  LlamaEngine? _engine;

  @override
  Future<void> load(
    String modelPath, {
    required int contextSize,
    required int threads,
  }) async {
    final engine = await LlamaEngine.load(
      LlamaModel(ModelSource.parse(modelPath)),
      params: ModelParams(
        contextSize: contextSize,
        numberOfThreads: threads,
        // The app's fixed template replaces the GGUF's own metadata template.
        chatTemplate: fixedChatTemplateForModelPath(modelPath),
      ),
    );
    _engine = engine;
    // Name the runtime that actually answered — reports should never guess
    // between llama.cpp and a delegate that quietly took over.
    debugPrint(
      'LLM: ${await engine.getBackendName()} ready, '
      'ctx $contextSize, ${threads}t',
    );
  }

  /// One answer, complete — the same stream [generateStream] hands out, joined.
  ///
  /// Deliberately the streaming path with a join on the end rather than
  /// llama.cpp's own one-shot: one code path means a streaming regression cannot
  /// hide behind a passing one-shot test, and the engine applies the model's
  /// chat template identically either way.
  @override
  Future<String> generate(
    List<ChatTurn> messages, {
    required int maxTokens,
    required double temperature,
  }) => generateStream(
    messages,
    maxTokens: maxTokens,
    temperature: temperature,
  ).join();

  @override
  Stream<String> generateStream(
    List<ChatTurn> messages, {
    required int maxTokens,
    required double temperature,
  }) {
    final engine = _engine;
    if (engine == null) throw StateError('generateStream() before load()');
    return engine
        .create([
          for (final turn in messages)
            LlamaChatMessage.fromText(
              role: _role(turn.role),
              text: turn.content,
            ),
        ], params: GenerationParams(maxTokens: maxTokens, temp: temperature))
        // The non-empty content deltas, in order — llama.cpp's raw pieces,
        // before any caller decides how to render them.
        .textDeltas();
  }

  @override
  Future<void> unload() async {
    final engine = _engine;
    _engine = null;
    if (engine == null) return;
    // Dispose rather than only unloadModel(): a disposed engine is a known
    // state, and the next load builds a fresh one. Reusing an engine whose
    // model was pulled out from under it is the state this package documents
    // as a future throw; there is nothing here worth that risk.
    await engine.dispose();
  }

  @override
  Future<void> dispose() => unload();

  static LlamaChatRole _role(String role) => switch (role) {
    'system' => LlamaChatRole.system,
    'assistant' => LlamaChatRole.assistant,
    _ => LlamaChatRole.user,
  };
}

/// A small language model on this device.
///
/// Nothing here runs until somebody asks a question: construction is free, the
/// download starts on the first [complete] (or an explicit [warmUp]), and the
/// model is dropped from memory [idleTimeout] after the last answer. One
/// exchange runs at a time — the queue is here because two callers (a typed
/// question and a spoken one) can arrive together, and the runtime underneath
/// allows exactly one generation at a time.
class Llm {
  final LlmModel model;

  /// How long the loaded model is kept after the last answer. Long enough
  /// that follow-up questions do not pay for a reload, short enough that a
  /// phone left alone gives its memory back.
  final Duration idleTimeout;

  /// Prompt context, in tokens. Bounded on purpose: the chat history handed
  /// here is already trimmed, and KV cache memory grows with this number.
  final int contextSize;

  final int _threads;
  final LlmRuntime _runtime;
  final Future<Directory> Function() _modelsDir;
  /// Check cached model bytes against the pinned size and SHA-256 before use.
  /// Tests that supply a fake multi-hundred-megabyte file set this false; the
  /// app never does.
  final bool verifyModelFiles;

  LlmStatus _status = LlmStatus.idle;
  bool _disposed = false;
  Future<void>? _preparing;
  Future<bool>? _fetching;
  Timer? _idle;
  Future<void> _tail = Future.value();
  /// Private verified copy the runtime loads. The cached file the status line
  /// and gallery see is never handed to llama.cpp directly, so swapping it after
  /// the check cannot change what runs.
  File? _verifiedSnapshot;

  /// Fetches in flight, by their target file path, so the gallery's Cancel
  /// button can stop the one the user is watching.
  /// Test seam for the free-space check. Returns available bytes in the given
  /// directory, or null when the platform cannot report it.
  @visibleForTesting
  static Future<int?> Function(String directoryPath)? debugFreeSpaceProbe;

  /// Clears test seams and the cached verification stamps between tests.
  @visibleForTesting
  static void debugResetForTesting() {
    debugFreeSpaceProbe = null;
    _verifiedModelStamps.clear();
  }

  static final Map<String, Llm> _activeDownloads = <String, Llm>{};

  /// Stops the download writing to [path], if one is running in this process.
  static void cancelDownloadForPath(String path) {
    final Llm? running = _activeDownloads[path];
    if (running == null) return;
    running._cancelRequested = true;
    running._downloadClient?.close(force: true);
  }

  bool _cancelRequested = false;
  HttpClient? _downloadClient;

  Llm({
    required this.model,
    LlmRuntime? runtime,
    Future<Directory> Function()? modelsDir,
    this.idleTimeout = const Duration(minutes: 5),
    this.contextSize = 2048,
    int? threads,
    this.verifyModelFiles = true,
  }) : _runtime = runtime ?? LlamaCppRuntime(),
       _modelsDir = modelsDir ?? _defaultModelsDir,
       _threads = threads ?? Platform.numberOfProcessors.clamp(1, 4);

  /// The model for *this* device ([modelForDevice]), with the real runtime.
  factory Llm.forThisDevice({
    TargetPlatform? platform,
    int? ramBytes,
    LlmRuntime? runtime,
    Future<Directory> Function()? modelsDir,
    Duration idleTimeout = const Duration(minutes: 5),
  }) => Llm(
    model: modelForDevice(
      platform: platform ?? defaultTargetPlatform,
      ramBytes: ramBytes ?? totalRamBytes(),
    ),
    runtime: runtime,
    modelsDir: modelsDir,
    idleTimeout: idleTimeout,
  );

  LlmStatus get status => _status;
  bool get isReady => _status == LlmStatus.ready;

  /// Where model files live: one directory for this app, next to the rest of
  /// its support data — persistent (a 470 MB download must survive a restart)
  /// and private, which a cache directory is not promised to be.
  static Future<Directory> _defaultModelsDir() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/models');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    try {
      if (Platform.isLinux || Platform.isAndroid) {
        Process.runSync('chmod', <String>['700', dir.path]);
      }
    } catch (_) {}
    return dir;
  }

  /// The name of the model on this device, or null when there is not one yet:
  /// the file is cached and complete, or it is not. Cheap on purpose — the
  /// status line asks this, and it must not cost a load. Never throws: it is
  /// asked from a status line, and a status line may not break the screen.
  Future<String?> modelName() async {
    try {
      final File file = await _cachedFile();
      if (!file.existsSync()) return null;
      if (!verifyModelFiles) return model.label;
      return file.lengthSync() == model.bytes ? model.label : null;
    } on Object catch (e) {
      debugPrint('LLM: no model directory (${e.runtimeType})');
    }
    return null;
  }

  /// Load the model if needed, without asking anything of it — the first
  /// launch calls this so the download happens while the user is busy with
  /// something else, not while they are waiting for an answer. Never throws.
  Future<void> warmUp() => _prepare(waitForDownload: true);

  /// Fetches the model file if it is not already cached, reporting progress
  /// from 0 to 1 as the bytes arrive, and returns true only when a verified
  /// file is on disk. It does not load the model: a download is something the
  /// user starts and watches in Settings, and loading is something that happens
  /// when a question is asked.
  ///
  /// A download already in flight (started by a first question or a warm-up) is
  /// shared rather than duplicated; in that case the progress callback is not
  /// called for this request, because the fetch on the wire belongs to the
  /// caller who started it. Never throws — a failure is a false.
  Future<bool> download({void Function(double progress)? onProgress}) async {
    if (_disposed) return false;
    if (!isSafeModelFileName(model.name)) {
      debugPrint('LLM: unsafe model name refused');
      _status = LlmStatus.unavailable;
      return false;
    }
    File file;
    try {
      file = await _cachedFile();
    } on Object catch (e) {
      debugPrint('LLM: unsafe model path refused (${e.runtimeType})');
      _status = LlmStatus.unavailable;
      return false;
    }
    final FileSystemEntityType cachedType = FileSystemEntity.typeSync(
      file.path,
      followLinks: false,
    );
    if (cachedType == FileSystemEntityType.link) {
      debugPrint('LLM: cached ${model.name} is a symlink, refused');
      _status = LlmStatus.unavailable;
      return false;
    }
    if (cachedType == FileSystemEntityType.file) {
      if (!verifyModelFiles ||
          await verifyLlmModelFile(
            file,
            model,
            fullHash: true,
            removeOnMismatch: true,
          )) {
        if (verifyModelFiles &&
            !isStrictRegularModelFileSync(file.path)) {
          debugPrint('LLM: cached ${model.name} is sparse, refused');
          _status = LlmStatus.unavailable;
          return false;
        }
        onProgress?.call(1);
        return true;
      }
      debugPrint('LLM: cached ${model.name} failed its integrity check');
    }
    return _ensureFile(file, onProgress: onProgress);
  }

  /// One answer to one prompt, as one user turn. [system] becomes the system
  /// turn ahead of it; the model's own template is applied by the runtime.
  Future<String> complete(
    String prompt, {
    int maxTokens = 300,
    String? system,
    double temperature = 0.6,
  }) {
    return _enqueue(
      [
        if (system != null) (role: 'system', content: system),
        (role: 'user', content: prompt),
      ],
      maxTokens: maxTokens,
      temperature: temperature,
    );
  }

  /// One answer to one prompt, token by token — the streaming twin of
  /// [complete], with the same queue, the same lazy load and the same idle
  /// unload behind it. An empty stream is the honest no, exactly as '' is for
  /// [complete]; a failure mid-answer is an error on the stream, so a caller
  /// that has already shown words can say the answer stopped instead of
  /// pretending it was complete.
  Stream<String> completeStream(
    String prompt, {
    int maxTokens = 300,
    String? system,
    double temperature = 0.6,
  }) {
    return _stream(
      [
        if (system != null) (role: 'system', content: system),
        (role: 'user', content: prompt),
      ],
      maxTokens: maxTokens,
      temperature: temperature,
    );
  }

  /// The queued, lazily-loaded generation both call shapes share.
  ///
  /// One generation at a time, whichever shape asked: the stream holds its
  /// place in the same queue [complete] uses until its last token has been
  /// handed over, so a typed question and a spoken one cannot interleave on a
  /// runtime that allows exactly one at a time.
  Stream<String> _stream(
    List<ChatTurn> messages, {
    required int maxTokens,
    required double temperature,
  }) async* {
    if (!await _prepare(waitForDownload: false)) return;
    if (_disposed) return;
    final Completer<void> gate = Completer<void>();
    final Future<void> previous = _tail;
    _tail = gate.future;
    try {
      await previous;
      await for (final String piece in _runtime.generateStream(
        boundChatTurns(messages),
        maxTokens: maxTokens,
        temperature: temperature,
      )) {
        yield piece;
      }
    } on Object catch (e) {
      // Thrown rather than swallowed: the caller may already be showing half
      // an answer, and it is the only one that can say so.
      debugPrint('LLM: streaming generation failed (${e.runtimeType})');
      rethrow;
    } finally {
      if (!gate.isCompleted) gate.complete();
      _scheduleIdleUnload();
    }
  }

  /// One answer to a whole exchange — the shape the assistant's brain uses:
  /// a system prompt (the persona and what Nexus knows about its person) plus
  /// the recent turns.
  Future<String> completeChat({
    required String system,
    required List<ChatTurn> history,
    int maxTokens = 300,
    double temperature = 0.6,
  }) {
    return _enqueue(
      [(role: 'system', content: system), ...history],
      maxTokens: maxTokens,
      temperature: temperature,
    );
  }

  /// The streaming twin of [completeChat]: the same messages, one token at a
  /// time. Live conversation is the caller — it has a turn to keep in mind and
  /// a page that wants to show the answer arriving.
  Stream<String> completeChatStream({
    required String system,
    required List<ChatTurn> history,
    int maxTokens = 300,
    double temperature = 0.6,
  }) {
    return _stream(
      [(role: 'system', content: system), ...history],
      maxTokens: maxTokens,
      temperature: temperature,
    );
  }

  void _dropVerifiedSnapshot() {
    final File? snapshot = _verifiedSnapshot;
    _verifiedSnapshot = null;
    if (snapshot == null) return;
    try {
      if (snapshot.existsSync()) snapshot.deleteSync();
    } catch (_) {}
  }

  /// Free the loaded model now (the file stays).
  Future<void> unload() async {
    _idle?.cancel();
    _idle = null;
    if (_status != LlmStatus.ready) return;
    await _runtime.unload();
    _dropVerifiedSnapshot();
    _status = LlmStatus.idle;
  }

  /// Free everything. After this the instance is done; a fresh one is the way
  /// back, exactly like the engine underneath.
  Future<void> dispose() async {
    _disposed = true;
    _idle?.cancel();
    _idle = null;
    await _runtime.dispose();
    _dropVerifiedSnapshot();
    _status = LlmStatus.idle;
  }

  /// Answers one exchange, or '' when there is no model to answer with.
  ///
  /// The empty string is the honest no: this never throws, because every
  /// caller is a conversation that must keep working when the model is not
  /// there — a phone that has not finished its first download is still a
  /// full assistant, just one that asks a peer or says it does not know.
  Future<String> _enqueue(
    List<ChatTurn> messages, {
    required int maxTokens,
    required double temperature,
  }) async {
    if (!await _prepare(waitForDownload: false)) return '';
    if (_disposed) return '';
    final answer = _tail.then((_) async {
      final text = await _runtime.generate(
        boundChatTurns(messages),
        maxTokens: maxTokens,
        temperature: temperature,
      );
      return text.trim();
    });
    // The queue is the answer itself, with failures swallowed: one bad
    // exchange must not poison the next one's place in line.
    _tail = answer.then((_) {}, onError: (Object _) {});
    try {
      final text = await answer;
      _scheduleIdleUnload();
      return text;
    } on Object catch (e) {
      debugPrint('LLM: generation failed (${e.runtimeType})');
      _scheduleIdleUnload();
      return '';
    }
  }

  /// Makes the model ready to answer, at most once at a time.
  ///
  /// The wait a question is allowed is the whole point of this method. A
  /// model *loading* takes seconds and the user just asked something: wait for
  /// it, bounded, so a phone that cannot load its model still answers promptly
  /// (with the truth) instead of hanging. A model *downloading* takes minutes
  /// of somebody else's network: never wait for that — answer honestly now,
  /// let the fetch run, and let the next question find a model.
  ///
  /// With [waitForDownload] true (warmUp, and the real-inference smoke test)
  /// the caller has said it is willing to wait for the fetch too; it is the
  /// same single in-flight download either way.
  Future<bool> _prepare({required bool waitForDownload}) async {
    if (_disposed) return false;
    if (_status == LlmStatus.ready) return true;

    var inFlight = _preparing;
    if (inFlight == null) {
      final work = _bringUp(waitForDownload: waitForDownload);
      _preparing = work;
      inFlight = work;
      unawaited(
        work.whenComplete(() {
          if (identical(_preparing, work)) _preparing = null;
        }),
      );
    }
    if (waitForDownload) {
      await inFlight;
      return _status == LlmStatus.ready;
    }
    if (_status == LlmStatus.downloading) return false;
    await inFlight.timeout(const Duration(seconds: 20), onTimeout: () {});
    return _status == LlmStatus.ready;
  }

  Future<void> _bringUp({required bool waitForDownload}) async {
    try {
      final file = await _cachedFile();
      if (file.existsSync() &&
          verifyModelFiles &&
          !await verifyLlmModelFile(
            file,
            model,
            fullHash: true,
            removeOnMismatch: true,
          )) {
        debugPrint('LLM: cached ${model.name} failed its integrity check');
        _status = LlmStatus.unavailable;
        return;
      }
      if (!file.existsSync()) {
        if (!waitForDownload) {
          // Not on this question's time. Start it anyway — the next question
          // is a different question, and it may well find a model.
          unawaited(_ensureFile(file));
          return;
        }
        if (!await _ensureFile(file)) return;
      }
      _status = LlmStatus.loading;
      String loadPath = file.path;
      if (verifyModelFiles) {
        final File? snapshot = await _verifiedSnapshotOf(file);
        if (snapshot == null) {
          debugPrint('LLM: cached ${model.name} could not be snapshotted');
          _status = LlmStatus.unavailable;
          return;
        }
        _dropVerifiedSnapshot();
        _verifiedSnapshot = snapshot;
        loadPath = snapshot.path;
      }
      // Last gate before the loader: the file itself must be a strict regular
      // GGUF with a sane header, never arbitrary bytes with a matching hash.
      if (verifyModelFiles &&
          (!isStrictRegularModelFileSync(loadPath) ||
              !isValidGgufHeaderSync(loadPath))) {
        debugPrint('LLM: ${model.name} is not a valid GGUF file, not loaded');
        _dropVerifiedSnapshot();
        _status = LlmStatus.unavailable;
        return;
      }
      await _runtime.load(
        loadPath,
        contextSize: contextSize,
        threads: _threads,
      );
      _status = LlmStatus.ready;
    } on Object catch (e) {
      debugPrint('LLM: no model (${e.runtimeType})');
      _dropVerifiedSnapshot();
      _status = LlmStatus.unavailable;
    }
  }

  Future<File> _cachedFile() async {
    if (!isSafeModelFileName(model.name)) {
      throw StateError('unsafe model name');
    }
    final Directory dir = await _modelsDir();
    if (!isSafeModelPath(dir.path)) {
      throw StateError('unsafe models path');
    }
    final FileSystemEntityType type = FileSystemEntity.typeSync(
      dir.path,
      followLinks: false,
    );
    if (type == FileSystemEntityType.link) {
      throw StateError('models directory is a symlink');
    }
    if (!isPrivateModelDirectorySync(dir.path)) {
      // Missing directories are created by the platform helper; an existing
      // directory writable by other users is refused.
      if (type == FileSystemEntityType.notFound) {
        dir.createSync(recursive: true);
        if (!isPrivateModelDirectorySync(dir.path)) {
          throw StateError('models directory is not private');
        }
      } else {
        throw StateError('unsafe models directory');
      }
    }
    return File('${dir.path}/${model.name}.gguf');
  }

  /// Copies [source] into a private snapshot, hashing what is copied. Only
  /// that snapshot is loaded, so a swap of the cached path after verification
  /// changes nothing the model runs.
  static int _snapshotSeq = 0;

  Future<File?> _verifiedSnapshotOf(File source) async {
    if (!isStrictRegularModelFileSync(source.path)) return null;
    if (!isValidGgufHeaderSync(source.path)) return null;
    if (!isSafeModelPath(source.path)) return null;
    final Directory parent = source.parent;
    if (FileSystemEntity.typeSync(parent.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return null;
    }
    if (!isPrivateModelDirectorySync(parent.path)) return null;
    final int seq = _snapshotSeq++;
    final File snapshot = File(
      '${source.path}.verified.$pid.$seq.'
      '${DateTime.now().microsecondsSinceEpoch}',
    );
    RandomAccessFile? out;
    bool ok = false;
    try {
      // Exclusive create so a pre-placed symlink or file at this name is never
      // followed or overwritten.
      snapshot.createSync(exclusive: true);
      Process.runSync('chmod', <String>['600', snapshot.path]);
      out = snapshot.openSync(mode: FileMode.writeOnly);
      final int mode = FileStat.statSync(snapshot.path).mode & 0x1ff;
      if (mode != 0x180 ||
          FileSystemEntity.typeSync(snapshot.path, followLinks: false) !=
              FileSystemEntityType.file) {
        return null;
      }
      final digest = Sha256().toSync().newHashSink();
      int copied = 0;
      await for (final List<int> chunk in source.openRead()) {
        out.writeFromSync(chunk);
        digest.add(chunk);
        copied += chunk.length;
        if (copied > model.bytes) return null;
      }
      out.flushSync();
      out.closeSync();
      out = null;
      digest.close();
      final String actual = digest
          .hashSync()
          .bytes
          .map((int b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      if (copied != model.bytes || actual != model.sha256) return null;
      if (!isStrictRegularModelFileSync(source.path)) return null;
      if (!isStrictRegularModelFileSync(snapshot.path)) return null;
      if (!isValidGgufHeaderSync(snapshot.path)) return null;
      // The loader gets a read-only private copy. An attacker cannot modify
      // through the cached path, and group/other users cannot write the copy.
      Process.runSync('chmod', <String>['400', snapshot.path]);
      final int snapMode = FileStat.statSync(snapshot.path).mode & 0x1ff;
      if (snapMode != 0x100 ||
          FileSystemEntity.typeSync(snapshot.path, followLinks: false) !=
              FileSystemEntityType.file) {
        return null;
      }
      ok = true;
      return snapshot;
    } on Object catch (e) {
      debugPrint('LLM: snapshot failed (${e.runtimeType})');
      return null;
    } finally {
      try {
        out?.closeSync();
      } catch (_) {}
      if (!ok) _deleteModelPath(snapshot);
    }
  }

  /// One fetch per model file, however many callers ask for it: a warm-up
  /// racing a first question must not download 470 MB twice into one path.
  Future<bool> _ensureFile(File target, {void Function(double)? onProgress}) {
    final running = _fetching;
    if (running != null) return running;
    final work = _download(target, onProgress: onProgress);
    _fetching = work;
    unawaited(
      work.whenComplete(() {
        if (identical(_fetching, work)) _fetching = null;
      }),
    );
    return work;
  }

  /// Fetches the model file into the cache, verifying it is the exact file
  /// we asked for before it is allowed to become the model.
  ///
  /// Written as a download into a `.part` file, hashed while it streams and
  /// renamed only on a match, so a killed process, a dropped connection, or a
  /// truncating proxy leaves a `.part` behind — never a half model that
  /// llama.cpp would load and answer nonsense from.
  Future<bool> _download(
    File target, {
    void Function(double)? onProgress,
  }) async {
    if (_disposed) return false;
    final active = _activeDownloads[target.path];
    if (active != null && !identical(active, this)) {
      debugPrint('LLM: download already running for ${model.name}');
      return false;
    }
    if (!isSafeModelPath(target.path)) {
      debugPrint('LLM: download path has traversal, refused');
      _status = LlmStatus.unavailable;
      return false;
    }
    final FileSystemEntityType targetType = FileSystemEntity.typeSync(
      target.path,
      followLinks: false,
    );
    if (targetType == FileSystemEntityType.link) {
      debugPrint('LLM: download target is a symlink, refused');
      _status = LlmStatus.unavailable;
      return false;
    }
    if (targetType != FileSystemEntityType.notFound &&
        targetType != FileSystemEntityType.file) {
      debugPrint('LLM: download target is not a regular file, refused');
      _status = LlmStatus.unavailable;
      return false;
    }
    if (!isPrivateModelDirectorySync(target.parent.path)) {
      debugPrint('LLM: download directory is not private, refused');
      _status = LlmStatus.unavailable;
      return false;
    }
    final part = File('${target.path}.part');
    final FileSystemEntityType partType = FileSystemEntity.typeSync(
      part.path,
      followLinks: false,
    );
    if (partType == FileSystemEntityType.link) {
      debugPrint('LLM: download .part is a symlink, refused');
      _status = LlmStatus.unavailable;
      return false;
    }
    if (partType != FileSystemEntityType.notFound &&
        partType != FileSystemEntityType.file) {
      debugPrint('LLM: download .part is not a regular file, refused');
      _status = LlmStatus.unavailable;
      return false;
    }
    // Never resume or splice an old part: a fresh download starts from byte 0
    // into a newly created file. Delete any stale regular part first.
    _deleteModelPath(part);
    if (FileSystemEntity.typeSync(part.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      debugPrint('LLM: could not clear old download part');
      _status = LlmStatus.unavailable;
      return false;
    }
    _status = LlmStatus.downloading;
    // A big blob is only started when there is room for it plus headroom.
    final int? freeBytes = await _availableModelSpaceBytes(target.parent.path);
    final int neededBytes = model.bytes + kModelDownloadHeadroomBytes;
    final bool spaceReported =
        Platform.isLinux || Platform.isAndroid || Platform.isMacOS;
    if ((spaceReported && freeBytes == null) ||
        (freeBytes != null && freeBytes < neededBytes)) {
      debugPrint(
        'LLM: not enough free space for ${model.name} '
        '(${freeBytes ?? 'unknown'} < $neededBytes) — refused',
      );
      _status = LlmStatus.unavailable;
      return false;
    }
    _cancelRequested = false;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    _downloadClient = client;
    _activeDownloads[target.path] = this;
    try {
      debugPrint('LLM: fetching ${model.name} (${model.megabytes} MB)');
      if (_cancelRequested) throw StateError('download cancelled');
      final request = await client.getUrl(Uri.parse(model.url));
      // Always one whole file: no Range header is sent, and a server that
      // answers a partial range (206 or Content-Range) is refused outright so
      // two different transfers can never be spliced together.
      final response = await request.close();
      if (response.statusCode != 200 ||
          response.headers.value(HttpHeaders.contentRangeHeader) != null) {
        debugPrint(
          'LLM: ${model.name} answered ${response.statusCode} '
          '(range/resume refused)',
        );
        _status = LlmStatus.unavailable;
        return false;
      }
      if (response.contentLength >= 0 && response.contentLength != model.bytes) {
        debugPrint(
          'LLM: ${model.name} wrong size '
          '(${response.contentLength} != ${model.bytes}) — discarded',
        );
        _status = LlmStatus.unavailable;
        return false;
      }
      final digest = Sha256().toSync().newHashSink();
      // Create the .part exclusively, so an attacker cannot pre-place a file or
      // symlink at this name and have the download write through it.
      part.createSync(exclusive: true);
      if (!isPrivateModelDirectorySync(part.parent.path)) {
        throw StateError('download directory is not private');
      }
      Process.runSync('chmod', <String>['600', part.path]);
      final int partMode = FileStat.statSync(part.path).mode & 0x1ff;
      if (partMode != 0x180 ||
          FileSystemEntity.typeSync(part.path, followLinks: false) !=
              FileSystemEntityType.file) {
        throw StateError('download part is not private');
      }
      final sink = part.openWrite();
      var received = 0;
      var reported = 0;
      var shownPercent = -1;
      onProgress?.call(0);
      try {
        await for (final chunk in response) {
          if (_cancelRequested) throw StateError('download cancelled');
          if (received + chunk.length > model.bytes) {
            throw StateError('model too large');
          }
          sink.add(chunk);
          digest.add(chunk);
          received += chunk.length;
          // One line per 25%, so a first run can be watched without a
          // progress bar in the UI; reports read these lines.
          final percent = received * 100 ~/ model.bytes;
          if (percent >= reported + 25) {
            reported = percent - percent % 25;
            debugPrint('LLM: ${model.name} $reported%');
          }
          // The bar is repainted per whole percent, not per socket chunk: a
          // 470 MB fetch arrives in thousands of chunks, and a setState for
          // each of them is work the user cannot see.
          if (percent >= shownPercent + 1) {
            shownPercent = percent;
            onProgress?.call((received / model.bytes).clamp(0.0, 1.0));
          }
        }
      } finally {
        await sink.close();
        digest.close();
      }
      if (received != model.bytes) {
        debugPrint(
          'LLM: ${model.name} wrong size '
          '($received != ${model.bytes}) — discarded',
        );
        _deleteModelPath(part);
        _status = LlmStatus.unavailable;
        return false;
      }
      final actual = digest
          .hashSync()
          .bytes
          .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
          .join();
      if (actual != model.sha256) {
        debugPrint(
          'LLM: ${model.name} failed its hash '
          '($actual != ${model.sha256}) — discarded',
        );
        _deleteModelPath(part);
        _status = LlmStatus.unavailable;
        return false;
      }
      // Verify what actually landed on disk, not only the stream: a .part
      // swapped for a regular file with the same name is caught here.
      if (!await verifyLlmModelFile(
            part,
            model,
            fullHash: true,
            requireGguf: verifyModelFiles,
          ) ||
          !isStrictRegularModelFileSync(part.path) ||
          (verifyModelFiles && !isValidGgufHeaderSync(part.path)) ||
          FileSystemEntity.typeSync(part.path, followLinks: false) !=
              FileSystemEntityType.file) {
        debugPrint('LLM: downloaded ${model.name} is not the verified file');
        _deleteModelPath(part);
        _status = LlmStatus.unavailable;
        return false;
      }
      part.renameSync(target.path);
      if (!isStrictRegularModelFileSync(target.path) ||
          (verifyModelFiles && !isValidGgufHeaderSync(target.path)) ||
          (FileStat.statSync(target.path).mode & 0x1ff) != 0x180) {
        debugPrint('LLM: cached ${model.name} changed during rename');
        _deleteModelPath(target);
        _status = LlmStatus.unavailable;
        return false;
      }
      onProgress?.call(1);
      debugPrint('LLM: ${model.name} cached (${model.megabytes} MB, hash ok)');
      // A file, not a loaded model: the next question still has to load it.
      _status = LlmStatus.idle;
      return true;
    } on Object catch (e) {
      debugPrint('LLM: no model download (${e.runtimeType})');
      // Nothing half-written is kept after a failure or a cancel: the next
      // status check must see either a complete model or none at all.
      try {
        _deleteModelPath(part);
      } on Object catch (_) {}
      _status = LlmStatus.unavailable;
      return false;
    } finally {
      if (identical(_activeDownloads[target.path], this)) {
        _activeDownloads.remove(target.path);
      }
      _downloadClient = null;
      client.close(force: true);
    }
  }

  void _scheduleIdleUnload() {
    _idle?.cancel();
    _idle = Timer(idleTimeout, () {
      unawaited(() async {
        if (_status != LlmStatus.ready) return;
        await _runtime.unload();
        _dropVerifiedSnapshot();
        _status = LlmStatus.idle;
        debugPrint(
          'LLM: ${model.name} unloaded after idle '
          '(${idleTimeout.inSeconds}s)',
        );
      }());
    });
  }
}
