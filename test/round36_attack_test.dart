// Round-thirty-six attacks on data at rest, chat sync frames, deletion and
// device removal.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/attachments.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/query_log.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/main_ui.dart' show deleteChatSessionsWithAttachments;
import 'package:nexus/mesh/chat_sync_bridge.dart';
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/core/pair_scope.dart';

Future<int> _freePort() async {
  final ServerSocket probe = await ServerSocket.bind(
    InternetAddress.loopbackIPv4,
    0,
  );
  final int port = probe.port;
  await probe.close();
  return port;
}

Future<void> _waitFor(bool Function() ok) async {
  final DateTime deadline = DateTime.now().add(const Duration(seconds: 8));
  while (!ok()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for the mesh.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

Future<(MeshService, MeshService)> _pairedMeshes(Directory tmp) async {
  final NexusStore storeA = NexusStore(explicitPath: '${tmp.path}/a.json')
    ..port = await _freePort()
    ..pairingEnabled = true;
  final NexusStore storeB = NexusStore(explicitPath: '${tmp.path}/b.json')
    ..port = await _freePort()
    ..pairingEnabled = true;
  await storeA.save();
  await storeB.save();
  final MeshService a = MeshService(
    identity: DeviceInfo(id: 'r36-a', name: 'Study PC', platform: 'linux'),
    store: storeA,
    onlineWindow: const Duration(seconds: 3),
    visibleWindow: const Duration(seconds: 3),
    heartbeatInterval: const Duration(seconds: 2),
    connectTimeout: const Duration(milliseconds: 300),
  );
  final MeshService b = MeshService(
    identity: DeviceInfo(id: 'r36-b', name: 'Kit Phone', platform: 'android'),
    store: storeB,
    onlineWindow: const Duration(seconds: 3),
    visibleWindow: const Duration(seconds: 3),
    heartbeatInterval: const Duration(seconds: 2),
    connectTimeout: const Duration(milliseconds: 300),
  );
  await a.start();
  await b.start();
  final PairingSession session = a.beginPairing();
  final PairResult result = await b.pairWith(
    address: '127.0.0.1',
    port: a.port,
    code: session.code,
  );
  expect(result.ok, isTrue, reason: result.error);
  await _waitFor(
    () =>
        a.pairedDevices.any((PairedDevice p) => p.id == 'r36-b') &&
        b.pairedDevices.any((PairedDevice p) => p.id == 'r36-a'),
  );
  return (a, b);
}

Map<String, Object?> _entry(String id, String text, int at) => <String, Object?>{
  'text': text,
  'mine': true,
  'id': id,
  'at': at,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('chat sync frame bounds and merge', () {
    test('oversized, multi-session and over-limit frames are refused', () async {
      final ChatLog chat = ChatLog(store: MemoryChatLogStore());
      chat.save(const <ChatEntry>[ChatEntry('hello', mine: true)]);
      final String id = chat.activeSessionId!;
      final String created = DateTime.now().toIso8601String();

      Map<String, dynamic> frame({
        Object? entries,
        List<Object?>? sessions,
      }) => <String, dynamic>{
        'v': 1,
        'sessionId': id,
        'sessions':
            sessions ??
            <Object?>[
              <String, Object?>{
                'id': id,
                'createdAt': created,
                'updatedAt': created,
                'entries': entries,
              },
            ],
        'deleted': <String, int>{},
      };

      // One line bigger than the 460 KiB export cap.
      final String huge = List<String>.filled(480 * 1024, 'x').join();
      expect(chat.applySyncState(frame(entries: <Object?>[_entry('e1', huge, 1)])), isFalse);
      expect(chat.entries.single.text, 'hello');

      // More than the 200 lines an honest export can carry.
      final List<Object?> many = List<Object?>.generate(
        201,
        (int i) => _entry('e$i', 'x', i + 1),
      );
      expect(chat.applySyncState(frame(entries: many)), isFalse);
      expect(chat.entries.single.text, 'hello');

      // Two copies of the named session in one frame.
      final Map<String, Object?> one = <String, Object?>{
        'id': id,
        'createdAt': created,
        'updatedAt': created,
        'entries': <Object?>[_entry('e1', 'x', 1)],
      };
      expect(chat.applySyncState(frame(sessions: <Object?>[one, one])), isFalse);
      expect(chat.entries.single.text, 'hello');
    });

    test('an incoming frame cannot edit an existing line, but can add one', () async {
      final ChatLog chat = ChatLog(store: MemoryChatLogStore());
      chat.save(<ChatEntry>[
        const ChatEntry('keep me', mine: true, id: 'e1', at: 1),
      ]);
      final String id = chat.activeSessionId!;
      final String created = DateTime.now().toIso8601String();
      final DateTime updated = DateTime.now().add(const Duration(seconds: 1));
      final Map<String, dynamic> incoming = <String, dynamic>{
        'v': 1,
        'sessionId': id,
        'sessions': <Object?>[
          <String, Object?>{
            'id': id,
            'createdAt': created,
            'updatedAt': updated.toIso8601String(),
            'title': 'renamed by peer',
            'entries': <Object?>[
              _entry('e1', 'OVERWRITTEN', 1),
              _entry('e2', 'added', 2),
            ],
          },
        ],
        'deleted': <String, int>{},
      };
      expect(chat.applySyncState(incoming), isTrue);
      final ChatSession session = chat.sessions.singleWhere((ChatSession s) => s.id == id);
      expect(session.entries.firstWhere((ChatEntry e) => e.id == 'e1').text, 'keep me');
      expect(session.entries.any((ChatEntry e) => e.text == 'OVERWRITTEN'), isFalse);
      expect(session.entries.any((ChatEntry e) => e.text == 'added'), isTrue);
      expect(session.title, 'renamed by peer');

      // A tombstone removes the syncable copy, and a later old copy cannot return.
      expect(
        chat.applySyncState(<String, dynamic>{
          'v': 1,
          'sessionId': id,
          'sessions': <Object?>[],
          'deleted': <String, int>{id: DateTime.now().microsecondsSinceEpoch},
        }),
        isTrue,
      );
      expect(chat.sessions.any((ChatSession s) => s.id == id), isFalse);
      expect(
        chat.applySyncState(<String, dynamic>{
          'v': 1,
          'sessionId': id,
          'sessions': <Object?>[
            <String, Object?>{
              'id': id,
              'createdAt': created,
              'updatedAt': updated.toIso8601String(),
              'entries': <Object?>[_entry('e3', 'old copy', 3)],
            },
          ],
          'deleted': <String, int>{},
        }),
        isFalse,
      );
    });
  });

  group('delete everything and attachments', () {
    test('clearAll removes chat content, keeps tombstones and blocks an old copy after restart', () async {
      final Directory dir = await Directory.systemTemp.createTemp('nexus_r36_clear_');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final DocumentsChatLogStore store = DocumentsChatLogStore(
        directory: () async => dir,
      );
      final ChatLog chat = ChatLog(store: store, sessions: store);
      await chat.attach();
      chat.save(const <ChatEntry>[
        ChatEntry('TOP-SECRET-CHAT-LINE', mine: true),
      ]);
      final String id = chat.activeSessionId!;
      final List<String> changed = <String>[];
      final StreamSubscription<String> sub = chat.localChanges.listen(changed.add);
      addTearDown(sub.cancel);

      await chat.clearAll();
      await store.flush();
      expect(chat.sessionCount, 0);
      expect(chat.entries, isEmpty);
      expect(chat.deletedSessions.containsKey(id), isTrue);
      expect(changed, contains(id));

      final ChatSessionData? stored = await store.readSessions();
      expect(stored, isNotNull);
      expect(stored!.sessions, isEmpty);
      expect(stored.deletedAt.containsKey(id), isTrue);
      expect(
        stored.sessions.any(
          (ChatSession s) => s.entries.any(
            (ChatEntry e) => e.text.contains('TOP-SECRET'),
          ),
        ),
        isFalse,
      );

      // Restart: the tombstone is still there, so a stale synced copy is refused.
      final ChatLog restarted = ChatLog(store: store, sessions: store);
      await restarted.attach();
      expect(restarted.deletedSessions.containsKey(id), isTrue);
      final ChatSession stale = ChatSession(
        id: id,
        createdAt: DateTime.utc(2026, 1, 1),
        updatedAt: DateTime.utc(2026, 1, 2),
        entries: const <ChatEntry>[
          ChatEntry('old copy', mine: true, id: 'e1', at: 1),
        ],
      );
      expect(
        restarted.applySyncState(<String, dynamic>{
          'v': 1,
          'sessionId': id,
          'sessions': <Object?>[stale.toSyncJson()],
          'deleted': <String, int>{},
        }),
        isFalse,
      );
      expect(restarted.sessions.any((ChatSession s) => s.id == id), isFalse);
    });

    test('deleting a chat removes only its unreferenced attachment copies', () async {
      final Directory root = await Directory.systemTemp.createTemp('nexus_r36_attach_');
      addTearDown(() async {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      });
      final Directory folder = Directory('${root.path}/attachments');
      await folder.create(recursive: true);
      final File outside = File('${root.path}/original-photo.jpg');
      final File one = File('${folder.path}/photo-1.jpg');
      final File two = File('${folder.path}/photo-2.jpg');
      await outside.writeAsString('original');
      await one.writeAsString('one');
      await two.writeAsString('two');
      AttachmentStore.override = () => AttachmentStore(
        directory: () async => folder,
      );
      addTearDown(() => AttachmentStore.override = null);

      final ChatLog chat = ChatLog(store: MemoryChatLogStore());
      chat.save(<ChatEntry>[
        ChatEntry('photo one', mine: true, filePath: one.path),
        ChatEntry('gallery source', mine: true, filePath: outside.path),
      ]);
      final String first = chat.activeSessionId!;
      chat.newChat();
      chat.save(<ChatEntry>[
        ChatEntry('photo two', mine: true, filePath: two.path),
      ]);
      final String second = chat.activeSessionId!;

      await deleteChatSessionsWithAttachments(chat, <String>[first]);
      expect(one.existsSync(), isFalse);
      expect(outside.existsSync(), isTrue, reason: 'a source outside the folder must stay');
      expect(two.existsSync(), isTrue);
      expect(chat.sessions.any((ChatSession s) => s.id == first), isFalse);

      await deleteChatSessionsWithAttachments(chat, <String>[second]);
      expect(two.existsSync(), isFalse);
      expect(outside.existsSync(), isTrue);
    });

    test('QueryLog clear removes raw lines, rotated page and queued lines', () async {
      final Directory dir = await Directory.systemTemp.createTemp('nexus_r36_query_');
      addTearDown(() async {
        QueryLog.i.resetForTest();
        QueryLog.directoryOverride = null;
        QueryLog.flushDelay = const Duration(seconds: 3);
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      QueryLog.directoryOverride = dir;
      QueryLog.flushDelay = const Duration(milliseconds: 10);
      QueryLog.i.ask('PRIVATE QUESTION 123', 'ok', 'local', '');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final File log = File('${dir.path}/assistant_log.jsonl');
      expect(log.existsSync(), isTrue);
      final File rotated = File('${log.path}.1');
      rotated.writeAsStringSync('old PRIVATE QUESTION');

      await QueryLog.i.clear();
      expect(log.existsSync(), isFalse);
      expect(rotated.existsSync(), isFalse);

      QueryLog.flushDelay = const Duration(seconds: 30);
      QueryLog.i.ask('QUEUED PRIVATE QUESTION', 'ok', 'local', '');
      await QueryLog.i.clear();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(log.existsSync(), isFalse);
      expect(await QueryLog.i.readAll(), isEmpty);
    });
  });

  test('a removed device cannot send a chat back to the device that forgot it', () async {
    final Directory tmp = await Directory.systemTemp.createTemp('nexus_r36_removed_');
    final (MeshService a, MeshService b) = await _pairedMeshes(tmp);
    final ChatLog chatA = ChatLog(store: MemoryChatLogStore());
    final ChatLog chatB = ChatLog(store: MemoryChatLogStore());
    final ChatSyncBridge bridgeA = ChatSyncBridge(mesh: a, chat: chatA);
    final ChatSyncBridge bridgeB = ChatSyncBridge(mesh: b, chat: chatB);
    addTearDown(() async {
      bridgeA.dispose();
      bridgeB.dispose();
      await a.stop();
      await b.stop();
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    await a.setDeviceScopes('r36-b', <PairScope>{PairScope.chat}, freshYes: true);
    await b.setDeviceScopes('r36-a', <PairScope>{PairScope.chat}, freshYes: true);
    await _waitFor(() => a.canSyncChatsWith('r36-b') && b.canSyncChatsWith('r36-a'));

    await b.forgetDevice('r36-a');
    expect(b.pairedDevices.any((PairedDevice p) => p.id == 'r36-a'), isFalse);

    chatA.save(const <ChatEntry>[
      ChatEntry('R36 SECRET AFTER REMOVAL', mine: true),
    ]);
    await bridgeA.flush();
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(
      chatB.sessions.any(
        (ChatSession s) => s.entries.any(
          (ChatEntry e) => e.text.contains('R36 SECRET AFTER REMOVAL'),
        ),
      ),
      isFalse,
      reason: 'a forgotten peer must not be able to write its chat back',
    );
  });
}
