// Chat sync across paired devices, with per-chat filters.
//
// These tests use two real meshes on loopback and two real ChatLogs writing to
// temporary folders. The wire, the pairing keys, the per-device permission
// guard and the merge are the shipped ones; nothing about sync is mocked.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/pair_scope.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/chat_sync_bridge.dart';
import 'package:nexus/mesh/mesh_service.dart';

class _FakeClipboard implements ClipboardBackend {
  String? value;
  @override
  Future<String?> readText() async => value;
  @override
  Future<void> writeText(String text) async => value = text;
}

Future<int> _freePort() async {
  final ServerSocket probe = await ServerSocket.bind(
    InternetAddress.loopbackIPv4,
    0,
  );
  final int port = probe.port;
  await probe.close();
  return port;
}

Future<void> _waitFor(
  FutureOr<bool> Function() condition, {
  Duration timeout = const Duration(seconds: 12),
  String? reason,
}) async {
  final Stopwatch watch = Stopwatch()..start();
  while (!await condition()) {
    if (watch.elapsed > timeout) {
      fail(reason ?? 'condition never became true within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

void main() {
  group('the chat log sync model', () {
    late Directory tmp;
    final List<DocumentsChatLogStore> stores = <DocumentsChatLogStore>[];
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('nexus_chat_model_');
      stores.clear();
    });
    tearDown(() async {
      for (final DocumentsChatLogStore store in stores) {
        await store.flush();
      }
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    Future<ChatLog> makeChat(String name) async {
      final DocumentsChatLogStore store = DocumentsChatLogStore(
        directory: () async => Directory('${tmp.path}/$name'),
      );
      stores.add(store);
      final ChatLog chat = ChatLog(store: store, sessions: store);
      await chat.attach();
      return chat;
    }

    test('legacy lines get stable ids and order, and survive a restart', () async {
      final DocumentsChatLogStore store = DocumentsChatLogStore(
        directory: () async => Directory('${tmp.path}/legacy'),
      );
      stores.add(store);
      await store.writeSessions(
        <ChatSession>[
          ChatSession(
            id: 'chat-old',
            createdAt: DateTime.utc(2026, 10, 19),
            updatedAt: DateTime.utc(2026, 10, 19),
            entries: const <ChatEntry>[
              ChatEntry('hello', mine: true),
              ChatEntry('hi there'),
            ],
          ),
        ],
        'chat-old',
      );
      final ChatLog first = ChatLog(store: store, sessions: store);
      await first.attach();
      final List<ChatEntry> stamped = first.entries;
      expect(stamped, hasLength(2));
      expect(stamped.every((ChatEntry e) => e.id != null && e.at! > 0), isTrue);
      expect(stamped[0].at!, lessThan(stamped[1].at!));

      // A save from the screen keeps the same ids, so the line is not doubled
      // on another device.
      first.save(const <ChatEntry>[ChatEntry('hello', mine: true), ChatEntry('hi there')]);
      expect(first.entries[0].id, stamped[0].id);
      expect(first.entries[1].id, stamped[1].id);

      first.renameSession('chat-old', 'Renamed');
      first.togglePinned('chat-old');
      first.setLocalOnly('chat-old', true);
      await store.flush();

      final ChatLog second = ChatLog(store: store, sessions: store);
      await second.attach();
      expect(second.entries.map((ChatEntry e) => e.id), <String?>[
        stamped[0].id,
        stamped[1].id,
      ]);
      expect(second.activeSession!.customTitle, 'Renamed');
      expect(second.activeSession!.pinned, isTrue);
      expect(second.activeSession!.localOnly, isTrue);
    });

    test('export filters local-only and incognito, strips paths, and caps size', () async {
      final ChatLog chat = await makeChat('export');
      chat.save(const <ChatEntry>[
        ChatEntry(
          'Photo attached',
          mine: true,
          imagePath: '/private/phone/photo.jpg',
          filePath: '/private/phone/doc.pdf',
        ),
        ChatEntry('Normal answer', sourceLabel: 'tvcraft01-pc'),
      ]);
      final String normalId = chat.activeSessionId!;

      chat.newChat();
      final String localId = chat.activeSessionId!;
      chat.setLocalOnly(localId, true);
      chat.save(const <ChatEntry>[ChatEntry('local secret', mine: true)]);

      chat.newChat(incognito: true);
      final String incognitoId = chat.activeSessionId!;
      chat.save(const <ChatEntry>[ChatEntry('incognito secret', mine: true)]);

      // A wide request (no named conversation) exports nothing at all.
      final Map<String, dynamic> wide = chat.exportSyncState();
      expect(wide['sessionId'], isNull);
      expect(wide['sessions'], isEmpty);
      expect(wide['deleted'], isEmpty);

      // A named sync exports only that one conversation.
      final Map<String, dynamic> exported = chat.exportSyncState(
        sessionId: normalId,
      );
      expect(exported['sessionId'], normalId);
      final List<dynamic> sessions = exported['sessions'] as List<dynamic>;
      expect(sessions, hasLength(1));
      final Map<String, dynamic> row =
          Map<String, dynamic>.from(sessions.single as Map);
      expect(row['id'], normalId);
      final List<dynamic> entries = row['entries'] as List<dynamic>;
      final Map<String, dynamic> photo =
          Map<String, dynamic>.from(entries.first as Map);
      expect(photo.containsKey('image'), isFalse);
      expect(photo.containsKey('images'), isFalse);
      expect(photo.containsKey('file'), isFalse);
      expect(photo['text'], 'Photo attached');
      expect((entries.last as Map)['sourceLabel'], 'tvcraft01-pc');

      // Private chats export nothing even when named.
      expect(
        (chat.exportSyncState(sessionId: localId)['sessions'] as List),
        isEmpty,
      );
      expect(
        (chat.exportSyncState(sessionId: incognitoId)['sessions'] as List),
        isEmpty,
      );

      expect(chat.activeSession!.incognito, isTrue);
      expect(chat.sessions.any((ChatSession s) => s.id == localId), isTrue);
      expect(chat.sessions.any((ChatSession s) => s.id == incognitoId), isTrue);

      // A big history stays under the frame budget and keeps the newest lines.
      final ChatLog big = await makeChat('big');
      big.save(<ChatEntry>[
        for (int i = 0; i < 4000; i++)
          ChatEntry('line $i ${'x' * 160}', mine: i.isEven),
      ]);
      final Map<String, dynamic> capped = big.exportSyncState(
        sessionId: big.activeSessionId!,
      );
      expect(jsonEncode(capped).length, lessThanOrEqualTo(460 * 1024 + 64));
      final List<dynamic> cappedEntries =
          ((capped['sessions'] as List<dynamic>).single as Map)['entries']
              as List<dynamic>;
      expect((cappedEntries.last as Map)['text'], contains('line 3999'));
    });

    test('named sync carries one chat; wide frames with other chats are refused',
        () async {
      final ChatLog chat = await makeChat('named');
      chat.save(const <ChatEntry>[ChatEntry('First chat', mine: true)]);
      final String firstId = chat.activeSessionId!;
      chat.newChat();
      chat.save(const <ChatEntry>[ChatEntry('Second chat', mine: true)]);
      final String secondId = chat.activeSessionId!;

      final Map<String, dynamic> named = chat.exportSyncState(
        sessionId: firstId,
      );
      final List<dynamic> rows = named['sessions'] as List<dynamic>;
      expect(rows, hasLength(1));
      expect((rows.single as Map)['id'], firstId);
      expect(jsonEncode(named), isNot(contains('Second chat')));

      // Another device accepts the named conversation ...
      final ChatLog target = await makeChat('named-target');
      expect(target.applySyncState(named), isTrue);
      expect(target.sessions.any((ChatSession s) => s.id == firstId), isTrue);

      // ... but refuses a wide frame with no name, and a frame that names one
      // conversation while carrying another's data.
      final Map<String, dynamic> wideWithAll = <String, dynamic>{
        'v': 1,
        'rev': chat.syncRevision,
        'sessions': <Map<String, Object?>>[
          ChatSession(
            id: firstId,
            createdAt: DateTime.utc(2026, 1, 1),
            updatedAt: DateTime.utc(2026, 1, 1),
            entries: const <ChatEntry>[ChatEntry('Sneaky one')],
          ).toSyncJson(),
          ChatSession(
            id: secondId,
            createdAt: DateTime.utc(2026, 1, 1),
            updatedAt: DateTime.utc(2026, 1, 1),
            entries: const <ChatEntry>[ChatEntry('Sneaky two')],
          ).toSyncJson(),
        ],
        'deleted': <String, int>{},
      };
      expect(target.applySyncState(wideWithAll), isFalse);
      expect(
        target.sessions.any(
          (ChatSession s) => s.entries.any(
            (ChatEntry e) => e.text.startsWith('Sneaky'),
          ),
        ),
        isFalse,
      );
      final Map<String, dynamic> mislabeled = <String, dynamic>{
        ...wideWithAll,
        'sessionId': firstId,
      };
      expect(target.applySyncState(mislabeled), isFalse);
      expect(
        target.sessions.any(
          (ChatSession s) => s.entries.any(
            (ChatEntry e) => e.text.startsWith('Sneaky'),
          ),
        ),
        isFalse,
      );
    });

    test('a tombstone survives a restart and removes a synced session', () async {
      final Directory dir = Directory('${tmp.path}/tomb');
      final DocumentsChatLogStore store = DocumentsChatLogStore(
        directory: () async => dir,
      );
      stores.add(store);
      final ChatLog chat = ChatLog(store: store, sessions: store);
      await chat.attach();
      chat.save(const <ChatEntry>[ChatEntry('bye', mine: true)]);
      final String id = chat.activeSessionId!;
      chat.deleteSessions(<String>[id]);
      await store.flush();

      final ChatLog next = ChatLog(store: store, sessions: store);
      await next.attach();
      expect(next.deletedSessions.containsKey(id), isTrue);
      expect(next.sessions.any((ChatSession s) => s.id == id), isFalse);

      final ChatLog other = await makeChat('tomb-other');
      other.save(const <ChatEntry>[ChatEntry('stale copy', mine: true)]);
      final ChatSession stale = other.sessions.single;
      other.applySyncState(<String, dynamic>{
        'v': 1,
        'sessionId': id,
        'sessions': <Map<String, Object?>>[
          ChatSession(
            id: id,
            createdAt: stale.createdAt,
            updatedAt: stale.updatedAt,
            entries: <ChatEntry>[
              ChatEntry('copy', mine: true, id: 'e1', at: 1),
            ],
          ).toSyncJson(),
        ],
        'deleted': <String, int>{id: 123},
      });
      expect(other.sessions.any((ChatSession s) => s.id == id), isFalse);
    });
  });

  group('chat sync over two real meshes', () {
    late Directory tmp;
    late NexusStore storeA;
    late NexusStore storeB;
    late MeshService meshA;
    late MeshService meshB;
    late ChatLog chatA;
    late ChatLog chatB;
    late ChatSyncBridge bridgeA;
    late ChatSyncBridge bridgeB;
    late DocumentsChatLogStore storeLogA;
    late DocumentsChatLogStore storeLogB;

    final DeviceInfo idA = DeviceInfo(
      id: 'sync-a',
      name: 'Study PC',
      platform: 'linux',
    );
    final DeviceInfo idB = DeviceInfo(
      id: 'sync-b',
      name: 'Kit Phone',
      platform: 'android',
    );

    setUp(() async {
      SecureSecrets.setStoreForTesting(MemorySecretStore());
      tmp = await Directory.systemTemp.createTemp('nexus_chat_sync_mesh_');
      storeA = NexusStore(explicitPath: '${tmp.path}/a.json')
        ..port = await _freePort()
        ..pairingEnabled = true;
      storeB = NexusStore(explicitPath: '${tmp.path}/b.json')
        ..port = await _freePort()
        ..pairingEnabled = true;
      await storeA.save();
      await storeB.save();
      meshA = MeshService(
        identity: idA,
        store: storeA,
        clipboard: _FakeClipboard(),
        onlineWindow: const Duration(seconds: 3),
        visibleWindow: const Duration(seconds: 3),
        heartbeatInterval: const Duration(seconds: 2),
        connectTimeout: const Duration(milliseconds: 300),
      );
      meshB = MeshService(
        identity: idB,
        store: storeB,
        clipboard: _FakeClipboard(),
        onlineWindow: const Duration(seconds: 3),
        visibleWindow: const Duration(seconds: 3),
        heartbeatInterval: const Duration(seconds: 2),
        connectTimeout: const Duration(milliseconds: 300),
      );
      final String root = tmp.path;
      storeLogA = DocumentsChatLogStore(
        directory: () async => Directory('$root/chatsA'),
      );
      storeLogB = DocumentsChatLogStore(
        directory: () async => Directory('$root/chatsB'),
      );
      chatA = ChatLog(store: storeLogA, sessions: storeLogA);
      chatB = ChatLog(store: storeLogB, sessions: storeLogB);
      await chatA.attach();
      await chatB.attach();
      bridgeA = ChatSyncBridge(mesh: meshA, chat: chatA);
      bridgeB = ChatSyncBridge(mesh: meshB, chat: chatB);
    });

    tearDown(() async {
      bridgeA.dispose();
      bridgeB.dispose();
      await meshA.stop();
      await meshB.stop();
      await storeLogA.flush();
      await storeLogB.flush();
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    Future<void> pair() async {
      await meshA.start();
      await meshB.start();
      final PairingSession session = meshA.beginPairing();
      final PairResult result = await meshB.pairWith(
        address: '127.0.0.1',
        port: meshA.port,
        code: session.code,
      );
      expect(result.ok, isTrue, reason: result.error);
      await _waitFor(
        () =>
            meshA.pairedDevices.any((PairedDevice p) => p.id == 'sync-b') &&
            meshB.pairedDevices.any((PairedDevice p) => p.id == 'sync-a'),
        reason: 'pairing did not appear on both devices',
      );
    }

    Future<void> enableSync() async {
      expect(
        await meshA.setDeviceScopes(
          'sync-b',
          <PairScope>{PairScope.chat},
          freshYes: true,
        ),
        isTrue,
      );
      expect(
        await meshB.setDeviceScopes(
          'sync-a',
          <PairScope>{PairScope.chat},
          freshYes: true,
        ),
        isTrue,
      );
      await _waitFor(
        () =>
            meshA.canSyncChatsWith('sync-b') &&
            meshB.canSyncChatsWith('sync-a'),
        reason:
            'sync permission/presence never became ready '
            '(A grants=${storeA.grantedPermissions('sync-b')} '
            'peer=${storeA.peerGrants('sync-b')}, '
            'B grants=${storeB.grantedPermissions('sync-a')} '
            'peer=${storeB.peerGrants('sync-a')})',
      );
    }

    test('a chat made on either device appears on the other, same order and source', () async {
      await pair();
      await enableSync();

      // A → B: question and answer, with the PC as the answer's source.
      chatA.save(const <ChatEntry>[
        ChatEntry('What is the weather?', mine: true),
        ChatEntry('Warm and clear.', sourceLabel: 'tvcraft01-pc'),
      ]);
      await bridgeA.flush();
      await _waitFor(
        () => chatB.sessions.any(
          (ChatSession s) =>
              s.entries.length == 2 &&
              s.entries.first.text == 'What is the weather?',
        ),
        reason: 'B never received A\'s chat',
      );
      ChatSession onB = chatB.sessions.singleWhere(
        (ChatSession s) => s.entries.first.text == 'What is the weather?',
      );
      final String sharedId = onB.id;
      expect(onB.entries.map((ChatEntry e) => e.text).toList(), <String>[
        'What is the weather?',
        'Warm and clear.',
      ]);
      expect(onB.entries.first.mine, isTrue);
      expect(onB.entries.last.sourceLabel, 'tvcraft01-pc');

      // B → A: the phone adds its own line to the same chat.
      chatB.selectSession(sharedId);
      chatB.save(<ChatEntry>[
        ...chatB.entries,
        const ChatEntry('Thanks', mine: true),
      ]);
      await bridgeB.flush();
      await _waitFor(
        () =>
            chatA.sessions.any(
              (ChatSession s) =>
                  s.id == sharedId && s.entries.length == 3,
            ),
        reason: 'A never received B\'s update',
      );
      final ChatSession onA = chatA.sessions.firstWhere(
        (ChatSession s) => s.id == sharedId,
      );
      expect(onA.entries.map((ChatEntry e) => e.text).toList(), <String>[
        'What is the weather?',
        'Warm and clear.',
        'Thanks',
      ]);

      // B starts a new chat; it becomes a session on A too.
      chatB.newChat();
      chatB.save(const <ChatEntry>[ChatEntry('From the phone', mine: true)]);
      await bridgeB.flush();
      await _waitFor(
        () => chatA.sessions.any(
          (ChatSession s) =>
              s.entries.isNotEmpty &&
              s.entries.first.text == 'From the phone',
        ),
        reason: 'A never received B\'s new chat',
      );
    });

    test('a new device gets old synced chats, but never local-only or incognito ones', () async {
      // These exist before B is paired, like a PC that has been in use.
      chatA.save(const <ChatEntry>[ChatEntry('Normal old chat', mine: true)]);
      final String normalId = chatA.activeSessionId!;
      chatA.newChat();
      final String localId = chatA.activeSessionId!;
      chatA.setLocalOnly(localId, true);
      chatA.save(const <ChatEntry>[ChatEntry('Device-only note', mine: true)]);
      chatA.newChat(incognito: true);
      final String incognitoId = chatA.activeSessionId!;
      chatA.save(const <ChatEntry>[ChatEntry('Private note', mine: true)]);
      expect(chatA.sessions, hasLength(3));
      // The open conversation is the line that syncs; keep the normal one open.
      chatA.selectSession(normalId);

      await pair();
      await enableSync();
      await _waitFor(
        () => chatB.sessions.any((ChatSession s) => s.id == normalId),
        reason: 'the new device never received the existing synced chat',
      );

      // Give any stray frame time to arrive.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final Iterable<String> titles = chatB.sessions
          .where((ChatSession s) => s.entries.isNotEmpty)
          .map((ChatSession s) => s.entries.first.text);
      expect(titles, contains('Normal old chat'));
      expect(titles, isNot(contains('Device-only note')));
      expect(titles, isNot(contains('Private note')));
      expect(chatA.sessions.any((ChatSession s) => s.id == localId), isTrue);
      expect(
        chatA.sessions.firstWhere((ChatSession s) => s.id == incognitoId).incognito,
        isTrue,
      );
      expect(chatA.activeSession!.id, normalId);
    });

    test('a local-only chat never leaves, and turning the switch on removes the remote copy', () async {
      await pair();
      await enableSync();

      chatA.save(const <ChatEntry>[ChatEntry('Synced first', mine: true)]);
      final String id = chatA.activeSessionId!;
      await bridgeA.flush();
      await _waitFor(
        () => chatB.sessions.any((ChatSession s) => s.id == id),
        reason: 'the synced copy never reached B',
      );

      chatA.setLocalOnly(id, true);
      await bridgeA.flush();
      await _waitFor(
        () => !chatB.sessions.any((ChatSession s) => s.id == id),
        reason: 'turning local-only on did not remove the copy on B',
      );
      expect(chatA.sessions.any((ChatSession s) => s.id == id), isTrue);

      // New lines written while it is local-only never travel either.
      chatA.save(<ChatEntry>[
        ...chatA.entries,
        const ChatEntry('Still mine', mine: true),
      ]);
      await bridgeA.flush();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(chatB.sessions.any((ChatSession s) => s.id == id), isFalse);
    });

    test('an incognito chat never syncs', () async {
      await pair();
      await enableSync();

      chatA.newChat(incognito: true);
      chatA.save(const <ChatEntry>[ChatEntry('Top secret', mine: true)]);
      final String id = chatA.activeSessionId!;
      await bridgeA.flush();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(chatB.sessions.any((ChatSession s) => s.id == id), isFalse);
      expect(chatB.sessions.any((ChatSession s) => s.entries.any(
            (ChatEntry e) => e.text == 'Top secret',
          )), isFalse);
      expect(chatA.sessions.any((ChatSession s) => s.id == id), isTrue);
      expect(chatA.activeSession!.incognito, isTrue);

      // Marking an already-synced chat incognito also removes it elsewhere.
      chatA.newChat();
      chatA.save(const <ChatEntry>[ChatEntry('Shared then private', mine: true)]);
      final String sharedId = chatA.activeSessionId!;
      await bridgeA.flush();
      await _waitFor(
        () => chatB.sessions.any((ChatSession s) => s.id == sharedId),
        reason: 'the shared chat never reached B',
      );
      chatA.setIncognito(sharedId, true);
      await bridgeA.flush();
      await _waitFor(
        () => !chatB.sessions.any((ChatSession s) => s.id == sharedId),
        reason: 'marking incognito did not remove the remote copy',
      );
    });

    test('deleting a chat deletes it on the paired device', () async {
      await pair();
      await enableSync();

      chatA.save(const <ChatEntry>[ChatEntry('Delete me', mine: true)]);
      final String id = chatA.activeSessionId!;
      await bridgeA.flush();
      await _waitFor(
        () => chatB.sessions.any((ChatSession s) => s.id == id),
        reason: 'the chat never reached B',
      );

      chatA.deleteSessions(<String>[id]);
      await bridgeA.flush();
      await _waitFor(
        () => !chatB.sessions.any((ChatSession s) => s.id == id),
        reason: 'the deletion did not reach B',
      );
      expect(chatA.sessions.any((ChatSession s) => s.id == id), isFalse);
      expect(chatA.deletedSessions.containsKey(id), isTrue);
    });

    test('offline edits merge when both devices come back online', () async {
      await pair();
      await enableSync();

      chatA.save(const <ChatEntry>[
        ChatEntry('Shared question', mine: true),
        ChatEntry('Shared answer'),
      ]);
      final String sharedId = chatA.activeSessionId!;
      await bridgeA.flush();
      await _waitFor(
        () => chatB.sessions.any((ChatSession s) => s.id == sharedId),
        reason: 'the shared chat never reached B',
      );

      // Both devices go away.
      await meshA.stop();
      await meshB.stop();

      // A edits the shared chat and starts a new one while offline.
      chatA.selectSession(sharedId);
      chatA.save(<ChatEntry>[
        ...chatA.entries,
        const ChatEntry('Offline edit from A', mine: true),
      ]);
      chatA.newChat();
      chatA.save(const <ChatEntry>[ChatEntry('Offline chat A', mine: true)]);

      // B edits the same shared chat and starts a different new one.
      chatB.selectSession(sharedId);
      chatB.save(<ChatEntry>[
        ...chatB.entries,
        const ChatEntry('Offline edit from B', mine: true),
      ]);
      chatB.newChat();
      chatB.save(const <ChatEntry>[ChatEntry('Offline chat B', mine: true)]);

      // They meet again.
      await meshA.start();
      await meshB.start();
      await Future.wait(<Future<void>>[meshA.beat(), meshB.beat()]);
      await _waitFor(
        () {
          final ChatSession? a = _sessionOrNull(chatA, sharedId);
          final ChatSession? b = _sessionOrNull(chatB, sharedId);
          return a != null &&
              b != null &&
              a.entries.length == 4 &&
              b.entries.length == 4 &&
              chatA.sessions.any(
                (ChatSession s) =>
                    s.entries.isNotEmpty &&
                    s.entries.first.text == 'Offline chat B',
              ) &&
              chatB.sessions.any(
                (ChatSession s) =>
                    s.entries.isNotEmpty &&
                    s.entries.first.text == 'Offline chat A',
              );
        },
        timeout: const Duration(seconds: 45),
        reason:
            'offline edits did not merge '
            '(A shared=${_sessionOrNull(chatA, sharedId)?.entries.length}, '
            'B shared=${_sessionOrNull(chatB, sharedId)?.entries.length}, '
            'A sessions=${chatA.sessions.map((s) => s.title).toList()}, '
            'B sessions=${chatB.sessions.map((s) => s.title).toList()})',
      );

      final List<String> orderA = _sessionOrNull(chatA, sharedId)!
          .entries
          .map((ChatEntry e) => e.text)
          .toList();
      final List<String> orderB = _sessionOrNull(chatB, sharedId)!
          .entries
          .map((ChatEntry e) => e.text)
          .toList();
      expect(orderA, orderB, reason: 'both devices must show the same order');
      expect(orderA.take(2), <String>['Shared question', 'Shared answer']);
      expect(orderA, containsAll(<String>['Offline edit from A', 'Offline edit from B']));
    }, timeout: const Timeout(Duration(seconds: 120)));

    test('an offline delete wins over a stale offline edit', () async {
      await pair();
      await enableSync();

      chatA.save(const <ChatEntry>[ChatEntry('Shared to delete', mine: true)]);
      final String sharedId = chatA.activeSessionId!;
      await bridgeA.flush();
      await _waitFor(
        () => chatB.sessions.any((ChatSession s) => s.id == sharedId),
        reason: 'the chat never reached B',
      );

      await meshA.stop();
      await meshB.stop();
      chatA.deleteSessions(<String>[sharedId]);
      chatB.selectSession(sharedId);
      chatB.save(<ChatEntry>[
        ...chatB.entries,
        const ChatEntry('Late edit on B', mine: true),
      ]);

      await meshA.start();
      await meshB.start();
      await Future.wait(<Future<void>>[meshA.beat(), meshB.beat()]);
      await _waitFor(
        () =>
            !chatA.sessions.any((ChatSession s) => s.id == sharedId) &&
            !chatB.sessions.any((ChatSession s) => s.id == sharedId),
        timeout: const Duration(seconds: 45),
        reason: 'the offline delete did not remove both copies',
      );
    }, timeout: const Timeout(Duration(seconds: 120)));

    test('a device that has not granted sync receives nothing', () async {
      await pair();
      await enableSync();

      // B revokes the permission locally without announcing it. A still
      // believes sync is allowed and sends a snapshot; B's serving-side guard
      // must drop it.
      await storeB.applyScopeChange(
        'sync-a',
        const <PairScope>[],
        source: 'test-local-revoke',
      );
      await storeB.save();
      expect(
        meshB.hasPermission('sync-a', NexusPermission.syncChats),
        isFalse,
      );
      expect(
        meshA.canSyncChatsWith('sync-b'),
        isTrue,
        reason: 'A should still believe it may send for this guard test',
      );

      chatA.save(const <ChatEntry>[ChatEntry('Should be refused', mine: true)]);
      await bridgeA.flush();
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(
        chatB.sessions.any((ChatSession s) => s.entries.any(
              (ChatEntry e) => e.text == 'Should be refused',
            )),
        isFalse,
        reason: 'B received a chat without granting the sync permission',
      );
    });

    test('a removed device receives nothing after it is forgotten', () async {
      await pair();
      await enableSync();

      // B forgets A. A still has B paired and believes sync is allowed.
      await meshB.forgetDevice('sync-a');
      await _waitFor(
        () => meshB.pairedDevices.every((PairedDevice p) => p.id != 'sync-a'),
        reason: 'B did not forget A',
      );
      expect(
        meshA.canSyncChatsWith('sync-b'),
        isTrue,
        reason: 'A cannot know B forgot it until B says so',
      );

      chatA.save(const <ChatEntry>[ChatEntry('After removal', mine: true)]);
      await bridgeA.flush();
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(
        chatB.sessions.any((ChatSession s) => s.entries.any(
              (ChatEntry e) => e.text == 'After removal',
            )),
        isFalse,
        reason: 'a forgotten device must not receive chats',
      );
    });
  });
}

ChatSession? _sessionOrNull(ChatLog chat, String id) {
  for (final ChatSession session in chat.sessions) {
    if (session.id == id) return session;
  }
  return null;
}
