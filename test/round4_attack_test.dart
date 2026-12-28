// Round-four attacks on the round-three secret store and named chat sync.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/pair_token.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/voiceprint.dart';
import 'package:nexus/mesh/chat_sync_bridge.dart';
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/core/pair_scope.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _BrokenSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => throw StateError('keystore broken');

  @override
  Future<void> write(String key, String value) async =>
      throw StateError('keystore broken');

  @override
  Future<void> delete(String key) async =>
      throw StateError('keystore broken');
}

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
  group('secret store failure attacks', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('nexus_r4_secret_');
      SharedPreferences.setMockInitialValues(<String, Object>{});
      SecureSecrets.setStoreForTesting(_BrokenSecrets());
      PairToken.debugReset();
    });

    tearDown(() async {
      PairToken.debugReset();
      SecureSecrets.setStoreForTesting(null);
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    test('broken secure store never leaves a plain pair token or uses it',
        () async {
      const String legacy = 'legacy-pair-token-0123456789abcdef';
      SharedPreferences.setMockInitialValues(<String, Object>{
        kPairTokenKey: legacy,
      });
      final String token = await PairToken.current();
      expect(token, isNot(legacy));
      expect(token.length, greaterThanOrEqualTo(40));
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey(kPairTokenKey), isFalse);
    });

    test('broken secure store clears plain bridge token instead of keeping it',
        () async {
      final String path = '${tmp.path}/state.json';
      final NexusStore store = NexusStore(explicitPath: path)
        ..bridgeToken = 'legacy-bridge-token-1234567890abcdef';
      await store.save();

      final String? migrated = await SecureSecrets.migrateLegacyBridgeToken(
        store,
      );
      expect(migrated, isNull);
      expect(store.bridgeToken, isEmpty);
      final String onDisk = await File(path).readAsString();
      expect(onDisk, isNot(contains('bridgeToken')));
      expect(onDisk, isNot(contains('legacy-bridge-token')));

      final String fresh = await SecureSecrets.bridgeToken(
        store,
        () => 'in-memory-fresh-bridge-token',
      );
      expect(fresh, 'in-memory-fresh-bridge-token');
      await store.save();
      expect(
        await File(path).readAsString(),
        isNot(contains('bridgeToken')),
      );
    });

    test('broken secure store clears plain voiceprint instead of falling back',
        () async {
      final Voiceprint voice = Voiceprint(
        embedding: List<double>.filled(192, 0.1),
      );
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      // Force a mock SharedPreferences instance that has the legacy field.
      SharedPreferences.setMockInitialValues(<String, Object>{
        Voiceprint.storeKey: '{"version":3,"embedding":[1.0]}',
      });
      final Voiceprint? loaded = await Voiceprint.load();
      expect(loaded, isNull);
      final SharedPreferences after = await SharedPreferences.getInstance();
      expect(after.containsKey(Voiceprint.storeKey), isFalse);
      expect(prefs, isNotNull);
      expect(voice.embedding.length, 192);
    });
  });

  group('chat sync model attacks', () {
    late Directory tmp;
    late ChatLog chat;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('nexus_r4_chat_model_');
      final DocumentsChatLogStore store = DocumentsChatLogStore(
        directory: () async => Directory('${tmp.path}/chats'),
      );
      chat = ChatLog(store: store, sessions: store);
      await chat.attach();
      chat.save(const <ChatEntry>[ChatEntry('Active secret', mine: true)]);
      final String activeId = chat.activeSessionId!;
      chat.newChat();
      chat.save(const <ChatEntry>[ChatEntry('Other secret', mine: true)]);
      // Make the first chat active again; both are syncable.
      chat.selectSession(activeId);
    });

    tearDown(() async {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    test('wide and malformed ids export no other conversation', () async {
      final String active = chat.activeSessionId!;
      final String other = chat.sessions.firstWhere((ChatSession s) => s.id != active).id;
      expect((chat.exportSyncState()['sessions'] as List), isEmpty);
      expect(
        (chat.exportSyncState(sessionId: '')['sessions'] as List),
        isEmpty,
      );
      for (final String bad in <String>[
        '../$other',
        '/tmp/$other',
        '${other}\u202e',
        ' $other ',
        'other\\device',
        '$other\x00',
      ]) {
        final Map<String, dynamic> out = chat.exportSyncState(sessionId: bad);
        expect(out['sessions'], isEmpty, reason: 'bad id $bad exported data');
        expect(out['deleted'], isEmpty);
      }
      final Map<String, dynamic> named = chat.exportSyncState(sessionId: other);
      expect((named['sessions'] as List), hasLength(1));
      expect(named.toString(), isNot(contains('Active secret')));
    });

    test('crafted frames cannot apply another conversation or bad ids', () async {
      final String active = chat.activeSessionId!;
      final String other = chat.sessions.firstWhere((ChatSession s) => s.id != active).id;
      final ChatSession fake = ChatSession(
        id: other,
        createdAt: DateTime.utc(2026, 1, 1),
        updatedAt: DateTime.utc(2026, 1, 1),
        entries: const <ChatEntry>[ChatEntry('Injected', mine: true)],
      );
      final Map<String, Object?> row = fake.toSyncJson();
      final List<Map<String, dynamic>> attacks = <Map<String, dynamic>>[
        <String, dynamic>{
          'v': 1,
          'sessions': <Map<String, Object?>>[row],
        },
        <String, dynamic>{
          'v': 1,
          'sessionId': active,
          'sessions': <Map<String, Object?>>[row],
        },
        <String, dynamic>{
          'v': 1,
          'sessionId': 'remote-chat-on-another-device',
          'sessions': <Map<String, Object?>>[row],
        },
        <String, dynamic>{
          'v': 1,
          'sessionId': '',
          'sessions': <Map<String, Object?>>[row],
        },
        <String, dynamic>{
          'v': 1,
          'sessionId': '../$other',
          'sessions': <Map<String, Object?>>[row],
        },
        <String, dynamic>{
          'v': 1,
          'sessionId': '$other\u202e',
          'sessions': <Map<String, Object?>>[row],
        },
        <String, dynamic>{
          'v': 1,
          'sessionId': other,
          'deleted': <String, int>{active: 999999999999999},
        },
      ];
      for (final Map<String, dynamic> attack in attacks) {
        final bool applied = chat.applySyncState(attack);
        expect(applied, isFalse, reason: 'accepted $attack');
      }
      expect(
        chat.sessions.any((ChatSession s) => s.entries.any((ChatEntry e) => e.text == 'Injected')),
        isFalse,
      );
      expect(chat.sessions.any((ChatSession s) => s.id == active), isTrue);
      expect(chat.sessions.any((ChatSession s) => s.id == other), isTrue);
    });
  });

  group('chat sync mesh attack', () {
    late Directory tmp;
    late NexusStore storeA;
    late NexusStore storeB;
    late MeshService meshA;
    late MeshService meshB;
    late ChatLog chatA;
    late ChatLog chatB;
    late ChatSyncBridge bridgeA;
    late ChatSyncBridge bridgeB;
    final DeviceInfo idA = DeviceInfo(
      id: 'r4-sync-a',
      name: 'R4 Study PC',
      platform: 'linux',
    );
    final DeviceInfo idB = DeviceInfo(
      id: 'r4-sync-b',
      name: 'R4 Kit Phone',
      platform: 'android',
    );

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('nexus_r4_chat_mesh_');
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
      final DocumentsChatLogStore logA = DocumentsChatLogStore(
        directory: () async => Directory('${tmp.path}/chatsA'),
      );
      final DocumentsChatLogStore logB = DocumentsChatLogStore(
        directory: () async => Directory('${tmp.path}/chatsB'),
      );
      chatA = ChatLog(store: logA, sessions: logA);
      chatB = ChatLog(store: logB, sessions: logB);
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
            meshA.pairedDevices.any((PairedDevice p) => p.id == idB.id) &&
            meshB.pairedDevices.any((PairedDevice p) => p.id == idA.id),
      );
    }

    Future<void> enableSync() async {
      await meshA.setDeviceScopes(idB.id, <PairScope>{PairScope.chat}, freshYes: true);
      await meshB.setDeviceScopes(idA.id, <PairScope>{PairScope.chat}, freshYes: true);
      await _waitFor(
        () =>
            meshA.canSyncChatsWith(idB.id) &&
            meshB.canSyncChatsWith(idA.id),
        reason: 'sync permission/presence never became ready',
      );
    }

    test('crafted sync frames never echo unrelated chats', () async {
      await pair();
      await enableSync();
      // Take over the callbacks without an automatic bridge push.
      bridgeA.dispose();
      bridgeB.dispose();
      chatA.save(const <ChatEntry>[ChatEntry('Secret active chat', mine: true)]);
      final String activeId = chatA.activeSessionId!;
      chatA.newChat();
      chatA.save(const <ChatEntry>[ChatEntry('Secret dirty chat', mine: true)]);
      final String dirtyId = chatA.activeSessionId!;
      chatA.selectSession(activeId);
      meshA.chatSyncSnapshot = (String id) =>
          chatA.exportSyncState(sessionId: id);
      // Presence-driven pushes are disabled so any reply observed here is a
      // direct response to a crafted frame.
      meshA.chatSyncActiveConversation = null;
      meshA.chatSyncPendingConversations = null;
      meshA.onChatSyncReceived = (String from, Map<String, dynamic> state) async {};

      final List<Map<String, dynamic>> seenOnB = <Map<String, dynamic>>[];
      meshB.onChatSyncReceived = (String from, Map<String, dynamic> state) async {
        seenOnB.add(Map<String, dynamic>.from(state));
      };

      final List<Map<String, dynamic>> silentAttacks = <Map<String, dynamic>>[
        <String, dynamic>{
          'v': 1,
          'sessions': <Map<String, Object?>>[],
          'deleted': <String, int>{},
        },
        <String, dynamic>{
          'v': 1,
          'sessionId': '',
          'sessions': <Map<String, Object?>>[],
          'deleted': <String, int>{},
        },
        <String, dynamic>{
          'v': 1,
          'sessionId': 'remote-chat-on-another-device',
          'sessions': <Map<String, Object?>>[],
          'deleted': <String, int>{},
        },
        <String, dynamic>{
          'v': 1,
          'sessionId': '../$activeId',
          'sessions': <Map<String, Object?>>[],
          'deleted': <String, int>{},
        },
        <String, dynamic>{
          'v': 1,
          'sessionId': '$activeId\u202e',
          'sessions': <Map<String, Object?>>[],
          'deleted': <String, int>{},
        },
      ];
      for (final Map<String, dynamic> frame in silentAttacks) {
        final bool sent = await meshB.debugSendChatSyncFrame(idA.id, frame);
        expect(sent, isTrue, reason: 'could not send $frame');
      }
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(
        seenOnB,
        isEmpty,
        reason: 'wide or invalid sync frame produced a reply: $seenOnB',
      );

      // A frame that names the active conversation may bring back only that
      // conversation, never the dirty one.
      final bool sentNamed = await meshB.debugSendChatSyncFrame(
        idA.id,
        <String, dynamic>{
          'v': 1,
          'sessionId': activeId,
          'sessions': <Map<String, Object?>>[],
          'deleted': <String, int>{},
        },
      );
      expect(sentNamed, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(seenOnB, isNotEmpty);
      for (final Map<String, dynamic> reply in seenOnB) {
        expect(reply['sessionId'], activeId, reason: 'unexpected reply $reply');
        expect(reply.toString(), isNot(contains('Secret dirty chat')));
      }
    });

    test('re-pair clears stale sync revisions and a named chat still syncs',
        () async {
      await pair();
      await enableSync();
      chatA.save(const <ChatEntry>[ChatEntry('Before re-pair', mine: true)]);
      final String id = chatA.activeSessionId!;
      await bridgeA.flush();
      await _waitFor(
        () => chatB.sessions.any((ChatSession s) => s.id == id),
      );

      // Pair again with the same device ids, then sync a new line.
      final PairingSession again = meshA.beginPairing();
      final PairResult result = await meshB.pairWith(
        address: '127.0.0.1',
        port: meshA.port,
        code: again.code,
      );
      expect(result.ok, isTrue, reason: result.error);
      // Round 59: a fresh pairing resets the scope; tick chat with a fresh yes.
      await enableSync();
      await _waitFor(
        () =>
            meshA.canSyncChatsWith(idB.id) &&
            meshB.canSyncChatsWith(idA.id),
        timeout: const Duration(seconds: 20),
        reason: 'sync did not recover after re-pair',
      );
      await Future<void>.delayed(const Duration(milliseconds: 400));
      chatA.save(<ChatEntry>[
        ...chatA.entries,
        const ChatEntry('After re-pair', mine: true),
      ]);
      await bridgeA.flush();
      await _waitFor(
        () => chatB.sessions.any(
          (ChatSession s) =>
              s.id == id &&
              s.entries.any((ChatEntry e) => e.text == 'After re-pair'),
        ),
        timeout: const Duration(seconds: 20),
        reason: 'named chat did not sync after re-pair',
      );
    });
  });
}
