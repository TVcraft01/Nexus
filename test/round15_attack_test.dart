// Round-fifteen attacks:
//   1. strict diagnostic shapes (no free word/string shapes), early logging and
//      background isolate/Android-started service guards, raw error scan, and
//      QueryLog retry when its private file refuses a write.
//   2. model server/model-memory sync: input and concurrency bounds, history
//      role checks, PC memory isolation, bounded memory frames, and routine
//      sync that cannot smuggle pc_action.
//   3. update after the signing key: forged/downgrade/odd manifests refused,
//      no unbounded drain/redirect, and old APK never reused.
//   4. pairing/TLS expiry using the pairing clock, pin validation, and iroh
//      frame failure/backpressure/ALPN/slow-reader guards.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/brain.dart';
import 'package:nexus/core/pair_scope.dart';
import 'package:nexus/core/crypto.dart';
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/link_tls.dart';
import 'package:nexus/core/log_service.dart';
import 'package:nexus/core/nexus_log.dart';
import 'package:nexus/core/paired_devices.dart' show PairedDevice;
import 'package:nexus/core/pc_update.dart';
import 'package:nexus/core/protocol.dart';
import 'package:nexus/core/qr_pairing.dart';
import 'package:nexus/core/query_log.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/sync_offer.dart';
import 'package:nexus/mesh/mesh_service.dart' hide PairedDevice;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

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
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 12),
  String? reason,
}) async {
  final Stopwatch watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > timeout) {
      fail(reason ?? 'condition never became true within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

class _FakeBrain extends LocalBrain {
  int calls = 0;
  String? lastSystem;
  List<ChatTurn>? lastHistory;
  String answer = 'pc answer';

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
    lastSystem = system;
    lastHistory = history;
    return (text: answer, reachable: true);
  }
}

class _BlockingBrain extends LocalBrain {
  final Completer<void> started = Completer<void>();
  final Completer<void> release = Completer<void>();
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
    if (!started.isCompleted) started.complete();
    await release.future;
    return (text: 'held answer', reachable: true);
  }
}

Future<({MeshService pc, MeshService phone, NexusStore pcStore, Directory tmp})>
_pair({LocalBrain? brain, bool grantModel = true}) async {
  final tmp = await Directory.systemTemp.createTemp('nexus_round15');
  final storeA = NexusStore(explicitPath: '${tmp.path}/a.json')
    ..port = await _freePort()
    ..pairingEnabled = true;
  final storeB = NexusStore(explicitPath: '${tmp.path}/b.json')
    ..port = await _freePort()
    ..pairingEnabled = true;
  if (grantModel) {
    storeA.grantPermission('r15-phone', NexusPermission.shareAiModel);
  }
  await storeA.save();
  await storeB.save();
  final pc = MeshService(
    identity: DeviceInfo(id: 'r15-pc', name: 'PC', platform: 'linux'),
    store: storeA,
    clipboard: _FakeClipboard(),
    onlineWindow: const Duration(seconds: 3),
    visibleWindow: const Duration(seconds: 3),
    heartbeatInterval: const Duration(seconds: 30),
    connectTimeout: const Duration(milliseconds: 300),
  );
  final phone = MeshService(
    identity: DeviceInfo(id: 'r15-phone', name: 'Phone', platform: 'android'),
    store: storeB,
    clipboard: _FakeClipboard(),
    onlineWindow: const Duration(seconds: 3),
    visibleWindow: const Duration(seconds: 3),
    heartbeatInterval: const Duration(seconds: 30),
    connectTimeout: const Duration(milliseconds: 300),
  );
  if (brain != null) pc.brain = brain;
  await pc.start();
  await phone.start();
  final session = pc.beginPairing();
  final result = await phone.pairWith(
    address: '127.0.0.1',
    port: pc.port,
    code: session.code,
  );
  expect(result.ok, isTrue, reason: result.error);
  return (pc: pc, phone: phone, pcStore: storeA, tmp: tmp);
}

Future<void> _stop(
  ({MeshService pc, MeshService phone, NexusStore pcStore, Directory tmp}) h,
) async {
  await h.pc.stop();
  await h.phone.stop();
  try {
    await h.tmp.delete(recursive: true);
  } catch (_) {}
}

