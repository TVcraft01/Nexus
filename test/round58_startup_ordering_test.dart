// Round 58 Job 1.3: a fresh install creates no identity, key or listener until
// onboarding is finished. The real bootstrap runs only after the gate opens.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/app_services.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/on_device_model.dart';
import 'package:nexus/core/onboarding.dart';
import 'package:nexus/core/pair_invite.dart';
import 'package:nexus/core/pair_token.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/main_ui.dart'
    show launchNexusServices, startServicesForLaunch;
import 'package:nexus/mesh/file_transfer_service.dart';
import 'package:nexus/mesh/mesh_service.dart' show ClipboardBackend;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeClipboard implements ClipboardBackend {
  @override
  Future<String?> readText() async => null;
  @override
  Future<void> writeText(String text) async {}
}

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider({required this.support, required this.documents});
  final String support;
  final String documents;

  @override
  Future<String?> getApplicationSupportPath() async => support;

  @override
  Future<String?> getApplicationDocumentsPath() async => documents;
}

bool _hasFileNamed(Directory root, String name) {
  if (!root.existsSync()) return false;
  for (final FileSystemEntity entity in root.listSync(recursive: true)) {
    if (entity is File && entity.uri.pathSegments.last == name) return true;
  }
  return false;
}

Future<void> _until(bool Function() check, {Duration limit = const Duration(seconds: 6)}) async {
  final DateTime end = DateTime.now().add(limit);
  while (!check() && DateTime.now().isBefore(end)) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  expect(check(), isTrue);
}

Future<bool> _tcpPortFree(int port) async {
  try {
    final ServerSocket socket = await ServerSocket.bind(InternetAddress.anyIPv4, port);
    await socket.close();
    return true;
  } catch (_) {
    return false;
  }
}

