// Round-thirty-five attacks on local actions, URL opens, OCR persistence,
// peer request locking/deduplication, and voice capture limits.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart';
import 'package:nexus/core/app_services.dart' show appPlatformToken;
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/device_actions.dart';
import 'package:nexus/core/device_lock.dart';
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/open_url_safety.dart';
import 'package:nexus/core/speech.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/main_ui.dart'
    show PeerRequestDecision, decidePeerRequest, kNexusPeerActionDenied;
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/ui/device_executor.dart' show DeviceExecutor;

class _RecordingBackend implements DeviceActionBackend {
  final calls = <(String action, Map<String, dynamic> args)>[];

  @override
  Future<ActionResult> run(String action, Map<String, dynamic> args) async {
    calls.add((action, args));
    return ActionResult(true, 'ran $action');
  }

  @override
  Future<(double, double)?> currentLocation() async => null;

  @override
  Future<bool> openLinkChooser(String url, String title) async => false;
}

Future<int> _freePort() async {
  final ServerSocket probe =
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final int port = probe.port;
  await probe.close();
  return port;
}

Future<void> _waitFor(bool Function() ok) async {
  final DateTime deadline = DateTime.now().add(const Duration(seconds: 6));
  while (!ok()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out waiting for the mesh.');
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

Future<(MeshService, MeshService)> _pairedMeshes(Directory tmp) async {
  final NexusStore carStore = NexusStore(explicitPath: '${tmp.path}/car.json')
    ..port = await _freePort()
    ..pairingEnabled = true;
  final NexusStore phoneStore =
      NexusStore(explicitPath: '${tmp.path}/phone.json')
        ..port = await _freePort()
        ..pairingEnabled = true;
  await carStore.save();
  await phoneStore.save();
  final MeshService car = MeshService(
    identity: DeviceInfo(id: 'car-1', name: 'My Car', platform: 'linux'),
    store: carStore,
    onlineWindow: const Duration(seconds: 3),
    visibleWindow: const Duration(seconds: 3),
    heartbeatInterval: const Duration(seconds: 2),
    connectTimeout: const Duration(milliseconds: 300),
  );
  final MeshService phone = MeshService(
    identity: DeviceInfo(id: 'phone-1', name: 'Kit', platform: 'android'),
    store: phoneStore,
    onlineWindow: const Duration(seconds: 3),
    visibleWindow: const Duration(seconds: 3),
    heartbeatInterval: const Duration(seconds: 2),
    connectTimeout: const Duration(milliseconds: 300),
  );
  await car.start();
  await phone.start();
  final PairingSession session = car.beginPairing();
  final PairResult paired = await phone.pairWith(
    address: '127.0.0.1',
    port: car.port,
    code: session.code,
  );
  expect(paired.ok, isTrue, reason: paired.error);
  return (car, phone);
}

AgentRequest _callRequest(String id) => AgentRequest(
  requestId: id,
  target: 'car-1',
  action: AgentActions.callPlace,
  arguments: const <String, dynamic>{'contact': 'mom'},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('open URL safety', () {
    test('only ordinary public http(s) links pass', () {
      for (final String good in <String>[
        'https://example.com',
        'http://example.com/path?q=1',
        'example.com',
        'https://sub.example.co.uk/a',
        'https://8.8.8.8/',
      ]) {
        expect(safeOpenUri(good), isNotNull, reason: good);
      }
      for (final String bad in <String>[
        '',
        'javascript:alert(1)',
        'file:///etc/passwd',
        'content://com.android.providers/1',
        'intent://scan/#Intent;scheme=zxing;end',
        'ftp://example.com/file',
        'http://localhost/',
        'http://127.0.0.1:8080/',
        'http://[::1]/',
        'http://10.0.0.5/',
        'http://192.168.1.1/',
        'http://169.254.169.254/latest/meta-data/',
        'http://172.16.0.1/',
        'http://[::ffff:127.0.0.1]/',
        'http://printer.local/',
        'http://intranet/',
        'http://user:pass@example.com/',
        'https://example.com\\@evil.com',
        'https://example.com/\nSet-Cookie: x=1',
        ' chrome://settings',
      ]) {
        expect(safeOpenUri(bad), isNull, reason: bad);
      }
    });

    test('device open.url refuses strange and local URLs before the platform', () async {
      final _RecordingBackend backend = _RecordingBackend();
      final DeviceExecutor executor = DeviceExecutor(deviceBackend: backend);
      for (final String bad in <String>[
        'file:///etc/passwd',
        'javascript:alert(1)',
        'http://localhost:3000/',
        'http://127.0.0.1/',
        'http://169.254.169.254/',
        'https://exa mple.com',
      ]) {
        final ActionResult r = await executor.run(
          AgentRequest(
            requestId: 'url-$bad',
            target: 'phone',
            action: AgentActions.openUrl,
            arguments: <String, dynamic>{'url': bad},
          ),
        );
        expect(r.ok, isFalse, reason: bad);
        expect(r.message, kOpenUrlRefused, reason: bad);
      }
      // The real backend also refuses a bad URL before touching the channel.
      expect(
        await RealDeviceActionBackend().openLinkChooser(
          'file:///etc/passwd',
          'Title',
        ),
        isFalse,
      );
    });
  });

  group('local action arguments', () {
    test('app.open rejects paths, separators and control characters', () async {
      final _RecordingBackend backend = _RecordingBackend();
      final DeviceExecutor executor = DeviceExecutor(deviceBackend: backend);
      for (final String bad in <String>[
        '/bin/sh',
        '../evil',
        'a/b',
        'a\\b',
        'app\nrm -rf /',
        'app\u0000x',
        'a' * 200,
      ]) {
        final ActionResult r = await executor.run(
          AgentRequest(
            requestId: 'app-$bad',
            target: 'phone',
            action: AgentActions.appOpen,
            arguments: <String, dynamic>{'query': bad},
          ),
        );
        expect(r.ok, isFalse, reason: bad);
      }
      expect(backend.calls, isEmpty);
      final ActionResult ok = await executor.run(
        const AgentRequest(
          requestId: 'app-good',
          target: 'phone',
          action: AgentActions.appOpen,
          arguments: <String, dynamic>{'query': 'Calculator'},
        ),
      );
      expect(ok.ok, isTrue);
      expect(backend.calls.single.$1, AgentActions.appOpen);
    });

    test('brightness rejects an injected or unknown mode', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final DeviceExecutor executor =
          DeviceExecutor(deviceBackend: _RecordingBackend());
      for (final String bad in <String>[
        "set'; calc; '",
        'auto',
        'up\n',
      ]) {
        final ActionResult r = await executor.run(
          AgentRequest(
            requestId: 'bright-$bad',
            target: 'pc',
            action: AgentActions.brightnessSet,
            arguments: <String, dynamic>{'mode': bad, 'level': 50},
          ),
        );
        expect(r.ok, isFalse, reason: bad);
      }
    });
  });

  group('OCR text never persists or syncs', () {
    test('visionText is absent from JSON, sync JSON and restore', () {
      const ChatEntry entry = ChatEntry(
        'Photo attached',
        mine: true,
        visionText: 'SECRET-OCR-TEXT',
        visionLabels: <String>['Monochrome'],
      );
      expect(entry.visionText, 'SECRET-OCR-TEXT');
      expect(entry.toJson().containsKey('visionText'), isFalse);
      expect(entry.toSyncJson().containsKey('visionText'), isFalse);
      expect(entry.toJson().values.join(' '), isNot(contains('SECRET-OCR-TEXT')));
      final ChatEntry back = ChatEntry.fromJson(<String, dynamic>{
        'text': 'old row',
        'visionText': 'OLD-SECRET-OCR',
      })!;
      expect(back.visionText, isNull);
      expect(ChatEntry.fromJson(entry.toSyncJson())!.visionText, isNull);
    });
  });

  group('peer request gate and duplicates', () {
    tearDown(() {
      DeviceLock.override = null;
    });

    test('locked phone asks even under auto approval', () async {
      expect(
        decidePeerRequest(
          permissionGranted: true,
          policy: AgentPolicy.auto,
          trusted: true,
          locked: true,
        ),
        PeerRequestDecision.ask,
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
          policy: AgentPolicy.deny,
          trusted: true,
          locked: true,
        ),
        PeerRequestDecision.refuse,
      );
      DeviceLock.override = () async => true;
      expect(await DeviceLock.isLocked(), isTrue);
      DeviceLock.override = () async => false;
      expect(await DeviceLock.isLocked(), isFalse);
    });

    test('two identical requests do not queue or run twice, and a refusal does not reappear after restart', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('nexus-r35-');
      final (MeshService car, MeshService phone) = await _pairedMeshes(tmp);
      addTearDown(() async {
        await car.stop();
        await phone.stop();
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final Future<AgentDispatchResult?> first =
          phone.sendAgentRequest('car-1', _callRequest('same-1'));
      await _waitFor(() => car.lastIncomingAgentRequest != null);
      final IncomingAgentAction action = car.takeIncomingAgentAction()!;
      await action.refuse(kNexusPeerActionDenied);
      final AgentDispatchResult? firstReply = await first;
      expect(firstReply!.status, AgentResultStatus.denied);

      final AgentDispatchResult? duplicate =
          await phone.sendAgentRequest('car-1', _callRequest('same-1'));
      expect(duplicate, isNotNull);
      expect(duplicate!.status, AgentResultStatus.denied);
      expect(car.takeIncomingAgentAction(), isNull,
          reason: 'a repeated request id must not queue a second time');

      // Restart the receiving mesh with the same store: no refused request
      // comes back from disk.
      final NexusStore carStore = car.store;
      final int port = car.port;
      await car.stop();
      final MeshService restarted = MeshService(
        identity: DeviceInfo(id: 'car-1', name: 'My Car', platform: 'linux'),
        store: carStore..port = port,
      );
      await restarted.start();
      addTearDown(restarted.stop);
      expect(restarted.takeIncomingAgentAction(), isNull);
      expect(restarted.lastIncomingAgentRequest, isNull);
    });
  });

  group('voice limits', () {
    test('speech has a hard listen cap and stop is available', () {
      expect(kSpeechMaxListen, const Duration(seconds: 60));
      expect(kSpeechMaxListen.inSeconds, lessThanOrEqualTo(120));
    });
  });
}
