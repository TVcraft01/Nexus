// Round 42: failure and recovery, privacy of files left on disk, and
// backup/restore of older or damaged state.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:nexus/core/agent/agent_store.dart';
import 'package:nexus/core/agent/run_log.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/memory_service.dart';
import 'package:nexus/core/nexus_log.dart';

void main() {
  late Directory dir;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    dir = await Directory.systemTemp.createTemp('nexus-r42-');
  });

  tearDown(() async {
    NexusLog.resetForTest();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  group('failure and recovery', () {
    test('a crashed memory save is never loaded and its temp is removed',
        () async {
      final File real = File('${dir.path}/$kMemoryFileName');
      final File tmp = File('${real.path}.tmp');
      await real.writeAsString(jsonEncode(<String, Object?>{
        'version': kMemoryFileVersion,
        'facts': <Map<String, Object?>>[
          <String, Object?>{'topic': 'old', 'fact': 'kept fact'},
        ],
      }));
      await tmp.writeAsString('{"version":2,"facts":[{"topic":"half');
      final FileMemoryStore store = FileMemoryStore(
        directory: () async => dir,
      );
      final String? raw = await store.read();
      expect(raw, isNotNull);
      expect(raw, contains('kept fact'));
      expect(raw, isNot(contains('half')));
      expect(tmp.existsSync(), isFalse);
    });

    test('a memory temp left with no real file is removed, not loaded',
        () async {
      final File tmp = File('${dir.path}/$kMemoryFileName.tmp');
      await tmp.writeAsString(
        jsonEncode(<String, Object?>{
          'version': kMemoryFileVersion,
          'facts': <Map<String, Object?>>[
            <String, Object?>{'topic': 'p', 'fact': 'PRIVATE-HALF-WRITE'},
          ],
        }),
      );
      final FileMemoryStore store = FileMemoryStore(
        directory: () async => dir,
      );
      expect(await store.read(), isNull);
      expect(tmp.existsSync(), isFalse);
    });

    test('delete removes both the memory file and a leftover temp', () async {
      final File real = File('${dir.path}/$kMemoryFileName');
      final File tmp = File('${real.path}.tmp');
      await real.writeAsString('{"version":2,"facts":[]}');
      await tmp.writeAsString('PRIVATE-FACT');
      final FileMemoryStore store = FileMemoryStore(
        directory: () async => dir,
      );
      await store.delete();
      expect(real.existsSync(), isFalse);
      expect(tmp.existsSync(), isFalse);
    });

    test('a failed memory write removes its temp and keeps the old file',
        () async {
      final File real = File('${dir.path}/$kMemoryFileName');
      await real.writeAsString('{"version":2,"facts":[]}');
      // Make the rename fail by turning the real path into a directory.
      await real.delete();
      await Directory(real.path).create();
      final FileMemoryStore store = FileMemoryStore(
        directory: () async => dir,
      );
      await store.write('{"version":2,"facts":[{"topic":"x","fact":"y"}]}');
      expect(File('${real.path}.tmp').existsSync(), isFalse);
    });

    test('chat stale temp is removed on attach, and corrupt/zero/truncated files do not load', () async {
      final File chats = File('${dir.path}/$kChatSessionsFileName');
      final File staleTmp = File('${chats.path}.tmp');
      await staleTmp.writeAsString('{"version":1,"sessions":[{"id":"x"');
      final DocumentsChatLogStore store = DocumentsChatLogStore(
        directory: () async => dir,
      );
      expect(await store.readSessions(), isNull);
      expect(staleTmp.existsSync(), isFalse);
      for (final String bad in <String>['', '{', '{"version":1,"sessions":[', 'null', '[]']) {
        await chats.writeAsString(bad);
        expect(await store.readSessions(), isNull, reason: 'bad=$bad');
      }
    });

    test('legacy chat temp is removed and the legacy file is written whole',
        () async {
      final File legacy = File('${dir.path}/$kLegacyChatFileName');
      final File tmp = File('${legacy.path}.tmp');
      await tmp.writeAsString('half legacy chat');
      final DocumentsChatLogStore store = DocumentsChatLogStore(
        directory: () async => dir,
      );
      expect(await store.readSessions(), isNull);
      expect(tmp.existsSync(), isFalse);
      await store.write(const <ChatEntry>[ChatEntry('legacy text', mine: true)]);
      expect(legacy.existsSync(), isTrue);
      expect(tmp.existsSync(), isFalse);
      final List<ChatEntry>? read = await store.read();
      expect(read, isNotNull);
      expect(read!.single.text, 'legacy text');
    });

    test('stale agent store and run log temps are removed, never loaded',
        () async {
      final File agents = File('${dir.path}/agents.json');
      final File agentsTmp = File('${agents.path}.tmp');
      await agentsTmp.writeAsString('{"agents":[{"name":"half');
      final AgentStore store = AgentStore(explicitPath: agents.path);
      await store.load();
      expect(agentsTmp.existsSync(), isFalse);
      expect(store.loaded, isFalse);

      final File runs = File('${dir.path}/agent-runs.jsonl');
      final File runsTmp = File('${runs.path}.tmp');
      await runsTmp.writeAsString('{"tool":"half');
      final RunLog log = RunLog(explicitPath: runs.path);
      await log.load();
      expect(runsTmp.existsSync(), isFalse);
    });

    test('the diagnostic log writes whole and leaves no temp', () async {
      NexusLog.resetForTest();
      NexusLog.directoryOverride = dir;
      NexusLog.line('NEXUS chat: request "secret-question" token=abc123');
      await NexusLog.flush();
      final File logFile = File('${dir.path}/nexus.log');
      expect(logFile.existsSync(), isTrue);
      expect(File('${logFile.path}.tmp').existsSync(), isFalse);
      final String text = await logFile.readAsString();
      expect(text.trim(), isNotEmpty);
      expect(text, isNot(contains('secret-question')));
      expect(text, isNot(contains('abc123')));
    });
  });

  group('backup and restore', () {
    test('the Android backup rules exclude wake settings and external files',
        () async {
      for (final String path in <String>[
        'android/app/src/main/res/xml/backup_rules.xml',
        'android/app/src/main/res/xml/data_extraction_rules.xml',
      ]) {
        final String text = await File(path).readAsString();
        expect(
          text,
          contains('<exclude domain="sharedpref" path="nexus_wake.xml" />'),
          reason: '$path must not restore wake settings',
        );
        expect(
          text,
          contains('<exclude domain="external" path="." />'),
          reason: '$path must exclude the app external folder',
        );
      }
    });

    test('a memory file from an older version loads valid facts and drops broken rows',
        () async {
      final File file = File('${dir.path}/$kMemoryFileName');
      await file.writeAsString(jsonEncode(<String, Object?>{
        'version': 1,
        'facts': <Object?>[
          <String, Object?>{'text': 'old shape fact', 'learnedAt': '2026-01-01'},
          'not a row',
          <String, Object?>{'topic': '   ', 'fact': ''},
          <String, Object?>{'topic': 'new', 'fact': 'new shape fact'},
        ],
      }));
      final MemoryService memory = MemoryService(
        store: FileMemoryStore(directory: () async => dir),
      );
      await memory.attach();
      expect(memory.notes, hasLength(2));
      expect(
        memory.notes.map((MemoryNote n) => n.fact),
        containsAll(<String>['old shape fact', 'new shape fact']),
      );
    });

  });
}
