// Round 39: memory over time, standing instructions, unpair leftovers, and the
// per-pair keys that replaced the device-wide transfer token.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart' show AgentDeviceSnapshot;
import 'package:nexus/core/chat_limits.dart';
import 'package:nexus/core/command_service.dart';
import 'package:nexus/core/crypto.dart';
import 'package:nexus/core/file_link.dart' show FileSendResult;
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/link_tls.dart';
import 'package:nexus/core/local_ai_service.dart';
import 'package:nexus/core/memory.dart';
import 'package:nexus/core/memory_service.dart';
import 'package:nexus/core/pair_invite.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/sync_offer.dart';
import 'package:nexus/core/system_prompt.dart';
import 'package:nexus/mesh/file_transfer_service.dart';
import 'package:nexus/mesh/mesh_service.dart' as mesh;
import 'package:shared_preferences/shared_preferences.dart';

Future<int> _freePort() async {
  final ServerSocket socket = await ServerSocket.bind(
    InternetAddress.loopbackIPv4,
    0,
  );
  final int port = socket.port;
  await socket.close();
  return port;
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));
  tearDown(SharedPreferences.resetStatic);

  group('memory and standing instructions over time', () {
    test('a model answer cannot forget a fact without the owner asking', () async {
      final MemoryService memory = MemoryService(
        store: MemoryMemoryStore(),
      );
      await memory.rememberFact('name', 'TVCraft');
      final List<String> refused = await memory.applyTags(
        const <MemoryTag>[MemoryTag(topic: 'name', forget: true)],
        said: 'what is my name?',
      );
      expect(refused, isEmpty);
      expect(memory.notes.single.fact, 'TVCraft');

      final List<String> allowed = await memory.applyTags(
        const <MemoryTag>[MemoryTag(topic: 'name', forget: true)],
        said: 'forget my name',
      );
      expect(allowed, hasLength(1));
      expect(memory.notes, isEmpty);

      await memory.rememberFact('name', 'TVCraft');
      final List<String> typed = await memory.applyTags(
        const <MemoryTag>[MemoryTag(topic: 'name', forget: true)],
        said: "[forget: 'name']",
      );
      expect(typed, hasLength(1));
      expect(memory.notes, isEmpty);
    });

    test('model remember tags stay grounded in what the user said', () async {
      final MemoryService memory = MemoryService(store: MemoryMemoryStore());
      final List<String> refused = await memory.applyTags(
        const <MemoryTag>[MemoryTag(topic: 'name', fact: 'Nexus')],
        said: 'what is my name?',
      );
      expect(refused, isEmpty);
      expect(memory.notes, isEmpty);
    });

    test('duplicates collapse, conflicts replace, and caps hold', () async {
      final MemoryService memory = MemoryService(store: MemoryMemoryStore());
      expect(await memory.rememberFact('name', 'Sam'), isTrue);
      expect(await memory.rememberFact('name', 'Sam'), isFalse);
      expect(memory.notes, hasLength(1));
      expect(await memory.rememberFact('name', 'Alex'), isTrue);
      expect(memory.notes, hasLength(1));
      expect(memory.notes.single.fact, 'Alex');

      expect(await memory.rememberFact('note', 'x' * 500), isTrue);
      expect(memory.notes.last.fact.length, kMemoryTextLimit);
      expect(memory.notes.last.fact.endsWith('…'), isTrue);

      for (int i = 0; i < kMemoryFactLimit + 20; i++) {
        await memory.rememberFact('other', 'fact-$i');
      }
      expect(memory.notes.length, kMemoryFactLimit);
      expect(memory.notes.last.fact, 'fact-${kMemoryFactLimit + 19}');
    });

    test('memory at the 1,000-char cap is clipped in the system turn', () async {
      final MemoryService memory = MemoryService(store: MemoryMemoryStore());
      for (int i = 0; i < 10; i++) {
        await memory.rememberFact('topic$i', 'word' * 70);
      }
      expect(memory.systemContext.length, greaterThan(kMaxSystemMemoryChars));
      LocalAiService.memoryContext = () => memory.systemContext;
      LocalAiService.customInstructions = () => '';
      addTearDown(() {
        LocalAiService.memoryContext = null;
        LocalAiService.customInstructions = null;
      });
      final String system = LocalAiService.systemWithMemory('BASE');
      expect(system.startsWith('BASE\n\n'), isTrue);
      final String memoryBlock = system.substring('BASE\n\n'.length);
      expect(memoryBlock.length, kMaxSystemMemoryChars);
      expect(memoryBlock.endsWith('…'), isTrue);
    });

    test('standing instruction clears and stays empty after reload', () async {
      final SystemPrompt prompt = SystemPrompt();
      await prompt.setText('Always answer in French.');
      await prompt.clear();
      expect(prompt.context, isEmpty);
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(SystemPrompt.key), isNull);
      final SystemPrompt reloaded = SystemPrompt();
      await reloaded.attach();
      expect(reloaded.context, isEmpty);
    });

    test('Delete everything store clear removes every agent memory field', () async {
      final Directory folder = Directory.systemTemp.createTempSync('r39-store-');
      addTearDown(() {
        if (folder.existsSync()) folder.deleteSync(recursive: true);
      });
      final NexusStore store = NexusStore(
        explicitPath: '${folder.path}/state.json',
      );
      await store.load();
      store.agentLearned = <String, String>{'hi': 'show'};
      store.agentDefaults = <String, dynamic>{'k': 'v'};
      store.agentFacts = <MemoryFact>[
        MemoryFact('my name is Sam', MemoryStamp.legacy()),
      ];
      store.agentLedger = MemoryLedger.of(<String, MemoryStamp>{
        'phrase\u0001hi': MemoryStamp.legacy(),
      });
      store.profileUserName = 'Sam';
      store.profileAssistantName = 'Nexus';
      store.agentReminders = <String>['{"text":"water"}'];
      store.routineHistory = <String>['{"action":"open"}'];
      store.agentRoutines = <String>['{"name":"morning"}'];
      store.pendingSyncOffers = const <SyncOffer>[
        SyncOffer(
          id: 'offer-1',
          kind: SyncOfferKind.fact,
          peerId: 'peer-1',
          peerName: 'PC',
          payload: 'my wifi is swordfish',
          createdAtMs: 1,
        ),
      ];
      store.agentSyncSeen = <String, String>{'k': '1'};
      await store.save();
      expect(store.agentFacts, isNotEmpty);
      expect(store.pendingSyncOffers, isNotEmpty);

      await store.clearAgentMemory();

      expect(store.agentLearned, isEmpty);
      expect(store.agentDefaults, isEmpty);
      expect(store.agentFacts, isEmpty);
      expect(store.agentLedger.stampMap, isEmpty);
      expect(store.profileUserName, isNull);
      expect(store.profileAssistantName, isNull);
      expect(store.agentReminders, isEmpty);
      expect(store.routineHistory, isEmpty);
      expect(store.agentRoutines, isEmpty);
      expect(store.pendingSyncOffers, isEmpty);
      expect(store.agentSyncSeen, isEmpty);
      final NexusStore reloaded = NexusStore(
        explicitPath: '${folder.path}/state.json',
      );
      await reloaded.load();
      expect(reloaded.agentFacts, isEmpty);
      expect(reloaded.agentLearned, isEmpty);
      expect(reloaded.pendingSyncOffers, isEmpty);
    });

    test('live assistant memory clears through the registered reset', () {
      int changed = 0;
      final CommandService service = CommandService(
        devices: () => const <AgentDeviceSnapshot>[],
        memory: AgentMemory(
          learned: <String, String>{'hi': 'show'},
          defaults: <String, dynamic>{'k': 'v'},
          facts: <MemoryFact>[
            MemoryFact('my name is Sam', MemoryStamp.legacy()),
          ],
        ),
        onMemoryChanged: () => changed++,
      );
      CommandService.addLiveMemoryReset(service.resetMemory);
      addTearDown(() => CommandService.removeLiveMemoryReset(service.resetMemory));

      CommandService.clearAllLiveMemory();

      expect(service.factsSnapshot, isEmpty);
      expect(service.learnedSnapshot, isEmpty);
      expect(service.defaultsSnapshot, isEmpty);
      expect(service.ledgerSnapshot.stampMap, isEmpty);
      expect(changed, 1);
    });
  });

  group('pairing and key path', () {
    test('control and file keys are distinct and order-independent', () async {
      final String controlA = await deriveControlKeyString(
        pairingSecret: 'PAIR-SECRET-ABCD-2345',
        myId: 'a',
        peerId: 'b',
      );
      final String controlB = await deriveControlKeyString(
        pairingSecret: 'PAIR-SECRET-ABCD-2345',
        myId: 'b',
        peerId: 'a',
      );
      final String fileA = await deriveFileKeyString(
        pairingSecret: 'PAIR-SECRET-ABCD-2345',
        myId: 'a',
        peerId: 'b',
      );
      final String fileB = await deriveFileKeyString(
        pairingSecret: 'PAIR-SECRET-ABCD-2345',
        myId: 'b',
        peerId: 'a',
      );
      expect(controlA, controlB);
      expect(fileA, fileB);
      expect(fileA, isNot(controlA));
      final String rotated = await deriveFileKeyString(
        pairingSecret: 'PAIR-SECRET-WXYZ-6789',
        myId: 'a',
        peerId: 'b',
      );
      expect(rotated, isNot(fileA));
    });

    test('phone file link needs a paired sender and the per-pair file key', () async {
      LinkTls.debugUsePlainHttp = true;
      SecureSecrets.setStoreForTesting(MemorySecretStore());
      final Directory rxDir = Directory.systemTemp.createTempSync('r39-rx-');
      final Directory txDir = Directory.systemTemp.createTempSync('r39-tx-');
      final FileTransferService receiver = FileTransferService(
        port: 0,
        directory: () async => rxDir,
        token: 'receiver-token-r39',
      );
      final FileTransferService sender = FileTransferService(
        port: 0,
        directory: () async => txDir,
        token: 'sender-token-r39',
      );
      await receiver.start();
      await sender.start();
      addTearDown(() async {
        await sender.stop();
        await receiver.stop();
        if (rxDir.existsSync()) rxDir.deleteSync(recursive: true);
        if (txDir.existsSync()) txDir.deleteSync(recursive: true);
      });

      final String senderId = PairIdentity.current.id;
      final String derived = await deriveFileKeyString(
        pairingSecret: 'PAIR-SECRET-R39',
        myId: 'sender',
        peerId: 'receiver',
      );
      final File source = File('${txDir.path}/r39.txt')
        ..writeAsStringSync('hello');
      final PairedDevice row = PairedDevice(
        id: 'receiver-device-r39',
        name: 'Receiver',
        publicKey: '',
        addresses: const <String>['127.0.0.1'],
        port: receiver.boundPort,
        code: 'receiver-token-r39',
      );

      // Unknown sender is refused even with the right device token.
      final FileSendResult unpaired = await sender.send(
        path: source.path,
        device: row,
      );
      expect(unpaired.ok, isFalse);
      expect(unpaired.message, contains('403'));
      expect(receiver.received, isEmpty);

      // A paired sender that still signs with the old token is refused once a
      // per-pair file key exists.
      receiver.peerNameLookup = (String id) =>
          id == senderId ? 'Sender' : null;
      receiver.peerFileKeyLookup = (String id) async =>
          id == senderId ? derived : null;
      final FileSendResult tokenOnly = await sender.send(
        path: source.path,
        device: row,
      );
      expect(tokenOnly.ok, isFalse);
      expect(tokenOnly.message, contains('QR'));
      expect(receiver.received, isEmpty);

      // Both sides use the derived file key: the file lands.
      sender.peerFileKeyLookup = (String id) async =>
          id == row.id ? derived : null;
      final Future<ReceivedFile> arriving = receiver.incoming.first.timeout(
        const Duration(seconds: 5),
      );
      final FileSendResult paired = await sender.send(
        path: source.path,
        device: row,
      );
      expect(paired.ok, isTrue, reason: paired.message);
      expect((await arriving).name, 'r39.txt');
      expect(receiver.received, hasLength(1));
    });

    test('unpair removes both the mesh key and the shell paired row', () async {
      SecureSecrets.setStoreForTesting(MemorySecretStore());
      const String peerId = 'p-000000000000000000000000000000000001';
      final List<PairedDevice> initial = <PairedDevice>[
        thisDeviceRow(),
        const PairedDevice(
          id: peerId,
          name: 'Old phone',
          publicKey: '',
          platform: 'android',
          addresses: <String>['127.0.0.1'],
          port: 51821,
        ),
      ];
      final PairedDevices shell = PairedDevices(
        store: MemoryPairedDevicesStore(initial),
        seed: initial,
      );
      PairedDevices.override = () => shell;
      addTearDown(() {
        PairedDevices.override = null;
        PairedDevices.debugReset();
      });
      final Directory folder = Directory.systemTemp.createTempSync('r39-mesh-');
      addTearDown(() {
        if (folder.existsSync()) folder.deleteSync(recursive: true);
      });
      final NexusStore store = NexusStore(
        explicitPath: '${folder.path}/state.json',
      );
      await store.load();
      store.port = await _freePort();
      await store.save();
      final Map<String, dynamic> row = mesh.PairedDevice(
        id: peerId,
        name: 'Old phone',
        platform: 'android',
        address: '127.0.0.1',
        port: 51821,
        pairingSecret: 'PAIR-SECRET-R39',
      ).toJson();
      row['pairingSecret'] = 'PAIR-SECRET-R39';
      store.upsertPaired(row);
      await store.save();
      final mesh.MeshService service = mesh.MeshService(
        identity: DeviceInfo(
          id: 'pc-000000000000000000000000000000000002',
          name: 'Study laptop',
          platform: 'linux',
        ),
        store: store,
        connectTimeout: const Duration(milliseconds: 300),
      );
      await service.start();
      addTearDown(service.stop);

      expect(await service.controlKeyFor(peerId), isNotNull);
      expect(await service.fileKeyFor(peerId), isNotNull);
      expect(shell.contains(peerId), isTrue);

      await service.forgetDevice(peerId);

      expect(await service.controlKeyFor(peerId), isNull);
      expect(await service.fileKeyFor(peerId), isNull);
      expect(shell.contains(peerId), isFalse);
    });
  });
}
