// Round 38 attack tests: model integrity, fixed chat templates, prompt/history
// bounds, stored chat bounds, file-name/path bounds and vision file checks.
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/brain.dart';
import 'package:nexus/core/chat_limits.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/file_path_limits.dart';
import 'package:nexus/core/llm.dart';
import 'package:nexus/core/vision_ai_service.dart';

List<int> _gguf(int length, {int seed = 0}) {
  if (length < 32) throw ArgumentError('need 32 bytes');
  final List<int> out = List<int>.generate(
    length,
    (int i) => (i * 7 + seed) % 251,
  );
  out[0] = 0x47;
  out[1] = 0x47;
  out[2] = 0x55;
  out[3] = 0x46;
  out[4] = 3;
  out[5] = 0;
  out[6] = 0;
  out[7] = 0;
  for (int i = 8; i < 24; i++) {
    out[i] = (i == 8 || i == 16) ? 1 : 0;
  }
  return out;
}

String _sha(List<int> bytes) => Sha256()
    .toSync()
    .hashSync(bytes)
    .bytes
    .map((int b) => b.toRadixString(16).padLeft(2, '0'))
    .join();

class _FakeRuntime implements LlmRuntime {
  int loads = 0;
  final List<List<ChatTurn>> prompts = [];

  @override
  Future<void> load(
    String modelPath, {
    required int contextSize,
    required int threads,
  }) async => loads++;

  @override
  Future<String> generate(
    List<ChatTurn> messages, {
    required int maxTokens,
    required double temperature,
  }) async {
    prompts.add(messages);
    return 'ok';
  }

  @override
  Stream<String> generateStream(
    List<ChatTurn> messages, {
    required int maxTokens,
    required double temperature,
  }) async* {
    prompts.add(messages);
    yield 'ok';
  }

  @override
  Future<void> unload() async {}

  @override
  Future<void> dispose() async {}
}

