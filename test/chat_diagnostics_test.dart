import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/chat_diagnostics.dart';
import 'package:nexus/core/nexus_log.dart';

void main() {
  tearDown(NexusLog.resetForTest);

  test('request line truncates user text to 200 chars on one line', () {
    NexusLog.resetForTest();
    final String long = 'a' * 250;
    ChatDiagnostics.request(
      'line one\nline two $long',
      const ChatRoute(endpoint: 'pc', model: 'llama3.2', note: 'peer=PC'),
      'chat',
    );
    final String line = NexusLog.lines.single;
    expect(
      line,
      'NEXUS chat: request "[redacted]" model=llama3.2 endpoint=pc '
      'surface=chat',
    );
    expect(line, isNot(contains('line one')));
    expect(line, isNot(contains('aaa')));
  });

  test('reply line names fallback and caps text at 500 single-line chars', () {
    NexusLog.resetForTest();
    ChatDiagnostics.reply(
      model: 'qwen2.5-0.5b',
      chars: 650,
      ms: 42,
      text: 'line one\n${'b' * 600}',
      note: 'local-small:qwen2.5-0.5b fallback=phone',
    );
    expect(NexusLog.lines.length, 2);
    expect(
      NexusLog.lines[0],
      'NEXUS chat: reply model=qwen2.5-0.5b chars=650 ms=42 '
      'local-small:qwen2.5-0.5b fallback=phone',
    );
    final String textLine = NexusLog.lines[1];
    expect(textLine, 'NEXUS chat: text [redacted]');
    expect(textLine, isNot(contains('line one')));
    expect(textLine, isNot(contains('bbb')));
  });

  test('error line names every failure kind', () {
    NexusLog.resetForTest();
    for (final ChatFailureKind kind in ChatFailureKind.values) {
      ChatDiagnostics.error(kind, 'short reason\nwith newline');
    }
    expect(NexusLog.lines, <String>[
      'NEXUS chat: error kind=no_endpoint detail=[redacted]',
      'NEXUS chat: error kind=empty_reply detail=[redacted]',
      'NEXUS chat: error kind=timeout detail=[redacted]',
      'NEXUS chat: error kind=http detail=[redacted]',
      'NEXUS chat: error kind=decode detail=[redacted]',
      'NEXUS chat: error kind=model detail=[redacted]',
      'NEXUS chat: error kind=tts detail=[redacted]',
    ]);
  });

  test('file writer keeps only the last 200 lines and redacts secrets', () async {
    NexusLog.resetForTest();
    final Directory dir = Directory.systemTemp.createTempSync('nexus_log_file');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    NexusLog.directoryOverride = dir;
    for (int i = 0; i < 205; i++) {
      NexusLog.line('NEXUS chat: request "q$i" model=m endpoint=local surface=chat');
    }
    NexusLog.line('NEXUS voice: voiceprint=0.123456 token=abc123');
    NexusLog.line('NEXUS chat: error kind=no_endpoint detail=Bearer secret');
    await NexusLog.flush();

    final File file = File('${dir.path}/nexus.log');
    expect(file.existsSync(), isTrue);
    final List<String> onDisk = file
        .readAsLinesSync()
        .where((String line) => line.isNotEmpty)
        .toList();
    expect(onDisk.length, 200);
    expect(NexusLog.lines.length, 200);
    expect(onDisk, NexusLog.lines);
    expect(onDisk.first, contains('request "[redacted]"'));
    final String joined = onDisk.join('\n');
    expect(joined, isNot(contains('q7')));
    expect(onDisk.last, isNot(contains('0.123456')));
    expect(onDisk.last, isNot(contains('secret')));
    expect(joined, isNot(contains('abc123')));
    expect(joined, contains('voiceprint=[redacted]'));
    expect(joined, contains('token=[redacted]'));
    expect(joined, contains('detail=[redacted]'));
    expect(joined, isNot(contains('Bearer')));
  });

  test('native lines only enter the file with a diagnostic prefix', () {
    NexusLog.resetForTest();
    NexusLog.platformLine('audio: music ducked 10 -> 2');
    NexusLog.platformLine('speech: played listening cue');
    NexusLog.platformLine('NEXUS bridge: token=secret');
    NexusLog.platformLine('random log line');
    expect(NexusLog.lines, <String>[
      'audio: music ducked 10 -> 2',
      'speech: played listening cue',
    ]);
  });

  test('file override writes the exact file path', () async {
    NexusLog.resetForTest();
    final Directory dir = Directory.systemTemp.createTempSync('nexus_log_override');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final String path = '${dir.path}/custom.log';
    NexusLog.fileOverride = path;
    NexusLog.line('NEXUS command: transcript "hello"');
    await NexusLog.flush();
    expect(
      File(path).readAsStringSync(),
      'NEXUS command: transcript "[redacted]"\n',
    );
    expect(NexusLog.filePath, path);
  });
}
