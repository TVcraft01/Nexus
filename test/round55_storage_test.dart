// Round 55 Job 2: stored files and the one-step erase path on the phone.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nexus/core/local_ai_service.dart';
import 'package:nexus/core/ollama_service.dart';
import 'package:nexus/core/attachments.dart';
import 'package:nexus/core/query_log.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('attachment save, delete and clear keep nothing behind', () async {
    final Directory root = await Directory.systemTemp.createTemp('nexus-r55-attach-');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final Directory attachments = Directory('${root.path}/attachments');
    await attachments.create(recursive: true);
    final File source = File('${root.path}/source.jpg');
    await source.writeAsBytes(<int>[1, 2, 3]);
    final File outside = File('${root.path}/outside.txt');
    await outside.writeAsString('keep');

    final AttachmentStore store = AttachmentStore(
      directory: () async => attachments,
    );
    final String? kept = await store.keep(source.path, kind: AttachmentKind.gallery);
    expect(kept, isNotNull);
    expect(File(kept!).existsSync(), isTrue);
    if (Platform.isLinux || Platform.isMacOS) {
      final String mode = (FileStat.statSync(kept).mode & 0x1ff).toRadixString(8);
      expect(mode.endsWith('00'), isTrue, reason: 'attachment mode $mode must be owner-only');
    }
    expect(kept.startsWith(attachments.path), isTrue);

    // A path outside the attachment folder is never deleted.
    await store.deleteFiles(<String>[outside.path]);
    expect(outside.existsSync(), isTrue);

    // The one-step clear removes every kept attachment.
    await store.clear();
    expect(attachments.existsSync(), isFalse);
    expect(outside.existsSync(), isTrue);
  });

  test('query log clear removes the log and its rotated page', () async {
    final Directory dir = await Directory.systemTemp.createTemp('nexus-r55-query-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    QueryLog.directoryOverride = dir;
    QueryLog.flushDelay = const Duration(milliseconds: 5);
    QueryLog.i.write('ask', <String, dynamic>{'text': 'private question'});
    await Future<void>.delayed(const Duration(milliseconds: 60));
    final File log = File('${dir.path}/assistant_log.jsonl');
    final File rotated = File('${dir.path}/assistant_log.jsonl.1');
    await rotated.writeAsString('old private question\n');
    expect(log.existsSync(), isTrue);
    if (Platform.isLinux || Platform.isMacOS) {
      final String mode = (FileStat.statSync(log.path).mode & 0x1ff).toRadixString(8);
      expect(mode.endsWith('00'), isTrue, reason: 'query log mode $mode must be owner-only');
    }

    await QueryLog.i.clear();
    expect(log.existsSync(), isFalse);
    expect(rotated.existsSync(), isFalse);
    QueryLog.directoryOverride = null;
  });
  test('model request carries only the visible chat turn, never hidden captures', () async {
    final Directory root = await Directory.systemTemp.createTemp('nexus-r55-model-');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    // Private local artifacts that exist on disk but were not shown in chat.
    final File shot = File('${root.path}/found-123.png');
    await shot.writeAsBytes(<int>[1, 2, 3, 4]);
    final File clip = File('${root.path}/clip.wav');
    await clip.writeAsBytes(<int>[5, 6, 7, 8]);
    const String hiddenOcr = 'HIDDEN-OCR-SECRET';
    const String hiddenClipboard = 'HIDDEN-CLIPBOARD-SECRET';
    const String visible = 'What does this note say?';
    late String sentBody;
    final OllamaService service = OllamaService(
      baseUrl: 'http://192.168.1.100:11434',
      timeout: const Duration(seconds: 2),
      includeMemory: false,
      includeClock: false,
      client: MockClient((http.Request request) async {
        sentBody = request.body;
        return http.Response(
          jsonEncode(<String, Object?>{
            'model': kNexusOllamaModel,
            'message': <String, Object?>{'content': 'A short note.'},
            'done': true,
          }),
          200,
        );
      }),
    );
    LocalAiService.memoryContext = null;
    LocalAiService.customInstructions = null;
    final String answer = await service.generateResponse(
      visible,
      history: const <AiTurn>[AiTurn.user('hello'), AiTurn.assistant('hi')],
    );
    expect(answer, 'A short note.');
    final Map<String, dynamic> body = jsonDecode(sentBody) as Map<String, dynamic>;
    final List<dynamic> messages = body['messages'] as List<dynamic>;
    final String all = jsonEncode(messages);
    expect(all, contains(visible));
    expect(all, contains('hello'));
    // Disk paths, file bytes, hidden OCR and hidden clipboard were not sent.
    expect(all, isNot(contains(root.path)));
    expect(all, isNot(contains('found-123.png')));
    expect(all, isNot(contains('clip.wav')));
    expect(all, isNot(contains(hiddenOcr)));
    expect(all, isNot(contains(hiddenClipboard)));
    expect(body.containsKey('images'), isFalse);
  });

}
