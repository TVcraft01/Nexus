// Per-device permissions: the catalogue, the store, the serving-side guard,
// and the request/answer flow over two real meshes on loopback.
//
// The rule under test is the one that separates Nexus from a virus: a paired
// device starts with nothing granted, and nothing runs for it on the serving
// side until its owner grants the permission that action needs. The guard is
// pinned through the real mesh sender, so "the sender hears not allowed yet and
// can ask for it" is an observation on the wire, not a fake.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart';
import 'package:nexus/core/brain.dart';
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/pair_scope.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/main_ui.dart'
    show PeerRequestDecision, decidePeerRequest;
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/ui/device_executor.dart' show DeviceExecutor;

class _FakeClipboard implements ClipboardBackend {
  String? value;
  @override
  Future<String?> readText() async => value;
  @override
  Future<void> writeText(String text) async => value = text;
}

class _FakeBrain extends LocalBrain {
  int calls = 0;
  @override
  Future<String?> availableModel({bool refresh = false}) async => 'test-model';
  @override
  Future<BrainReply> reply({
    required String system,
    required List<ChatTurn> history,
    double temperature = 0.7,
    int maxTokens = 300,
  }) async {
    calls++;
    return (text: 'pc answer', reachable: true);
  }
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
  group('the permission catalogue', () {
    test('has the seven permissions, each with its own switch wording', () {
      expect(NexusPermission.values.length, 7);
      expect(
        NexusPermission.controlActions.labelFor('android'),
        'Control phone actions',
      );
      expect(NexusPermission.controlActions.labelFor('ios'), 'Control phone actions');
      expect(NexusPermission.controlActions.labelFor('linux'), 'Control the PC');
      expect(NexusPermission.controlActions.labelFor('windows'), 'Control the PC');
      expect(NexusPermission.controlActions.labelFor('unknown'), 'Control this device');
      expect(NexusPermission.readScreen.labelFor('android'), 'Read the screen');
      expect(NexusPermission.readFiles.labelFor('android'), 'Read files');
      expect(
        NexusPermission.answerHere.labelFor('android'),
        'Let Nexus answer here',
      );
      expect(
        NexusPermission.shareAiModel.labelFor('android'),
        "Share this device's AI model",
      );
      expect(NexusPermission.syncChats.labelFor('android'), 'Sync chats');
      expect(
        NexusPermission.runSplitModels.labelFor('android'),
        'Help run split AI models',
      );
      expect(
        NexusPermission.runSplitModels.labelFor('linux'),
        'Help run split AI models',
      );
      expect(
        NexusPermission.runSplitModels,
        isNot(NexusPermission.shareAiModel),
      );
    });

    test('wire names round-trip and unknown values are ignored', () {
      for (final NexusPermission permission in NexusPermission.values) {
        expect(permissionFromWire(permission.wireName), permission);
      }
      expect(permissionFromWire('not-a-permission'), isNull);
      expect(permissionFromWire(42), isNull);
      expect(permissionFromWire(null), isNull);
    });

    test('actions map to the permission they need on the serving side', () {
      expect(permissionForAction(AgentActions.appOpen), NexusPermission.controlActions);
      expect(permissionForAction(AgentActions.flashlightToggle), NexusPermission.controlActions);
      expect(permissionForAction(AgentActions.timerSet), NexusPermission.controlActions);
      expect(permissionForAction(AgentActions.screenshot), NexusPermission.readScreen);
      expect(permissionForAction(AgentActions.fileFetch), NexusPermission.readFiles);
      expect(permissionForAction(AgentActions.webSearch), NexusPermission.answerHere);
      expect(permissionForAction(AgentActions.noteCreate), NexusPermission.answerHere);
      expect(permissionForAction('some.future.unknown'), NexusPermission.answerHere);
    });

    test('not-allowed message names the owner, permission and way to ask', () {
      final String message = notAllowedYetMessage(
        ownerName: 'Study PC',
        platform: 'linux',
        permission: NexusPermission.controlActions,
      );
      expect(message, startsWith(kNexusNotAllowedYet));
      expect(message, contains('Study PC'));
      expect(message, contains('control the PC'));
      expect(message, contains('Settings → Permissions'));
    });
  });

