// Round 53 Job 3: life changes while running, with fakes and loopback only.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/link_tls.dart';
import 'package:nexus/core/mic_access.dart';
import 'package:nexus/core/notification_sync.dart';
import 'package:nexus/core/pair_invite.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/core/pc_update.dart';
import 'package:nexus/core/reminders.dart';
import 'package:nexus/mesh/connection_supervisor.dart';
import 'package:nexus/mesh/mesh_transport.dart';
import 'package:nexus/mesh/updater.dart';

class _Clock {
  DateTime now = DateTime.utc(2026, 12, 26, 12);
  DateTime call() => now;
  void advance(Duration by) => now = now.add(by);
}

class _Transport implements MeshTransport {
  _Transport(this.clock);
  final _Clock clock;
  bool reachable = true;
  int beats = 0;
  DateTime? seen;

  @override
  List<TransportPeer> peers() =>
      const <TransportPeer>[TransportPeer(id: 'peer-r53', name: 'Peer')];

  @override
  DateTime? lastHeardAt(String id) => seen;

  @override
  Future<void> beat() async {
    beats++;
    if (reachable) seen = clock.now;
  }
}

void _chmod(Directory dir, int mode) {
  final ProcessResult r = Process.runSync('chmod', <String>['$mode', dir.path]);
  if (r.exitCode != 0) {
    throw StateError('chmod failed: ${r.stderr}');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('permission revoked mid-call', () {
    test('microphone grant then permanent/temporary refusal then throw never crashes',
        () async {
      MicrophoneAccess.debugReset();
      addTearDown(() {
        MicrophoneAccess.debugRequestOverride = null;
        MicrophoneAccess.debugReset();
      });

      MicrophoneAccess.debugRequestOverride = () async =>
          const MicrophonePermissionResult(granted: true);
      expect((await MicrophoneAccess.requestOnce()).granted, isTrue);

      // The person revokes it during the call: the next ask is a refusal with
      // a reason and the permanent flag is remembered.
      MicrophoneAccess.debugRequestOverride = () async =>
          const MicrophonePermissionResult(
            granted: false,
            message: 'Microphone permission needed',
          );
      final MicrophonePermissionResult denied =
          await MicrophoneAccess.requestOnce();
      expect(denied.granted, isFalse);
      expect(denied.message, isNotEmpty);

      // A throwing seam is still a refusal, never an exception into the UI.
      MicrophoneAccess.debugRequestOverride = () async =>
          throw StateError('permission revoked mid-call');
      final MicrophonePermissionResult thrown =
          await MicrophoneAccess.requestOnce();
      expect(thrown.granted, isFalse);
      expect(thrown.message, isNotEmpty);
    });

    test('storage write permission removed mid-chat keeps old file and recovers',
        () async {
      final Directory root =
          Directory.systemTemp.createTempSync('nexus_r53_storage_');
      addTearDown(() async {
        _chmod(root, 700);
        if (root.existsSync()) root.deleteSync(recursive: true);
      });
      final DocumentsChatLogStore store = DocumentsChatLogStore(
        directory: () async => root,
      );
      final ChatLog chat = ChatLog(store: store, sessions: store);
      await chat.attach();

      chat.save(const <ChatEntry>[ChatEntry('before revoke', mine: true)]);
      await store.flush();
      final File file = File('${root.path}/$kChatSessionsFileName');
      expect(file.existsSync(), isTrue);
      final String before = file.readAsStringSync();
      expect(before, contains('before revoke'));

      // Permission to write the app folder disappears mid-session.
      _chmod(root, 500);
      chat.save(const <ChatEntry>[ChatEntry('while revoked', mine: true)]);
      await store.flush();
      // The old file is intact, no temp is left, and no exception escaped.
      expect(file.readAsStringSync(), before);
      expect(File('${file.path}.tmp').existsSync(), isFalse);

      // Permission returns: the next write lands whole.
      _chmod(root, 700);
      chat.save(const <ChatEntry>[
        ChatEntry('before revoke', mine: true),
        ChatEntry('after restore', mine: false),
      ]);
      await store.flush();
      expect(file.readAsStringSync(), contains('after restore'));
      expect(File('${file.path}.tmp').existsSync(), isFalse);
    });

    test('a failed chat rename leaves no temp and does not crash', () async {
      final Directory root =
          Directory.systemTemp.createTempSync('nexus_r53_chat_rename_');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });
      // A directory at the target path makes rename fail after the temp write.
      Directory('${root.path}/$kChatSessionsFileName').createSync();
      final DocumentsChatLogStore store = DocumentsChatLogStore(
        directory: () async => root,
      );
      final ChatLog chat = ChatLog(store: store, sessions: store);
      await chat.attach();
      chat.save(const <ChatEntry>[ChatEntry('cannot land', mine: true)]);
      await store.flush();
      expect(
        File('${root.path}/$kChatSessionsFileName.tmp').existsSync(),
        isFalse,
      );
      expect(
        FileSystemEntity.isDirectorySync(
          '${root.path}/$kChatSessionsFileName',
        ),
        isTrue,
      );
    });

    test('notification preference unavailable is off and set never throws',
        () async {
      // A test with no preferences plugin must read off and accept a toggle
      // without throwing. (The Android notification permission itself is
      // native; Dart only owns this preference.)
      final bool before = await NotificationSync.isOn('peer-r53');
      expect(before, isFalse);
      await NotificationSync.set('peer-r53', true);
      expect(await NotificationSync.isOn('peer-r53'), isFalse);
    });
  });

  group('network changes mid-session', () {
    test('Wi-Fi off marks the link down; back on retries at once', () async {
      final _Clock clock = _Clock();
      final _Transport transport = _Transport(clock);
      final StreamController<bool> changes = StreamController<bool>.broadcast();
      addTearDown(changes.close);
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        transport: transport,
        networkChanges: changes.stream,
        clock: clock.call,
        tickInterval: const Duration(hours: 1),
        initialBackoff: const Duration(seconds: 2),
        maxBackoff: const Duration(seconds: 60),
      );
      addTearDown(supervisor.stop);
      await supervisor.start();
      // The first tick sends the first beat; the next tick sees the answer.
      await supervisor.tick();
      expect(supervisor.links.single.up, isTrue);
      transport.reachable = false;

      changes.add(false);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(supervisor.links.single.up, isFalse);
      expect(supervisor.links.single.attempts, 0);

      // New network, same peer: the supervisor resets the wait and beats now.
      clock.advance(const Duration(seconds: 1));
      transport.reachable = true;
      final int beatsBefore = transport.beats;
      changes.add(true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(transport.beats, greaterThan(beatsBefore));
      await supervisor.tick();
      expect(supervisor.links.single.up, isTrue);
      expect(supervisor.links.single.attempts, 0);
    });

    test('a captive portal page is a failure, not an update or a crash',
        () async {
      HttpOverrides.global = null;
      final HttpServer portal = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => portal.close(force: true));
      unawaited(
        portal.forEach((HttpRequest request) async {
          request.response
            ..statusCode = 200
            ..headers.contentType = ContentType.html
            ..write('<html><body>Sign in to continue</body></html>');
          await request.response.close();
        }),
      );
      // The GitHub updater must not call HTML "up to date".
      final UpdateCheck check = await Updater.checkForUpdate(
        currentVersion: '1.3.0',
        fetch: (_) async =>
            const UpdateResponse(200, '<html>Sign in</html>'),
      );
      expect(check.info, isNull);
      expect(check.failed, isTrue);
      expect(check.failure, contains('could not read'));

      // The phone update manifest fetch returns null on HTML, not a throw.
      LinkTls.debugUsePlainHttp = true;
      addTearDown(() => LinkTls.debugUsePlainHttp = false);
      PairIdentity.override = () => const PairIdentity(
            name: 'Phone R53',
            id: 'phone-r53',
            publicKey: 'phone-key',
          );
      addTearDown(() => PairIdentity.override = null);
      final PairedDevice device = PairedDevice(
        id: 'pc-r53',
        name: 'PC',
        publicKey: 'pc-key',
        addresses: const <String>['127.0.0.1'],
        port: portal.port,
        code: 'pc-token-r53',
        updatePublicKey: 'not-empty-key',
      );
      final PcUpdateInfo? info = await PcUpdate.fetchManifest(device);
      expect(info, isNull);
    });
  });

  group('screen off and doze during a sync', () {
    test('a long doze drops the link; traffic after wake restores it once',
        () async {
      final _Clock clock = _Clock();
      final _Transport transport = _Transport(clock);
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        transport: transport,
        clock: clock.call,
        tickInterval: const Duration(hours: 1),
      );
      addTearDown(supervisor.stop);
      await supervisor.start();
      expect(supervisor.links.single.up, isTrue);

      // Screen off for five minutes: no traffic, clock jumped far ahead.
      clock.advance(const Duration(minutes: 5));
      await supervisor.tick();
      expect(supervisor.links.single.up, isFalse);

      // Screen wakes and the peer answers; one tick restores it, no crash.
      transport.reachable = true;
      await transport.beat();
      await supervisor.tick();
      expect(supervisor.links.single.up, isTrue);
      expect(supervisor.links.single.attempts, 0);
    });

    test('a delayed sync frame still merges once and never duplicates lines',
        () async {
      final ChatLog source = ChatLog(store: MemoryChatLogStore());
      await source.attach();
      source.save(const <ChatEntry>[ChatEntry('Hello', mine: true)]);
      final Map<String, dynamic> exported =
          source.exportSyncState(sessionId: source.activeSessionId!);
      final ChatLog chat = ChatLog(store: MemoryChatLogStore());
      await chat.attach();
      // A frame held through doze arrives twice after wake.
      expect(chat.applySyncState(exported), isTrue);
      chat.applySyncState(exported);
      final ChatSession applied =
          chat.sessions.singleWhere((ChatSession s) => s.id == exported['sessionId']);
      expect(applied.entries.where((ChatEntry e) => e.text == 'Hello').length, 1);
    });
  });

  group('clock and timezone change during a timer or offer', () {
    test('timer fires once across clock jumps backwards and forwards',
        () async {
      final DateTime t0 = DateTime.utc(2026, 12, 26, 12);
      DateTime now = t0;
      Reminders.nowOverride = () => now;
      addTearDown(() => Reminders.nowOverride = null);
      final ReminderEngine engine = ReminderEngine();
      addTearDown(engine.dispose);
      int fired = 0;
      engine.onFired = (_) => fired++;
      engine.register('tea', t0.add(const Duration(minutes: 5)));

      now = t0.add(const Duration(minutes: 5));
      engine.check();
      expect(fired, 1);

      // Clock jumps back two hours: the spent timer must not fire again.
      now = t0.subtract(const Duration(hours: 2));
      engine.check();
      expect(fired, 1);

      // Clock jumps forward two hours: still spent.
      now = t0.add(const Duration(hours: 2));
      engine.check();
      expect(fired, 1);
    });

    test('timezone offset change on the same instant does not double-fire',
        () async {
      final DateTime instant = DateTime.utc(2026, 12, 26, 10);
      DateTime now = instant.subtract(const Duration(seconds: 1));
      Reminders.nowOverride = () => now;
      addTearDown(() => Reminders.nowOverride = null);
      final ReminderEngine engine = ReminderEngine();
      addTearDown(engine.dispose);
      int fired = 0;
      engine.onFired = (_) => fired++;
      engine.register('call', instant);
      // Same moment expressed with a +02:00 offset.
      now = DateTime.parse('2026-12-26T12:00:00+02:00');
      engine.check();
      expect(fired, 1);
      now = DateTime.parse('2026-12-26T13:00:01+03:00');
      engine.check();
      expect(fired, 1);
    });
  });

  group('storage full during chat write or update', () {
    test('low free space refuses a PC update before any file is made',
        () async {
      PcUpdate.debugInstalledBuild = 199;
      PcUpdate.debugFreeBytesOverride = 100;
      addTearDown(() {
        PcUpdate.debugInstalledBuild = null;
        PcUpdate.debugFreeBytesOverride = null;
      });
      final Directory folder =
          Directory.systemTemp.createTempSync('nexus_r53_update_');
      addTearDown(() {
        if (folder.existsSync()) folder.deleteSync(recursive: true);
      });
      const PcUpdateInfo info = PcUpdateInfo(
        versionCode: 200,
        versionName: '1.4.0',
        size: 4096,
        sha256:
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        signature: 'c2ln',
      );
      const PairedDevice device = PairedDevice(
        id: 'pc-r53',
        name: 'PC',
        publicKey: 'pc-key',
        addresses: <String>['127.0.0.1'],
        port: 51821,
        code: 'token-r53',
        updatePublicKey: 'key-r53',
      );
      final PcDownloadResult result = await PcUpdate.download(
        device,
        info,
        folder: folder,
      );
      expect(result.ok, isFalse);
      expect(result.badDownload, isFalse);
      expect(result.message, kNoSpaceMessage);
      expect(folder.listSync(), isEmpty);
    });

    test('exact one-megabyte safety margin is enforced at the boundary',
        () async {
      PcUpdate.debugInstalledBuild = 199;
      PcUpdate.debugFreeBytesOverride = 4096 + 1024 * 1024 - 1;
      addTearDown(() {
        PcUpdate.debugInstalledBuild = null;
        PcUpdate.debugFreeBytesOverride = null;
      });
      const PcUpdateInfo info = PcUpdateInfo(
        versionCode: 200,
        versionName: '1.4.0',
        size: 4096,
        sha256:
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        signature: 'c2ln',
      );
      const PairedDevice device = PairedDevice(
        id: 'pc-r53',
        name: 'PC',
        publicKey: 'pc-key',
        addresses: <String>['127.0.0.1'],
        port: 51821,
        code: 'token-r53',
        updatePublicKey: 'key-r53',
      );
      final PcDownloadResult result = await PcUpdate.download(
        device,
        info,
        folder: Directory.systemTemp,
      );
      expect(result.message, kNoSpaceMessage);
    });
  });
}