void main() {
  group('model file integrity', () {
    test('verifyLlmModelFile accepts the exact file and refuses swaps', () async {
      final Dir = Directory.systemTemp.createTempSync('nexus_r38_model');
      addTearDown(() => Dir.deleteSync(recursive: true));
      final payload = _gguf(32, seed: 1);
      final model = LlmModel(
        name: 'tiny',
        url: 'http://127.0.0.1:1/tiny.gguf',
        sha256: _sha(payload),
        bytes: payload.length,
      );
      final file = File('${Dir.path}/${model.name}.gguf');
      file.writeAsBytesSync(payload);
      expect(
        await verifyLlmModelFile(file, model, fullHash: true),
        isTrue,
      );

      // Same size, different bytes.
      file.writeAsBytesSync(<int>[...payload]..[31] ^= 0xff);
      expect(
        await verifyLlmModelFile(file, model, fullHash: true),
        isFalse,
      );
      // A mismatching cached file can be removed instead of loaded.
      expect(
        await verifyLlmModelFile(
          file,
          model,
          fullHash: true,
          removeOnMismatch: true,
        ),
        isFalse,
      );
      expect(file.existsSync(), isFalse);

      // Truncated.
      file.writeAsBytesSync(payload.sublist(0, payload.length - 1));
      expect(
        await verifyLlmModelFile(file, model, fullHash: true),
        isFalse,
      );
    });

    test('Llm does not load a tampered cached model', () async {
      final dir = Directory.systemTemp.createTempSync('nexus_r38_llm');
      addTearDown(() => dir.deleteSync(recursive: true));
      final payload = _gguf(32, seed: 2);
      final model = LlmModel(
        name: 'tampered',
        url: 'http://127.0.0.1:1/tampered.gguf',
        sha256: _sha(payload),
        bytes: payload.length,
      );
      final file = File('${dir.path}/${model.name}.gguf');
      file.writeAsBytesSync(<int>[...payload]..[31] ^= 0xff);
      final runtime = _FakeRuntime();
      final llm = Llm(
        model: model,
        runtime: runtime,
        modelsDir: () async => dir,
      );

      await llm.warmUp();

      expect(llm.status, LlmStatus.unavailable);
      expect(await llm.modelName(), isNull);
      expect(file.existsSync(), isFalse);
      expect(runtime.loads, 0, reason: 'tampered bytes must never load');
    });

    test('a truncated cached model is refused even without a hash read',
        () async {
      final dir = Directory.systemTemp.createTempSync('nexus_r38_trunc');
      addTearDown(() => dir.deleteSync(recursive: true));
      final payload = _gguf(32, seed: 3);
      final model = LlmModel(
        name: 'truncated',
        url: 'http://127.0.0.1:1/truncated.gguf',
        sha256: _sha(payload),
        bytes: payload.length,
      );
      final file = File('${dir.path}/${model.name}.gguf');
      file.writeAsBytesSync(payload.sublist(0, payload.length - 1));
      final runtime = _FakeRuntime();
      final llm = Llm(
        model: model,
        runtime: runtime,
        modelsDir: () async => dir,
      );

      await llm.warmUp();

      expect(llm.status, LlmStatus.unavailable);
      expect(runtime.loads, 0);
      expect(file.existsSync(), isFalse);
    });

    test('vision files verify both hashes and remove mismatches', () async {
      final dir = Directory.systemTemp.createTempSync('nexus_r38_vision');
      addTearDown(() => dir.deleteSync(recursive: true));
      final wBytes = _gguf(32, seed: 4);
      final pBytes = _gguf(32, seed: 5);
      final pair = VisionModelPair(
        id: 'tiny',
        label: 'Tiny',
        blurb: 'Tiny',
        weights: LlmModel(
          name: 'w',
          url: 'http://127.0.0.1:1/w.gguf',
          sha256: _sha(wBytes),
          bytes: wBytes.length,
        ),
        projector: LlmModel(
          name: 'p',
          url: 'http://127.0.0.1:1/p.gguf',
          sha256: _sha(pBytes),
          bytes: pBytes.length,
        ),
        workingSetBytes: 1,
        prompt: (String q) => q,
      );
      final files = VisionModelFiles(pair, directory: () async => dir);
      File('${dir.path}/w.gguf').writeAsBytesSync(<int>[...wBytes]..[31] ^= 0xff);
      File('${dir.path}/p.gguf').writeAsBytesSync(pBytes);

      expect(await files.verifyFiles(), isFalse);
      expect(File('${dir.path}/w.gguf').existsSync(), isFalse);

      File('${dir.path}/w.gguf').writeAsBytesSync(wBytes);
      expect(await files.verifyFiles(), isTrue);
      expect(await files.isPresent(), isTrue);
    });
  });

  group('fixed chat templates', () {
    test('model name picks a fixed template, not GGUF metadata', () {
      expect(
        fixedChatTemplateForModelPath('/x/qwen2.5-0.5b.gguf'),
        kNexusChatMlTemplate,
      );
      expect(
        fixedChatTemplateForModelPath('/x/smollm-500m.gguf'),
        kNexusChatMlTemplate,
      );
      expect(
        fixedChatTemplateForModelPath('/x/dolphin.gguf'),
        kNexusChatMlTemplate,
      );
      expect(fixedChatTemplateForModelPath('/x/model.gguf'), kNexusChatMlTemplate);
      expect(
        fixedChatTemplateForModelPath('/x/Llama-3.2-1B-Instruct.gguf'),
        kNexusLlama3Template,
      );
      expect(kNexusChatMlTemplate, contains('<|im_start|>'));
      expect(kNexusLlama3Template, contains('<|start_header_id|>'));
    });
  });

  group('prompt and message bounds', () {
    test('capUserMessage keeps at most 3000 characters', () {
      final long = 'a' * 5000;
      final capped = capUserMessage(long);
      expect(capped.length, kMaxUserMessageChars);
      expect(capped.endsWith('…'), isTrue);
      expect(capUserMessage('hello'), 'hello');
    });

    test('boundChatTurns bounds system, history and newest turn', () {
      final messages = <ChatTurn>[
        (role: 'system', content: 's' * 10000),
        for (int i = 0; i < 20; i++)
          (role: i.isEven ? 'user' : 'assistant', content: 'h' * 5000),
        (role: 'user', content: 'q' * 9000),
      ];
      final bounded = boundChatTurns(messages);
      final total = bounded.fold<int>(0, (int n, ChatTurn t) => n + t.content.length);
      expect(total <= kMaxModelTotalChars, isTrue);
      expect(bounded.first.role, 'system');
      expect(bounded.first.content.length <= kMaxSystemPromptChars, isTrue);
      expect(bounded.last.content.length <= kMaxModelTurnChars, isTrue);
      for (final turn in bounded) {
        if (turn.role != 'system' && turn != bounded.last) {
          expect(turn.content.length <= kMaxHistoryTurnChars, isTrue);
        }
      }
      if (bounded.length > 2) {
        expect(bounded[1].role, isNot('assistant'));
      }
    });

    test('boundHistoryText caps each turn and the total', () {
      final turns = <({bool fromUser, String text})>[
        for (int i = 0; i < 10; i++)
          (fromUser: i.isEven, text: '$i${'x' * 5000}'),
      ];
      final bounded = boundHistoryText(turns);
      final total = bounded.fold<int>(0, (int n, t) => n + t.text.length);
      expect(total <= kMaxHistoryTotalChars, isTrue);
      for (final turn in bounded) {
        expect(turn.text.length <= kMaxHistoryTurnChars, isTrue);
      }
      expect(bounded.last.text.startsWith('9'), isTrue);
    });
  });

  group('stored chat and file/path bounds', () {
    test('stored chat clips huge text, reasoning, title and count', () {
      final long = 'x' * 40000;
      final entry = ChatEntry.fromJson(<String, Object?>{
        'text': long,
        'mine': true,
        'reasoning': long,
        'at': '2026-01-01T00:00:00.000Z',
      });
      expect(entry, isNotNull);
      expect(entry!.text.length, kMaxChatEntryTextChars);
      expect(entry.reasoning!.length, kMaxChatReasoningChars);

      final session = ChatSession.fromJson(<String, Object?>{
        'id': 's' * 1000,
        'createdAt': '2026-01-01T00:00:00.000Z',
        'updatedAt': '2026-01-01T00:00:00.000Z',
        'title': long,
      });
      expect(session, isNull, reason: 'an absurd session id is refused');

      final titleSession = ChatSession.fromJson(<String, Object?>{
        'id': 'ok',
        'createdAt': '2026-01-01T00:00:00.000Z',
        'updatedAt': '2026-01-01T00:00:00.000Z',
        'title': long,
      });
      expect(titleSession, isNotNull);
      expect(titleSession!.customTitle!.length, kMaxChatTitleChars);

      final rows = <Map<String, Object?>>[
        for (int i = 0; i < 700; i++)
          <String, Object?>{'text': 'm$i', 'mine': true},
      ];
      final decoded = decodeStoredEntries(
        '[${rows.map((Map<String, Object?> r) => '{"text":"${r['text']}","mine":true}').join(',')}]',
      );
      expect(decoded, isNotNull);
      expect(decoded!.length, kMaxChatEntriesPerSession);
      expect(decoded.last.text, 'm699');
      expect(decodeStoredSessions('x' * (kMaxChatStoreBytes + 1)), isNull);
    });

    test('entry names reject paths, controls and long names', () {
      expect(isSafeEntryName('notes.txt'), isTrue);
      expect(isSafeEntryName(''), isFalse);
      expect(isSafeEntryName('.'), isFalse);
      expect(isSafeEntryName('..'), isFalse);
      expect(isSafeEntryName('a/b'), isFalse);
      expect(isSafeEntryName('a\\b'), isFalse);
      expect(isSafeEntryName('a\u0000b'), isFalse);
      expect(isSafeEntryName('a\nb'), isFalse);
      expect(isSafeEntryName('a' * 181), isFalse);
      expect(isSafeEntryName('a' * 180), isTrue);
    });

    test('served paths stay inside the root and are bounded', () async {
      final root = Platform.isWindows ? r'C:\served' : '/data/served';
      expect(resolveInsideRoot('', root), root);
      final sep = Platform.pathSeparator;
      expect(
        resolveInsideRoot('docs${sep}a.txt', root),
        '$root${sep}docs${sep}a.txt',
      );
      expect(resolveInsideRoot('../outside', root), isNull);
      expect(resolveInsideRoot('docs${sep}..${sep}..${sep}outside', root), isNull);
      expect(resolveInsideRoot('/data/served2/x', root), isNull);
      expect(resolveInsideRoot('x' * (kMaxServedPathChars + 1), root), isNull);
      final deep = List<String>.filled(kMaxServedPathDepth + 1, 'd').join(sep);
      expect(resolveInsideRoot(deep, root), isNull);
      final longSegment = 'a' * 256;
      expect(resolveInsideRoot(longSegment, root), isNull);
    });
  });
}