Future<bool> _udpPortFree(int port) async {
  try {
    final RawDatagramSocket socket =
        await RawDatagramSocket.bind(InternetAddress.anyIPv4, port);
    socket.close();
    return true;
  } catch (_) {
    return false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late String support;
  late String docs;
  late PathProviderPlatform oldProvider;
  late MemorySecretStore secrets;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('r58-startup-');
    support = '${tmp.path}/support';
    docs = '${tmp.path}/docs';
    oldProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProvider(support: support, documents: docs);
    secrets = MemorySecretStore();
    SecureSecrets.setStoreForTesting(secrets);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    Onboarding.debugOverride = null;
    PairToken.debugReset();
    PairIdentity.debugReset();
    FileTransferService.debugReset();
    ModelChoice.override = null;
  });

  tearDown(() async {
    await FileTransferService.instance.stop();
    FileTransferService.debugReset();
    PathProviderPlatform.instance = oldProvider;
    Onboarding.debugOverride = null;
    PairToken.debugReset();
    PairIdentity.debugReset();
    ModelChoice.override = null;
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('during setup the startup gate starts nothing', () async {
    final bool tcpInitiallyFree = await _tcpPortFree(51820);
    final bool udpInitiallyFree = await _udpPortFree(51822);
    expect(await Onboarding.isDone(), isFalse);
    int starts = 0;
    for (int step = 0; step < 3; step++) {
      final AppServices? result = await startServicesForLaunch(
        onboarded: await Onboarding.isDone(),
        start: () async {
          starts++;
          throw StateError('must not start during setup');
        },
      );
      expect(result, isNull, reason: 'setup step $step must not start services');
    }
    expect(starts, 0);
    expect(secrets.values, isEmpty);
    expect(_hasFileNamed(Directory(support), 'link.key'), isFalse);
    expect(_hasFileNamed(Directory(support), 'state.json'), isFalse);
    expect(_hasFileNamed(Directory(support), 'identity.seed'), isFalse);
    if (tcpInitiallyFree) expect(await _tcpPortFree(51820), isTrue);
    if (udpInitiallyFree) expect(await _udpPortFree(51822), isTrue);
  });

  test('fresh launch has no identity, key or listener; completed launch starts and works', () async {
    final _FakeClipboard clipboard = _FakeClipboard();
    int starts = 0;
    Future<AppServices> startNow() {
      starts++;
      return launchNexusServices(
        dataDir: '${tmp.path}/data',
        clipboard: clipboard,
        startAgentDashboard: false,
        startBridge: false,
      );
    }

    final bool tcpInitiallyFree = await _tcpPortFree(51820);
    final bool udpInitiallyFree = await _udpPortFree(51822);

    // Fresh install: the real startup gate reads Onboarding.isDone() false.
    expect(await Onboarding.isDone(), isFalse);
    final AppServices? before = await startServicesForLaunch(
      onboarded: await Onboarding.isDone(),
      start: startNow,
    );
    expect(before, isNull);
    expect(starts, 0, reason: 'the bootstrap must not run before onboarding');
    final Directory dataDir = Directory('${tmp.path}/data');
    expect(dataDir.existsSync() && dataDir.listSync().isNotEmpty, isFalse,
        reason: 'no state or identity file may exist before setup');
    expect(secrets.values, isEmpty, reason: 'no pairing token/key may exist before setup');
    expect(_hasFileNamed(Directory(support), 'link.key'), isFalse);
    expect(_hasFileNamed(Directory(support), 'link.crt'), isFalse);
    expect(_hasFileNamed(Directory(support), 'identity.seed'), isFalse);
    expect(_hasFileNamed(Directory(support), 'state.json'), isFalse);
    if (tcpInitiallyFree) {
      expect(await _tcpPortFree(51820), isTrue,
          reason: 'nothing may listen on TCP 51820 during fresh setup');
    }
    if (udpInitiallyFree) {
      expect(await _udpPortFree(51822), isTrue,
          reason: 'nothing may listen on UDP 51822 during fresh setup');
    }

    // The person finishes setup; now the same path starts identity and sockets.
    SharedPreferences.setMockInitialValues(<String, Object>{Onboarding.key: true});
    expect(await Onboarding.isDone(), isTrue);
    AppServices? started;
    addTearDown(() async {
      await FileTransferService.instance.stop();
      FileTransferService.debugReset();
      if (started != null) await stopAppServices(started!);
    });
    started = await startServicesForLaunch(
      onboarded: await Onboarding.isDone(),
      start: startNow,
    );
    expect(started, isNotNull);
    expect(starts, 1);
    expect(started!.identity.id, isNot('unknown'));
    expect(isValidDeviceId(started.identity.id), isTrue);
    expect(File('${tmp.path}/data/state.json').existsSync(), isTrue);
    expect(secrets.values.containsKey(SecureSecrets.keyPairToken), isTrue,
        reason: 'starting after setup creates the device token');
    await _until(() => File('$support/nexus/tls/link.key').existsSync());
    expect(File('$support/nexus/tls/link.crt').existsSync(), isTrue);
    expect(started.mesh.supervisor?.running, isTrue);
    expect(started.mesh.port, greaterThan(0));
    await _until(() => FileTransferService.instance.boundPort > 0);
    final int meshPort = started.mesh.port;
    expect(await _tcpPortFree(meshPort), isFalse,
        reason: 'the mesh must hold its listening port after setup');
    if (tcpInitiallyFree) {
      expect(await _tcpPortFree(51820), isFalse,
          reason: 'TCP 51820 starts listening once setup completes');
    }
    if (udpInitiallyFree) {
      for (int i = 0;
          i < 80 && started.mesh.discoveryBoundPort != 51822;
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(started.mesh.discoveryBoundPort, 51822,
          reason: 'UDP 51822 starts listening once setup completes');
    }

    await FileTransferService.instance.stop();
    FileTransferService.debugReset();
    await stopAppServices(started);
    started = null;
    if (tcpInitiallyFree) {
      expect(await _tcpPortFree(51820), isTrue,
          reason: 'stopping gives the mesh port back');
    }
    expect(await _tcpPortFree(meshPort), isTrue,
        reason: 'stopping gives the test mesh port back');
  });

  test('an existing completed install starts at launch and keeps its identity', () async {
    final Directory dataDir = Directory('${tmp.path}/existing')..createSync(recursive: true);
    final NexusStore seeded = NexusStore(explicitPath: '${dataDir.path}/state.json');
    await seeded.load();
    final DeviceInfo known = DeviceInfo(id: 'r58-existing-pc', name: 'Existing PC', platform: 'linux');
    seeded.setIdentity(known);
    await seeded.save();
    SharedPreferences.setMockInitialValues(<String, Object>{Onboarding.key: true});
    expect(await Onboarding.isDone(), isTrue);

    AppServices? started;
    addTearDown(() async {
      await FileTransferService.instance.stop();
      FileTransferService.debugReset();
      if (started != null) await stopAppServices(started!);
    });
    started = await startServicesForLaunch(
      onboarded: await Onboarding.isDone(),
      start: () => launchNexusServices(
        dataDir: dataDir.path,
        clipboard: _FakeClipboard(),
        startAgentDashboard: false,
        startBridge: false,
      ),
    );
    expect(started, isNotNull);
    expect(started!.identity.id, known.id);
    expect(started.identity.name, known.name);
    expect(started.mesh.supervisor?.running, isTrue);
    await FileTransferService.instance.stop();
    FileTransferService.debugReset();
    await stopAppServices(started);
    started = null;
  });
}