  group('the store keeps grants per device, starting empty', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('nexus_perm_store');
    });
    tearDown(() async {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    test('a fresh pairing has nothing granted', () async {
      final NexusStore store = NexusStore(explicitPath: '${tmp.path}/s.json');
      await store.save();
      expect(store.grantedPermissions('phone-1'), isEmpty);
      expect(store.hasPermission('phone-1', NexusPermission.readFiles), isFalse);
      expect(store.peerGrants('phone-1'), isEmpty);
    });

    test('grant, revoke and persistence survive a reload', () async {
      final NexusStore store = NexusStore(explicitPath: '${tmp.path}/s.json');
      store.grantPermission('phone-1', NexusPermission.readFiles);
      store.grantPermission('phone-1', NexusPermission.controlActions);
      store.setPeerGrants('phone-1', <NexusPermission>[
        NexusPermission.shareAiModel,
      ]);
      await store.save();

      final NexusStore reloaded = NexusStore(
        explicitPath: '${tmp.path}/s.json',
      );
      await reloaded.load();
      expect(
        reloaded.grantedPermissions('phone-1'),
        <NexusPermission>{
          NexusPermission.readFiles,
          NexusPermission.controlActions,
        },
      );
      expect(reloaded.peerGrants('phone-1'), <NexusPermission>{
        NexusPermission.shareAiModel,
      });
      expect(reloaded.grantedPermissions('other'), isEmpty);

      reloaded.revokePermission('phone-1', NexusPermission.readFiles);
      await reloaded.save();
      final NexusStore again = NexusStore(explicitPath: '${tmp.path}/s.json');
      await again.load();
      expect(again.hasPermission('phone-1', NexusPermission.readFiles), isFalse);
      expect(again.hasPermission('phone-1', NexusPermission.controlActions), isTrue);
    });

    test('unknown stored permission names are ignored, not granted', () async {
      final NexusStore store = NexusStore(explicitPath: '${tmp.path}/s.json');
      // Write through the store's own settings so the shape is the real one.
      store.setGrantedPermissions(
        'phone-1',
        <NexusPermission>[NexusPermission.readFiles],
      );
      await store.save();
      final File file = File('${tmp.path}/s.json');
      final String raw = await file.readAsString();
      final String withUnknown = raw.replaceFirst(
        '"readFiles"',
        '"readFiles","madeUpPermission"',
      );
      await file.writeAsString(withUnknown);
      final NexusStore reloaded = NexusStore(
        explicitPath: '${tmp.path}/s.json',
      );
      await reloaded.load();
      expect(reloaded.grantedPermissions('phone-1'), <NexusPermission>{
        NexusPermission.readFiles,
      });
    });

    test('unpairing clears both what it was granted and what it granted', () async {
      final NexusStore store = NexusStore(explicitPath: '${tmp.path}/s.json');
      store.upsertPaired(<String, dynamic>{
        'id': 'phone-1',
        'name': 'Kit',
        'platform': 'android',
        'address': '127.0.0.1',
        'port': 1,
      });
      store.grantPermission('phone-1', NexusPermission.readFiles);
      store.setPeerGrants('phone-1', <NexusPermission>[
        NexusPermission.controlActions,
      ]);
      store.removePaired('phone-1');
      expect(store.grantedPermissions('phone-1'), isEmpty);
      expect(store.peerGrants('phone-1'), isEmpty);
    });
  });

  group('the decision never runs an ungranted action', () {
    test('missing permission asks the owner even when policy is auto+trusted', () {
      expect(
        decidePeerRequest(
          permissionGranted: false,
          policy: AgentPolicy.auto,
          trusted: true,
        ),
        PeerRequestDecision.askPermission,
      );
      expect(
        decidePeerRequest(
          permissionGranted: false,
          policy: AgentPolicy.ask,
          trusted: true,
        ),
        PeerRequestDecision.askPermission,
      );
      expect(
        decidePeerRequest(
          permissionGranted: false,
          policy: AgentPolicy.deny,
          trusted: true,
        ),
        PeerRequestDecision.askPermission,
      );
    });

    test('a granted permission maps the existing policy decisions unchanged', () {
      expect(
        decidePeerRequest(
          permissionGranted: true,
          policy: AgentPolicy.deny,
          trusted: true,
        ),
        PeerRequestDecision.refuse,
      );
      expect(
        decidePeerRequest(
          permissionGranted: true,
          policy: AgentPolicy.auto,
          trusted: true,
        ),
        PeerRequestDecision.runNow,
      );
      expect(
        decidePeerRequest(
          permissionGranted: true,
          policy: AgentPolicy.auto,
          trusted: false,
        ),
        PeerRequestDecision.ask,
      );
      expect(
        decidePeerRequest(
          permissionGranted: true,
          policy: AgentPolicy.ask,
          trusted: true,
        ),
        PeerRequestDecision.ask,
      );
    });

    test('IncomingAgentAction defaults stay compatible and carry a permission', () async {
      AgentDispatchResult? replied;
      final IncomingAgentAction legacy = IncomingAgentAction(
        (String id, AgentDispatchResult result) async {
          replied = result;
          return true;
        },
        from: 'phone-1',
        request: const AgentRequest(
          requestId: 'r1',
          target: 'pc-1',
          action: AgentActions.mediaPlay,
        ),
        trusted: true,
        policy: AgentPolicy.ask,
      );
      expect(legacy.requiredPermission, isNull);
      expect(legacy.permissionGranted, isTrue);
      final AgentDispatchResult refused = await legacy.refuse(
        'not allowed',
        permission: 'readFiles',
      );
      expect(refused.status, AgentResultStatus.denied);
      expect(refused.permission, 'readFiles');
      expect(replied?.permission, 'readFiles');
    });
  });

  group('serving-side guard over a real mesh', () {
    late Directory tmp;
    late Directory rootA;
    late NexusStore storeA;
    late NexusStore storeB;
    late MeshService meshA;
    late MeshService meshB;
    late _FakeClipboard clipA;
    late _FakeClipboard clipB;

    final DeviceInfo idA = DeviceInfo(
      id: 'perm-a',
      name: 'Study PC',
      platform: 'linux',
    );
    final DeviceInfo idB = DeviceInfo(
      id: 'perm-b',
      name: 'Kit Phone',
      platform: 'android',
    );

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('nexus_perm_mesh');
      rootA = await Directory('${tmp.path}/servedA').create();
      storeA = NexusStore(explicitPath: '${tmp.path}/a.json')
        ..port = await _freePort()
        ..pairingEnabled = true
        ..fileShare = true;
      storeB = NexusStore(explicitPath: '${tmp.path}/b.json')
        ..port = await _freePort()
        ..pairingEnabled = true
        ..fileShare = true;
      await storeA.save();
      await storeB.save();
      clipA = _FakeClipboard();
      clipB = _FakeClipboard();
      meshA = MeshService(
        identity: idA,
        store: storeA,
        clipboard: clipA,
        fileRoot: rootA.path,
        onlineWindow: const Duration(seconds: 3),
        visibleWindow: const Duration(seconds: 3),
        heartbeatInterval: const Duration(seconds: 2),
        connectTimeout: const Duration(milliseconds: 300),
      );
      meshB = MeshService(
        identity: idB,
        store: storeB,
        clipboard: clipB,
        onlineWindow: const Duration(seconds: 3),
        visibleWindow: const Duration(seconds: 3),
        heartbeatInterval: const Duration(seconds: 2),
        connectTimeout: const Duration(milliseconds: 300),
      );
    });

    tearDown(() async {
      await meshA.stop();
      await meshB.stop();
      for (int i = 0; i < 25 && tmp.existsSync(); i++) {
        try {
          await tmp.delete(recursive: true);
        } catch (_) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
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
    }

    Future<IncomingPermissionRequest> waitRequest() async {
      IncomingPermissionRequest? found;
      await _waitFor(
        () => (found = meshA.takeIncomingPermissionRequest()) != null,
        reason: 'no permission request card appeared on the serving device',
      );
      return found!;
    }

    test('an ungranted action is refused on the serving side and never runs', () async {
      await pair();
      expect(storeA.hasPermission('perm-b', NexusPermission.controlActions), isFalse);

      final Future<AgentDispatchResult?> pending = meshB.sendAgentRequest(
        'perm-a',
        AgentRequest(
          requestId: 'r1',
          target: 'perm-a',
          action: AgentActions.appOpen,
          arguments: <String, dynamic>{'app': 'camera'},
        ),
      );

      IncomingAgentAction? action;
      await _waitFor(
        () => (action = meshA.takeIncomingAgentAction()) != null,
        reason: 'the action card never reached the serving device',
      );
      expect(action!.requiredPermission, NexusPermission.controlActions);
      expect(action!.permissionGranted, isFalse);

      bool ran = false;
      final AgentDispatchResult served = await meshA.resolveIncomingAgentAction(
        action!,
        () async {
          ran = true;
          return const AgentDispatchResult(
            status: AgentResultStatus.succeeded,
            message: 'opened',
          );
        },
      );
      expect(ran, isFalse, reason: 'the body must not run without permission');
      expect(served.status, AgentResultStatus.denied);
      expect(served.permission, 'controlActions');
      expect(served.message, contains('Not allowed yet'));
      expect(served.message, contains('Study PC'));

      final AgentDispatchResult? reply = await pending;
      expect(reply, isNotNull);
      expect(reply!.status, AgentResultStatus.denied);
      expect(reply.permission, 'controlActions');
      expect(reply.message, contains('Not allowed yet'));
      expect(reply.message, contains('Settings → Permissions'));

      // Ticking the scope with a fresh yes lets the same action run, and the
      // answer is the body's.
      expect(
        await meshA.setDeviceScopes(
          'perm-b',
          <PairScope>{PairScope.pcActions},
          freshYes: true,
        ),
        isTrue,
      );
      await _waitFor(
        () => meshB.peerGrants('perm-a').contains(NexusPermission.controlActions),
        reason: 'the paired device never learned what was ticked',
      );
      final Future<AgentDispatchResult?> second = meshB.sendAgentRequest(
        'perm-a',
        AgentRequest(
          requestId: 'r2',
          target: 'perm-a',
          action: AgentActions.appOpen,
          arguments: <String, dynamic>{'app': 'camera'},
        ),
      );
      IncomingAgentAction? action2;
      await _waitFor(
        () => (action2 = meshA.takeIncomingAgentAction()) != null,
      );
      expect(action2!.permissionGranted, isTrue);
      final AgentDispatchResult served2 = await meshA.resolveIncomingAgentAction(
        action2!,
        () async {
          ran = true;
          return const AgentDispatchResult(
            status: AgentResultStatus.succeeded,
            message: 'opened',
          );
        },
      );
      expect(ran, isTrue);
      expect(served2.status, AgentResultStatus.succeeded);
      final AgentDispatchResult? reply2 = await second;
      expect(reply2!.status, AgentResultStatus.succeeded);
      expect(reply2.permission, isNull);
    });

    test('request, Not now, ask again, Allow — and both sides see the state', () async {
      await pair();
      expect(meshB.peerGrants('perm-a'), isEmpty);

      expect(
        await meshB.requestPermission(
          'perm-a',
          NexusPermission.readFiles,
          reason: 'to read files for you',
        ),
        isTrue,
      );
      final IncomingPermissionRequest first = await waitRequest();
      expect(first.from, 'perm-b');
      expect(first.permissions, <NexusPermission>[NexusPermission.readFiles]);
      expect(first.reason, 'to read files for you');

      // Not now grants nothing and leaves the store empty on both sides.
      await meshA.answerPermissionRequest(first, false);
      expect(storeA.hasPermission('perm-b', NexusPermission.readFiles), isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(meshB.peerGrants('perm-a'), isEmpty);

      // A denied request can be asked again.
      expect(
        await meshB.requestPermission('perm-a', NexusPermission.readFiles),
        isTrue,
      );
      final IncomingPermissionRequest second = await waitRequest();
      await meshA.answerPermissionRequest(second, true);
      expect(storeA.hasPermission('perm-b', NexusPermission.readFiles), isTrue);
      await _waitFor(
        () => meshB.peerGrants('perm-a').contains(NexusPermission.readFiles),
        reason: 'the requester never saw the grant',
      );

      // The grant survives a restart.
      final NexusStore reloadedA = NexusStore(
        explicitPath: storeA.explicitPath,
      );
      await reloadedA.load();
      expect(reloadedA.hasPermission('perm-b', NexusPermission.readFiles), isTrue);

      // Asking for the state re-sends what was granted to the paired device.
      storeB.setPeerGrants('perm-a', const <NexusPermission>[]);
      await storeB.save();
      await meshB.requestPermissionState('perm-a');
      await _waitFor(
        () => meshB.peerGrants('perm-a').contains(NexusPermission.readFiles),
        reason: 'requestPermissionState did not bring back the live grants',
      );
    });

    test('files are guarded on the serving side and the sender can ask', () async {
      await pair();
      File('${rootA.path}/hello.txt').writeAsStringSync('hi');
      final PairedDevice peerA = meshB.pairedDevices.singleWhere(
        (PairedDevice p) => p.id == 'perm-a',
      );
      expect(await meshB.listRemoteFiles(peerA, ''), isNull);
      expect(meshB.lastFileError, contains('Not allowed yet'));
      expect(storeA.hasPermission('perm-b', NexusPermission.readFiles), isFalse);
      final IncomingPermissionRequest request = await waitRequest();
      expect(request.from, 'perm-b');
      expect(request.permissions, <NexusPermission>[NexusPermission.readFiles]);

      expect(
        await meshA.setDeviceScopes(
          'perm-b',
          <PairScope>{PairScope.files},
          freshYes: true,
        ),
        isTrue,
      );
      await _waitFor(
        () => meshB.peerGrants('perm-a').contains(NexusPermission.readFiles),
        reason: 'the paired device never learned what was ticked',
      );
      final entries = await meshB.listRemoteFiles(peerA, '');
      expect(entries, isNotNull, reason: meshB.lastFileError);
      expect(entries!.single.name, 'hello.txt');
    });

    test('sharing the AI model is guarded, and the request card is queued', () async {
      await pair();
      final _FakeBrain brain = _FakeBrain();
      meshA.brain = brain;

      final BrainReply? refused = await meshB.requestBrainAnswer(
        'perm-a',
        system: 'be helpful',
        history: const <ChatTurn>[],
      );
      expect(brain.calls, 0, reason: 'the model must not run without permission');
      expect(refused, isNotNull);
      expect(refused!.text, contains('Not allowed yet'));
      expect(refused.text, contains('Study PC'));
      expect(refused.text, contains('share its AI model'));
      final IncomingPermissionRequest request = await waitRequest();
      expect(request.permissions, <NexusPermission>[NexusPermission.shareAiModel]);

      expect(
        await meshA.setDeviceScopes(
          'perm-b',
          <PairScope>{PairScope.modelFiles},
          freshYes: true,
        ),
        isTrue,
      );
      await _waitFor(
        () => meshB.peerGrants('perm-a').contains(NexusPermission.shareAiModel),
        reason: 'the paired device never learned what was ticked',
      );
      final BrainReply? allowed = await meshB.requestBrainAnswer(
        'perm-a',
        system: 'be helpful',
        history: const <ChatTurn>[],
      );
      expect(brain.calls, 1);
      expect(allowed, isNotNull);
      expect(allowed!.text, 'pc answer');
    });

    test('file.fetch through the real executor is guarded before a pull', () async {
      await pair();
      File('${rootA.path}/report.pdf').writeAsStringSync('pdf bytes');
      final DeviceExecutor executor = DeviceExecutor(
        fileMesh: meshB,
        fileDownloadsDir: '${tmp.path}/downloads',
      );
      final outcome = await executor.run(
        const AgentRequest(
          requestId: 'fetch-1',
          target: 'perm-b',
          action: AgentActions.fileFetch,
          arguments: <String, dynamic>{
            'peerId': 'perm-a',
            'peerName': 'Study PC',
            'filename': 'report.pdf',
          },
        ),
      );
      expect(outcome.ok, isFalse);
      expect(outcome.message, contains('Not allowed yet'));
      expect(storeA.hasPermission('perm-b', NexusPermission.readFiles), isFalse);
    });
  });
}