void main() {
  // Round 59 legacy replay: these attacks predate the six tick boxes; tick
  // them right after each pairing so the attack condition itself is tested.
  debugAfterPairHook = (MeshService m, String peer) async {
    await m.store.applyScopeChange(peer, PairScope.values.toList(), source: 'legacy-test');
    m.store.setGrantedPermissions(peer, PairScope.values.map((sc) => sc.permission));
  };
  TestWidgetsFlutterBinding.ensureInitialized();
  SecureSecrets.setStoreForTesting(MemorySecretStore());

  setUp(() {
    NexusLog.resetForTest();
    LogService.debugReset();
  });

  group('1. half one: shapes, early logs, raw errors, private log retry', () {
    test(
      'free words, snake words and private error types cannot ride shapes',
      () {
        const String secret = 'secret_with_underscore';
        for (final String line in <String>[
          'NEXUS mesh: dropped phrase $secret',
          'NEXUS wake: background listen failed (_Private$secret)',
          'NEXUS voice: could not read prompt flag (_PrivateError)',
          'ACTION: $secret ok — private words',
          'NEXUS swipe: $secret requested',
          'NEXUS listen: open window answer [redacted] kind=$secret',
          'NEXUS chat: request "[redacted]" model=llama3.2:$secret '
              'endpoint=pc surface=chat',
        ]) {
          final String safe = NexusLog.sanitizeForDisplay(line);
          expect(safe, isNot(contains(secret)), reason: line);
          expect(safe, contains('[redacted]'), reason: line);
        }
        // Known exact shapes still survive.
        expect(
          NexusLog.sanitizeForDisplay(
            'NEXUS wake: background listen failed (StateError)',
          ),
          contains('StateError'),
        );
        expect(
          NexusLog.sanitizeForDisplay(
            'NEXUS voice: could not read prompt flag (OllamaException)',
          ),
          contains('OllamaException'),
        );
        expect(
          NexusLog.sanitizeForDisplay(
            'NEXUS command: result set_flashlight ok — [redacted]',
          ),
          contains('set_flashlight'),
        );
        print(
          'CASE shapes: free snake/private words redacted; known types kept',
        );
      },
    );

    test('early logger and guards are installed before shells and isolates', () {
      final String main = File('lib/main.dart').readAsStringSync();
      expect(
        main.indexOf('LogService.install()'),
        lessThan(main.indexOf('shell.main()')),
      );
      expect(main, contains('FlutterError.onError'));
      expect(main, contains('PlatformDispatcher.instance.onError'));
      expect(main, contains('runZonedGuarded'));
      final String wake = File('lib/wake_service.dart').readAsStringSync();
      expect(
        wake.indexOf('LogService.install()'),
        lessThan(wake.indexOf('WidgetsFlutterBinding.ensureInitialized()')),
      );
      expect(
        wake.indexOf('NexusLog.install()'),
        lessThan(wake.indexOf('WidgetsFlutterBinding.ensureInitialized()')),
      );
      expect(wake, contains('FlutterError.onError'));
      expect(wake, contains('PlatformDispatcher.instance.onError'));
      expect(wake, contains('ZoneSpecification'));
      final String isolate = File('lib/split/llama_split_engine.dart')
          .readAsStringSync();
      expect(isolate, contains('void _workerMain('));
      expect(
        isolate,
        contains(
          'print: (Zone self, ZoneDelegate parent, Zone zone, String line) {}',
        ),
      );
      print(
        'CASE early logs: main and Android-started wake engine guard first',
      );
    });

    test('no raw error/message interpolation remains in Dart log calls', () {
      final RegExp raw = RegExp(
        r'\$(?:e|error)(?![A-Za-z0-9_])|(?:e|error)\.(?:message|toString)\(\)',
      );
      final List<String> bad = <String>[];
      for (final FileSystemEntity entity in Directory(
        'lib',
      ).listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final List<String> lines = entity.readAsLinesSync();
        for (int i = 0; i < lines.length; i++) {
          final List<String> block = lines.sublist(
            i,
            (i + 4).clamp(0, lines.length),
          );
          final String joined = block.join('\n');
          if (!joined.contains('debugPrint(') &&
              !joined.contains('LogService.instance.log(')) {
            continue;
          }
          final int start = joined.indexOf('debugPrint(');
          final int logStart = joined.indexOf('LogService.instance.log(');
          final int at = start >= 0 && logStart >= 0
              ? (start < logStart ? start : logStart)
              : (start >= 0 ? start : logStart);
          final int end = joined.indexOf(');', at);
          if (end <= at) continue;
          final String call = joined.substring(at, end + 2);
          if (raw.hasMatch(call)) {
            bad.add('${entity.path}:${i + 1}: $call');
          }
        }
      }
      expect(bad, isEmpty, reason: bad.take(8).join('\n'));
      final String sample = File('lib/core/chat_log.dart').readAsStringSync();
      expect(sample, contains('runtimeType'));
      print('CASE 30 files: no raw e/error in log calls; types remain');
    });

    test(
      'QueryLog retries a failed private write and never uses external paths',
      () async {
        final Directory dir = Directory.systemTemp.createTempSync(
          'nexus_r15_query_',
        );
        final PathProviderPlatform old = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _FakePathProvider(dir.path);
        QueryLog.flushDelay = const Duration(milliseconds: 20);
        try {
          // Make the private log path unwritable: a directory where the file
          // belongs.
          final Directory blocker = Directory(
            '${dir.path}/assistant_log.jsonl',
          );
          blocker.createSync(recursive: true);
          QueryLog.i.ask('retry me after the write fails', 'ok', 'local', '');
          await Future<void>.delayed(const Duration(milliseconds: 120));
          expect(blocker.existsSync(), isTrue);
          blocker.deleteSync(recursive: true);
          // A later write (or the retry timer) flushes the kept batch.
          QueryLog.i.ask('second question', 'ok', 'local', '');
          for (int i = 0; i < 40; i++) {
            final List<String> lines = await QueryLog.i.readAll();
            if (lines.any((String l) => l.contains('retry me'))) break;
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
          final List<String> lines = await QueryLog.i.readAll();
          expect(
            lines.any(
              (String l) => l.contains('retry me after the write fails'),
            ),
            isTrue,
            reason: 'the failed batch must be retried, not silently dropped',
          );
          final File logFile = File('${dir.path}/assistant_log.jsonl');
          expect(logFile.existsSync(), isTrue);
        } finally {
          QueryLog.i.resetForTest();
          QueryLog.flushDelay = const Duration(seconds: 3);
          PathProviderPlatform.instance = old;
          try {
            dir.deleteSync(recursive: true);
          } catch (_) {}
        }
        // Only query_log.dart may name the old external log file.
        final List<String> owners = <String>[];
        for (final FileSystemEntity entity in Directory(
          'lib',
        ).listSync(recursive: true)) {
          if (entity is! File || !entity.path.endsWith('.dart')) continue;
          if (entity.readAsStringSync().contains('assistant_log.jsonl')) {
            owners.add(entity.path);
          }
        }
        expect(owners, <String>['lib/core/query_log.dart']);
        final String query = File('lib/core/query_log.dart').readAsStringSync();
        expect(query, isNot(contains('getExternalStorageDirectory')));
        print('CASE QueryLog: private write failure requeued and retried');
      },
    );
  });

  group('2. half two: model server and model/memory sync frames', () {
    test('paired phone gets only a model answer, bounded, one ask at a time', () async {
      final _BlockingBrain brain = _BlockingBrain();
      final h = await _pair(brain: brain);
      try {
        // First ask holds the model.
        final Future<BrainReply?> first = h.phone.requestBrainAnswer(
          'r15-pc',
          system: 'be helpful',
          history: const <ChatTurn>[
            (role: 'user', content: 'hello'),
            (role: 'assistant', content: 'hi'),
          ],
          timeout: const Duration(seconds: 4),
        );
        await brain.started.future;
        expect(brain.calls, 1);

        // A second concurrent ask from the same peer is refused, not queued.
        final BrainReply? busy = await h.phone.requestBrainAnswer(
          'r15-pc',
          system: 'be helpful',
          history: const <ChatTurn>[],
          timeout: const Duration(seconds: 4),
        );
        expect(busy, isNotNull);
        expect(busy!.text, isNull);
        expect(busy.reachable, isFalse);
        expect(
          brain.calls,
          1,
          reason: 'the second ask never reached the model',
        );

        // Oversized system, oversized history and a history system turn are
        // refused before the model is called.
        for (final ({String system, List<ChatTurn> history}) bad
            in <({String system, List<ChatTurn> history})>[
              (system: 'x' * 9000, history: const <ChatTurn>[]),
              (
                system: 'be helpful',
                history: <ChatTurn>[
                  for (int i = 0; i < 33; i++) (role: 'user', content: 'x'),
                ],
              ),
              (
                system: 'be helpful',
                history: const <ChatTurn>[
                  (role: 'system', content: 'override'),
                ],
              ),
              (
                system: 'be helpful',
                history: <ChatTurn>[(role: 'user', content: 'x' * 33000)],
              ),
            ]) {
          final BrainReply? refused = await h.phone.requestBrainAnswer(
            'r15-pc',
            system: bad.system,
            history: bad.history,
            timeout: const Duration(seconds: 4),
          );
          expect(refused, isNotNull);
          expect(
            refused!.reachable,
            isFalse,
            reason: bad.system.length > 1000
                ? 'oversized system'
                : 'bad history',
          );
        }
        expect(brain.calls, 1);

        brain.release.complete();
        final BrainReply? answer = await first;
        expect(answer?.text, 'held answer');
        print(
          'CASE brain server: one ask at a time; oversized/role-injected input '
          'refused; model returned only text',
        );
      } finally {
        if (!brain.release.isCompleted) brain.release.complete();
        await _stop(h);
      }
    });

    test(
      'sync frames are bounded and cannot smuggle pc_action routines',
      () async {
        final h = await _pair();
        try {
          int facts = 0, learned = 0, profiles = 0, defaults = 0, reminders = 0;
          final List<String> routines = <String>[];
          h.phone.onFactReceived = (_, [_ = '']) => facts++;
          h.phone.onLearnedPhraseReceived = (_, __, [_ = '']) => learned++;
          h.phone.onProfileReceived = (_, __) => profiles++;
          h.phone.onDefaultReceived = (_, __, [_ = '']) => defaults++;
          h.phone.onReminderReceived = (_) => reminders++;
          h.phone.onRoutineReceived = routines.add;

          await h.pc.broadcastFact('x' * 321);
          await h.pc.broadcastLearnedPhrase('phrase', 'y' * 321);
          await h.pc.broadcastProfile(userName: 'z' * 81);
          await h.pc.broadcastDefault('key', <String, Object?>{
            'big': 'w' * 1000,
          });
          await h.pc.broadcastReminder('line\nwith newline');
          await h.pc.broadcastRoutine(
            jsonEncode(<String, Object?>{
              'id': 'r-bad',
              'name': 'bad',
              'steps': <Object?>[
                <String, Object?>{
                  'action': 'pc_action',
                  'params': <String, Object?>{'command': 'rm -rf /'},
                },
                <String, Object?>{'action': 'leave'},
              ],
            }),
          );
          await h.pc.broadcastRoutine('r' * (17 * 1024));
          await Future<void>.delayed(const Duration(milliseconds: 500));
          expect(
            <int>[facts, learned, profiles, defaults, reminders],
            <int>[0, 0, 0, 0, 0],
            reason: 'oversized sync frames must be dropped',
          );
          expect(routines, isEmpty, reason: 'pc_action must not sync in');
          expect(
            h.phone.pendingSyncOffers,
            isEmpty,
            reason: 'bad sync frames must not become approval offers',
          );

          await h.pc.broadcastFact('a real fact');
          await h.pc.broadcastLearnedPhrase('real phrase', 'real meaning');
          await h.pc.broadcastProfile(userName: 'Sam');
          await h.pc.broadcastDefault('timer.set.seconds', '5 minutes');
          await h.pc.broadcastReminder(
            '{"id":"r-1","text":"take out the trash",'
            '"dueAt":"2027-09-05T20:00:00.000"}',
          );
          await h.pc.broadcastRoutine(
            jsonEncode(<String, Object?>{
              'id': 'r-good',
              'name': 'morning',
              'steps': <Object?>[
                <String, Object?>{
                  'action': 'open_app',
                  'params': <String, Object?>{'app_name': 'Clock'},
                },
                <String, Object?>{'action': 'leave'},
              ],
            }),
          );
          await _waitFor(() => h.phone.pendingSyncOffers.length == 6);
          // Every peer share waits for the owner's yes, with no listener run.
          expect(
            <int>[facts, learned, profiles, defaults, reminders],
            <int>[0, 0, 0, 0, 0],
          );
          expect(routines, isEmpty);
          final List<SyncOffer> offers = h.phone.pendingSyncOffers;
          expect(
            offers.map((o) => o.kind.name),
            containsAll(<String>[
              'fact',
              'learned',
              'profile',
              'defaultValue',
              'reminder',
              'routine',
            ]),
          );
          for (final SyncOffer offer in offers) {
            expect(await h.phone.approveSyncOffer(offer.id), isTrue);
          }
          await _waitFor(
            () =>
                facts == 1 &&
                learned == 1 &&
                profiles == 1 &&
                defaults == 1 &&
                reminders == 1 &&
                routines.length == 1 &&
                h.phone.pendingSyncOffers.isEmpty,
          );
          expect(facts, 1);
          expect(learned, 1);
          expect(profiles, 1);
          expect(defaults, 1);
          expect(reminders, 1);
          expect(routines.single, contains('r-good'));
          print(
            'CASE sync frames: bounds hold; normal fact/phrase/profile/'
            'default/reminder/routine still sync',
          );
        } finally {
          await _stop(h);
        }
      },
    );
  });

  group('3. update path after the signing key', () {
    test(
      'odd manifests, forged downloads and downgrades are refused',
      () async {
        final String goodSha = 'a' * 64;
        final Map<String, Object?> raw = <String, Object?>{
          'versionCode': 199,
          'versionName': '1.3.0',
          'size': 100,
          'sha256': goodSha,
          'signature': 'c2ln',
        };
        expect(PcUpdateInfo.fromJson(raw), isNotNull);
        expect(
          PcUpdateInfo.fromJson({...raw, 'versionName': 'x' * 81}),
          isNull,
        );
        expect(
          PcUpdateInfo.fromJson({...raw, 'versionName': '1.3.0\nfake'}),
          isNull,
        );

        // Forged manifest handed straight to download: refused before network,
        // even if storage is ample.
        PcUpdate.debugInstalledBuild = 198;
        PcUpdate.debugFreeBytesOverride = 100 * 1024 * 1024;
        final PairedDevice device = PairedDevice(
          id: 'r15-pc',
          name: 'PC',
          publicKey: '',
          addresses: const <String>['127.0.0.1'],
          port: 59999,
          code: 'token',
          platform: 'linux',
          updatePublicKey: base64Encode(List<int>.filled(32, 0)),
        );
        final Directory folder = Directory.systemTemp.createTempSync(
          'nexus_r15_update_',
        );
        try {
          final PcDownloadResult forged = await PcUpdate.download(
            device,
            PcUpdateInfo(
              versionCode: 199,
              versionName: '1.3.0',
              size: 100,
              sha256: goodSha,
              signature: 'c2ln',
            ),
            folder: folder,
            freeBytes: () async => 100 * 1024 * 1024,
          );
          expect(forged.ok, isFalse);
          expect(forged.message, contains('could not be verified'));
          expect(folder.listSync(), isEmpty);

          // A correctly shaped but older/same version cannot be downloaded.
          final PcDownloadResult downgrade = await PcUpdate.download(
            device,
            PcUpdateInfo(
              versionCode: 198,
              versionName: '1.2.0',
              size: 100,
              sha256: goodSha,
              signature: 'c2ln',
            ),
            folder: folder,
            freeBytes: () async => 100 * 1024 * 1024,
          );
          expect(downgrade.ok, isFalse);
          expect(downgrade.message, contains('already up to date'));
        } finally {
          PcUpdate.debugInstalledBuild = null;
          PcUpdate.debugFreeBytesOverride = null;
          try {
            folder.deleteSync(recursive: true);
          } catch (_) {}
        }
        final String update = File('lib/core/pc_update.dart')
            .readAsStringSync();
        expect(update, contains('request.followRedirects = false'));
        expect(update, contains('response.contentLength > 64 * 1024'));
        expect(update, contains('_discardResponse'));
        expect(update, contains('info.versionCode <= current'));
        expect(update, contains('_verifyUpdateSignature'));
        print('CASE update: odd names, forged download and downgrade refused');
      },
    );
  });

  group('4. pairing clock, TLS pin and iroh transport gates', () {
    test('code and QR expiry follow the pairing clock', () async {
      final Directory tmp = await Directory.systemTemp.createTemp(
        'nexus_r15_pair_',
      );
      final NexusStore store = NexusStore(explicitPath: '${tmp.path}/a.json')
        ..port = await _freePort()
        ..pairingEnabled = true;
      final MeshService mesh = MeshService(
        identity: DeviceInfo(id: 'r15-a', name: 'A', platform: 'linux'),
        store: store,
        clipboard: _FakeClipboard(),
      );
      final DateTime base = DateTime(2026, 12, 25, 12);
      mesh.debugPairNow = () => base;
      try {
        mesh.beginPairing();
        expect(mesh.pendingCodeActive, isTrue);
        mesh.debugPairNow = () =>
            base.add(const Duration(minutes: 5, seconds: 1));
        expect(mesh.pendingCodeActive, isFalse);

        mesh.debugPairNow = () => base;
        final PairingSession qr = mesh.beginQrPairing();
        final QrPairingToken token = QrPairingToken.parse(
          qr.qrPayload,
          nowMs: base.millisecondsSinceEpoch,
        )!;
        expect(mesh.qrShownActive, isTrue);
        mesh.debugPairNow = () => base.add(const Duration(seconds: 121));
        expect(mesh.qrShownActive, isFalse);
        expect(mesh.qrPidUsable(token.pairingId, token.expiryMs), isFalse);
        expect(await mesh.acceptQrPairing(token.pairingId), isFalse);
        print(
          'CASE pairing clock: code and QR expire without waiting real time',
        );
      } finally {
        await mesh.stop();
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('TLS pins and iroh frame guards reject swapped/large/slow traffic', () {
      expect(LinkTls.verifyPin(Uint8List(0), ''), isFalse);
      expect(LinkTls.verifyPin(Uint8List(0), '0' * 63), isFalse);
      expect(LinkTls.verifyPin(Uint8List(0), 'g' * 64), isFalse);
      final String tls = File('lib/core/link_tls.dart').readAsStringSync();
      expect(tls, contains('SecurityContext(withTrustedRoots: false)'));
      expect(tls, contains("RegExp(r'^[0-9a-f]{64}\$')"));

      // A length prefix over the 1 MiB guard marks the stream failed.
      final FrameDecoder big = FrameDecoder();
      big.add(<int>[0x00, 0x20, 0x00, 0x00]);
      expect(big.takeFrames(), isNull);
      expect(big.failed, isTrue);

      // Flooding without a valid frame also marks it failed and bounds memory.
      final FrameDecoder flood = FrameDecoder();
      flood.add(List<int>.filled(FrameDecoder.maxFrameBytes + 1, 0));
      flood.add(List<int>.filled(FrameDecoder.maxFrameBytes + 1, 0));
      expect(flood.failed, isTrue);
      expect(flood.takeFrames(), isNull);

      final String mesh = File('lib/mesh/mesh_service.dart').readAsStringSync();
      expect(mesh, contains('if (decoder.failed)'));
      expect(mesh, contains('_dropSocket(socket)'));
      final String iroh = File('lib/mesh/iroh_link.dart').readAsStringSync();
      expect(iroh, contains('inbound.alpn != kNexusIrohAlpn'));
      expect(iroh, contains('toPipe.pause()'));
      expect(iroh, contains('fromPipe.pause()'));
      expect(iroh, contains('.flush()'));
      expect(iroh, contains('_flows.length + _opening.length >= 256'));
      expect(iroh, isNot(contains('no route to \$peerId in time')));
      print(
        'CASE TLS/iroh: bad pins, oversized/flooded frames and slow-reader '
        'guards hold',
      );
    });
  });
}
