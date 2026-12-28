// Round-seventeen attacks on round-sixteen fixes and on peer-shared knowledge:
//   1. model ask timeout: half frame, trickle, second ask at timeout;
//   2. sync caps: fast burst, exact-limit fact values, defaults+routines caps;
//   3. routine canonicalization: every alias, unsafe actions, leave;
//   4. update deadline: slow trickle and stall at the total limit, valid range;
//   5. pairing latches: clock rollback after failure, QR replay, same-second pairs;
//   6. iroh relay: concurrent opens, failed bind, flow count at 256;
//   7. owner approval for peer facts/reminders/routines and past-due rejection.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/brain.dart';
import 'package:nexus/core/pair_scope.dart';
import 'package:nexus/core/crypto.dart';
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/memory.dart';
import 'package:nexus/core/link_tls.dart';
import 'package:nexus/core/paired_devices.dart' show PairedDevice;
import 'package:nexus/core/pc_update.dart';
import 'package:nexus/core/protocol.dart';
import 'package:nexus/core/qr_pairing.dart';
import 'package:nexus/core/reminders.dart';
import 'package:nexus/core/routines.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/sync_offer.dart';
import 'package:nexus/mesh/iroh_link.dart';
import 'package:nexus/mesh/mesh_service.dart' hide PairedDevice;
import 'package:nexus/ui/sync_approval_card.dart';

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

Future<int> _freeUdpPort() async {
  final RawDatagramSocket probe = await RawDatagramSocket.bind(
    InternetAddress.loopbackIPv4,
    0,
  );
  final int port = probe.port;
  probe.close();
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
    await Future<void>.delayed(const Duration(milliseconds: 20));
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

class _FixedBrain extends LocalBrain {
  int calls = 0;
  String answer = 'fixed answer';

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
    return (text: answer, reachable: true);
  }
}

class _Pair {
  _Pair(this.pc, this.phone, this.tmp, this.code);
  final MeshService pc;
  final MeshService phone;
  final Directory tmp;
  final String code;

  Future<void> stop() async {
    await pc.stop();
    await phone.stop();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  }
}

Future<_Pair> _pair({LocalBrain? brain}) async {
  final Directory tmp = await Directory.systemTemp.createTemp('nexus_round17');
  final NexusStore storeA = NexusStore(explicitPath: '${tmp.path}/a.json')
    ..port = await _freePort()
    ..pairingEnabled = true;
  final NexusStore storeB = NexusStore(explicitPath: '${tmp.path}/b.json')
    ..port = await _freePort()
    ..pairingEnabled = true;
  storeA.grantPermission('r17-phone', NexusPermission.shareAiModel);
  await storeA.save();
  await storeB.save();
  final MeshService pc = MeshService(
    identity: DeviceInfo(id: 'r17-pc', name: 'PC', platform: 'linux'),
    store: storeA,
    clipboard: _FakeClipboard(),
    onlineWindow: const Duration(seconds: 3),
    visibleWindow: const Duration(seconds: 3),
    heartbeatInterval: const Duration(seconds: 30),
    connectTimeout: const Duration(milliseconds: 300),
  );
  final MeshService phone = MeshService(
    identity: DeviceInfo(id: 'r17-phone', name: 'Phone', platform: 'android'),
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
  final PairingSession session = pc.beginPairing();
  final PairResult result = await phone.pairWith(
    address: '127.0.0.1',
    port: pc.port,
    code: session.code,
  );
  expect(result.ok, isTrue, reason: result.error);
  return _Pair(pc, phone, tmp, session.code.trim().toUpperCase());
}

Future<Uint8List> _rawFrame({
  required String code,
  required String from,
  required String to,
  required String type,
  required Map<String, dynamic> payload,
  String? id,
}) async {
  final Uint8List key = await deriveSessionKey(
    pairingSecret: code,
    myId: from,
    peerId: to,
  );
  final NexusMessage msg = NexusMessage(
    type: type,
    from: from,
    to: to,
    payload: payload,
    id: id ?? 'raw-${DateTime.now().microsecondsSinceEpoch}',
    ts: DateTime.now().millisecondsSinceEpoch,
  );
  final String enc = await encryptToB64(
    utf8.encode(jsonEncode(msg.toJson())),
    key,
  );
  return FrameDecoder.encodeFrame(utf8.encode(jsonEncode({'enc': enc})));
}

Future<String> _pairRequestFrame({
  required String code,
  required String from,
  String id = 'p1',
}) async {
  final Uint8List key = await derivePairingKey(code);
  final Map<String, dynamic> msg = <String, dynamic>{
    'type': NexusMessage.pairRequest,
    'from': from,
    'payload': <String, dynamic>{
      'name': 'Attacker phone',
      'platform': 'android',
      'port': 51820,
      'transferToken': 'attacker-token',
      'linkCert': 'a' * 64,
      'updatePublicKey': '',
    },
    'id': id,
    'ts': DateTime.now().millisecondsSinceEpoch,
  };
  return encryptToB64(utf8.encode(jsonEncode(msg)), key);
}

Future<void> _sendPairFrame(Socket socket, String enc) async {
  socket.add(FrameDecoder.encodeFrame(utf8.encode(jsonEncode({'enc': enc}))));
  await socket.flush();
}

Future<String> _sha256(List<int> bytes) async {
  final Hash hash = await Sha256().hash(bytes);
  return hash.bytes.map((int b) => b.toRadixString(16).padLeft(2, '0')).join();
}

class _UpdateServer {
  _UpdateServer({required this.mode, required this.apk});
  final String mode;
  final List<int> apk;
  late Directory _tlsDir;
  late LinkIdentity identity;
  late Ed25519 _ed;
  late SimpleKeyPair _pair;
  String updatePublicKey = '';
  HttpServer? _server;
  final Completer<void> stop = Completer<void>();

  int get port => _server!.port;

  Future<void> start() async {
    _tlsDir = await Directory.systemTemp.createTemp('nexus_r17_update_tls_');
    identity = await LinkIdentity.loadOrCreate(_tlsDir);
    _ed = Ed25519();
    _pair = await _ed.newKeyPair();
    updatePublicKey = base64Encode((await _pair.extractPublicKey()).bytes);
    _server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      LinkTls.serverContext(identity),
    );
    unawaited(() async {
      await for (final HttpRequest request in _server!) {
        unawaited(_handle(request));
      }
    }());
  }

  Future<PcUpdateInfo> manifestFor(List<int> bytes) async {
    final String sha = await _sha256(bytes);
    const int version = 300;
    final String payload =
        'nexus/update/v1|$version|1.4.0|${bytes.length}|$sha';
    final Signature sig = await _ed.sign(utf8.encode(payload), keyPair: _pair);
    return PcUpdateInfo(
      versionCode: version,
      versionName: '1.4.0',
      size: bytes.length,
      sha256: sha,
      signature: base64Encode(sig.bytes),
    );
  }

  Future<void> _handle(HttpRequest request) async {
    if (request.uri.path == kPcUpdateManifestPath) {
      final PcUpdateInfo info = await manifestFor(apk);
      request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(info.toJson()));
      await request.response.close();
      return;
    }
    if (request.uri.path != kPcUpdateApkPath) {
      request.response.statusCode = 404;
      await request.response.close();
      return;
    }
    final HttpResponse response = request.response;
    if (mode == 'range206' || mode == 'range200') {
      response
        ..statusCode = mode == 'range206' ? 206 : 200
        ..headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes 0-${apk.length - 1}/${apk.length}',
        )
        ..headers.contentType = ContentType.binary
        ..headers.contentLength = apk.length
        ..add(apk);
      await response.close();
      return;
    }
    response
      ..statusCode = 200
      ..headers.contentType = ContentType.binary
      ..headers.contentLength = apk.length;
    if (mode == 'trickle') {
      for (int i = 0; i < 4; i++) {
        response.add(<int>[apk[i]]);
        await response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      await stop.future;
      return;
    }
    // 'stall': send part immediately, then stall with the total deadline near.
    response.add(apk.sublist(0, 8));
    await response.flush();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await stop.future;
  }

  PairedDevice device() => PairedDevice(
    id: 'r17-update-pc',
    name: 'Update PC',
    publicKey: 'key',
    addresses: const <String>['127.0.0.1'],
    port: port,
    code: 'update-token',
    platform: 'linux',
    linkCertFingerprint: identity.fingerprint,
    updatePublicKey: updatePublicKey,
  );

  Future<void> close() async {
    if (!stop.isCompleted) stop.complete();
    await _server?.close(force: true);
    try {
      await _tlsDir.delete(recursive: true);
    } catch (_) {}
  }
}

void main() {
  // Round 59 legacy replay: these attacks predate the six tick boxes; tick
  // them right after each pairing so the attack condition itself is tested.
  debugAfterPairHook = (MeshService m, String peer) async {
    await m.store.applyScopeChange(peer, PairScope.values.toList(), source: 'legacy-test');
    m.store.setGrantedPermissions(peer, PairScope.values.map((sc) => sc.permission));
  };
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  SecureSecrets.setStoreForTesting(MemorySecretStore());

  tearDown(() {
    PcUpdate.debugInstalledBuild = null;
    PcUpdate.debugFreeBytesOverride = null;
    PcUpdate.debugDownloadTimeout = null;
    PcUpdate.debugDownloadTotalTimeout = null;
    Reminders.nowOverride = null;
  });

  group('1. model ask timeout attacks', () {
    test('half frame neither frees the slot nor runs the brain; a ping trickle '
        'does not reset the timeout', () async {
      final _BlockingBrain brain = _BlockingBrain();
      final _Pair h = await _pair(brain: brain);
      h.pc.brainAskTimeout = const Duration(milliseconds: 700);
      final Socket raw = await Socket.connect(
        '127.0.0.1',
        h.pc.port,
        timeout: const Duration(milliseconds: 500),
      );
      raw.listen((_) {}, onError: (_) {}, onDone: () {});
      unawaited(raw.done.catchError((_) {}));
      Timer? pinger;
      try {
        final Future<BrainReply?> first = h.phone.requestBrainAnswer(
          'r17-pc',
          system: 'be helpful',
          history: const <ChatTurn>[(role: 'user', content: 'hold')],
          timeout: const Duration(seconds: 4),
        );
        await brain.started.future;
        final Uint8List secondFrame = await _rawFrame(
          code: h.code,
          from: 'r17-phone',
          to: 'r17-pc',
          type: NexusMessage.brainAsk,
          payload: <String, dynamic>{
            'requestId': 'raw-second',
            'system': 'be helpful',
            'history': <Object?>[],
          },
        );
        // Send only the first half of a valid second ask.
        raw.add(secondFrame.sublist(0, secondFrame.length ~/ 2));
        await raw.flush();
        await Future<void>.delayed(const Duration(milliseconds: 50));

        // The slot is still held while the half frame waits.
        final BrainReply? busy = await h.phone.requestBrainAnswer(
          'r17-pc',
          system: 'be helpful',
          history: const <ChatTurn>[],
          timeout: const Duration(seconds: 4),
        );
        expect(busy, isNotNull);
        expect(busy!.reachable, isFalse);
        expect(brain.calls, 1);

        // Send the rest: it is refused by the busy slot, never run.
        raw.add(secondFrame.sublist(secondFrame.length ~/ 2));
        await raw.flush();

        // Traffic that keeps the connection busy must not reset the clock.
        final Stopwatch watch = Stopwatch()..start();
        int n = 0;
        pinger = Timer.periodic(const Duration(milliseconds: 100), (_) {
          try {
            raw.add(
              FrameDecoder.encodeFrame(
                utf8.encode(
                  jsonEncode(<String, dynamic>{
                    'type': NexusMessage.ping,
                    'from': 'trickle',
                    'id': 'ping-${n++}',
                    'ts': DateTime.now().millisecondsSinceEpoch,
                  }),
                ),
              ),
            );
          } catch (_) {}
        });
        final BrainReply? timedOut = await first;
        expect(timedOut, isNotNull);
        expect(timedOut!.reachable, isFalse);
        expect(brain.calls, 1);
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
        expect(watch.elapsed, greaterThan(const Duration(milliseconds: 500)));

        // The slot is usable right after the timeout.
        h.pc.brain = _FixedBrain();
        final BrainReply? after = await h.phone.requestBrainAnswer(
          'r17-pc',
          system: 'be helpful',
          history: const <ChatTurn>[(role: 'user', content: 'next')],
          timeout: const Duration(seconds: 4),
        );
        expect(after?.text, 'fixed answer');
        print(
          'CASE model timeout: half frame holds/does not free, trickle does '
          'not reset, next ask works',
        );
      } finally {
        pinger?.cancel();
        raw.destroy();
        if (!brain.release.isCompleted) brain.release.complete();
        await h.stop();
      }
    });

    test('second ask from the same peer at the timeout is accepted', () async {
      final _BlockingBrain brain = _BlockingBrain();
      final _FixedBrain fixed = _FixedBrain();
      final _Pair h = await _pair(brain: brain);
      h.pc.brainAskTimeout = const Duration(milliseconds: 600);
      try {
        final Future<BrainReply?> first = h.phone.requestBrainAnswer(
          'r17-pc',
          system: 'be helpful',
          history: const <ChatTurn>[],
          timeout: const Duration(seconds: 4),
        );
        await brain.started.future;
        final Future<BrainReply?> second =
            Future<void>.delayed(const Duration(milliseconds: 650)).then((_) {
              h.pc.brain = fixed;
              return h.phone.requestBrainAnswer(
                'r17-pc',
                system: 'be helpful',
                history: <ChatTurn>[(role: 'user', content: 'after timeout')],
                timeout: const Duration(seconds: 4),
              );
            });
        final List<BrainReply?> answers = await Future.wait(
          <Future<BrainReply?>>[first, second],
        );
        expect(answers[0], isNotNull);
        expect(answers[0]!.reachable, isFalse);
        expect(answers[1]?.text, 'fixed answer');
        expect(fixed.calls, 1);
        print('CASE model timeout: same peer ask at the timeout accepted');
      } finally {
        if (!brain.release.isCompleted) brain.release.complete();
        await h.stop();
      }
    });
  });

  group('2. synchronous caps and routine canonicalization', () {
    test('fast fact burst, exact-limit values, and defaults plus routines caps', () async {
      final _Pair h = await _pair();
      try {
        int defaults = 0;
        final List<String> routines = <String>[];
        h.phone.onDefaultReceived = (_, __, [_ = '']) => defaults++;
        h.phone.onRoutineReceived = routines.add;

        // Exact 320-char fact values are accepted; 321 is refused.
        final String exact = 'exact:${'x' * 314}';
        expect(exact.length, 320);
        await h.pc.broadcastFact(exact);
        await h.pc.broadcastFact('${'y' * 321}');
        await _waitFor(
          () => h.phone.pendingSyncOffers
              .where((o) => o.kind == SyncOfferKind.fact)
              .isNotEmpty,
        );
        expect(
          h.phone.pendingSyncOffers
              .where((o) => o.kind == SyncOfferKind.fact)
              .length,
          1,
        );
        expect(
          h.phone.pendingSyncOffers
              .where((o) => o.kind == SyncOfferKind.fact)
              .single
              .payload
              .length,
          320,
        );
        expect(h.phone.store.agentFacts, isEmpty);

        // A fast burst has no listener draining it; the synchronous cap holds.
        await Future.wait(<Future<void>>[
          for (int i = 0; i < 100; i++)
            h.pc.broadcastFact('burst $i: ${'z' * 300}'),
        ]);
        await _waitFor(
          () =>
              h.phone.pendingSyncOffers
                  .where((o) => o.kind == SyncOfferKind.fact)
                  .length >=
              80,
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
        final List<SyncOffer> factOffers = h.phone.pendingSyncOffers
            .where((o) => o.kind == SyncOfferKind.fact)
            .toList();
        expect(factOffers.length, 80);
        expect(factOffers.every((o) => o.payload.length <= 320), isTrue);
        expect(h.phone.store.agentFacts, isEmpty);

        // Free the queue to test each new kind's own cap under the shared
        // 500-offer ceiling.
        h.phone.store.pendingSyncOffers = const <SyncOffer>[];
        await h.phone.store.save();
        for (int i = 0; i < 520; i++) {
          await h.pc.broadcastDefault('r17 key $i', 'value $i');
        }
        await _waitFor(
          () =>
              h.phone.pendingSyncOffers
                  .where((o) => o.kind == SyncOfferKind.defaultValue)
                  .length >=
              500,
        );
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(
          h.phone.pendingSyncOffers
              .where((o) => o.kind == SyncOfferKind.defaultValue)
              .length,
          500,
        );
        expect(defaults, 0, reason: 'defaults wait for approval');
        h.phone.store.pendingSyncOffers = const <SyncOffer>[];
        await h.phone.store.save();

        for (int i = 0; i < 110; i++) {
          await h.pc.broadcastRoutine(
            jsonEncode(<String, Object?>{
              'id': 'r17-routine-$i',
              'name': 'routine $i',
              'steps': <Object?>[
                <String, Object?>{'action': 'leave'},
                <String, Object?>{'action': 'play_music'},
              ],
            }),
          );
        }
        await _waitFor(
          () =>
              h.phone.pendingSyncOffers
                  .where((o) => o.kind == SyncOfferKind.routine)
                  .length >=
              100,
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(
          h.phone.pendingSyncOffers
              .where((o) => o.kind == SyncOfferKind.routine)
              .length,
          100,
        );
        expect(routines, isEmpty, reason: 'routines wait for approval');
        expect(
          h.phone.pendingSyncOffers.length,
          100,
          reason: 'routines stay bounded',
        );
        print(
          'CASE caps: burst facts 80, exact value 320, defaults 500, '
          'routines 100',
        );
      } finally {
        await h.stop();
      }
    });

    test(
      'routine aliases only reach safe actions; leave has no side effect',
      () {
        Routine? parse(String action, [Map<String, dynamic>? params]) =>
            syncSafeRoutineFromJson(<String, Object?>{
              'id': 'alias-test',
              'name': 'alias routine',
              'steps': <Object?>[
                <String, Object?>{
                  'action': action,
                  if (params != null) 'params': params,
                },
                <String, Object?>{'action': 'leave'},
              ],
            });

        final Map<String, String> safeAliases = <String, String>{
          'open_app': 'app_open',
          'app_open': 'app_open',
          'app.open': 'app_open',
          'OPEN_APP': 'app_open',
          'App_Open': 'app_open',
          'alarm_set': 'alarm_set',
          'set_alarm': 'alarm_set',
          'alarm.set': 'alarm_set',
          'timer_set': 'timer_set',
          'set_timer': 'timer_set',
          'timer.set': 'timer_set',
          'play_music': 'play_music',
          'media.play': 'play_music',
          'music.play': 'play_music',
          'flashlight': 'flashlight',
          'set_flashlight': 'flashlight',
          'device.flashlight': 'flashlight',
          'leave': 'leave',
          'LEAVE': 'leave',
        };
        safeAliases.forEach((String raw, String canonical) {
          final Map<String, dynamic> params = switch (canonical) {
            'alarm_set' => <String, dynamic>{'hour': 7, 'minute': 15},
            'app_open' => <String, dynamic>{'app_name': 'Clock'},
            'timer_set' => <String, dynamic>{'seconds': 60},
            'flashlight' => <String, dynamic>{'state': 'on'},
            _ => <String, dynamic>{},
          };
          final Routine? routine = parse(raw, params);
          expect(
            routine,
            isNotNull,
            reason: '$raw should canonicalize to a safe action',
          );
          expect(
            routine!.steps.first.action,
            canonical,
            reason: '$raw -> $canonical',
          );
        });

        for (final String raw in <String>[
          'pc_action',
          'pc.command',
          'open app',
          'PC_ACTION',
          'pc-action',
          'pc action',
          'file_get',
          'file.get',
          'file_push',
          'file.push',
          'file_delete',
          'file_operation',
          'file_read',
          'shell',
          'run_shell',
          'exec',
          'open_url',
          'open_audio_file',
          'send_sms',
          'comm.message',
          'call_number',
          'comm.call',
          'call',
          'set_wifi',
          'set_bluetooth',
          'set_volume',
          'set_brightness',
          'open_apps_settings',
          'screenshot',
          'navigate_to',
        ]) {
          expect(
            parse(
              raw,
              raw.contains('call') || raw.contains('sms')
                  ? <String, dynamic>{'number': '+15551234567'}
                  : <String, dynamic>{'command': 'rm -rf /'},
            ),
            isNull,
            reason: '$raw must never be a synced routine action',
          );
        }

        // leave keeps only a clean "for" hint; everything else is dropped.
        final Routine? leave = parse('leave', <String, dynamic>{
          'for': 'ski',
          'command': 'rm -rf /',
          'url': 'file:///etc/passwd',
          'shell': true,
          'app_name': 'Settings',
        });
        expect(leave, isNotNull);
        expect(leave!.steps.first.action, 'leave');
        expect(leave.steps.first.params, <String, dynamic>{'for': 'ski'});
        expect(parse('leave', <String, dynamic>{'for': 'x' * 81}), isNull);
        expect(parse('leave', <String, dynamic>{'for': 7}), isNull);

        // open_app drops extra dangerous fields.
        final Routine? app = parse('app.open', <String, dynamic>{
          'app_name': 'Clock',
          'command': 'rm -rf /',
          'package': 'com.android.settings',
        });
        expect(app!.steps.first.params, <String, dynamic>{'app_name': 'Clock'});

        final String home = File('lib/ui/home_tab.dart').readAsStringSync();
        expect(
          RegExp(
            r"case 'leave':\s*return RoutineStepResult\(true, step\.label \?\? 'leave'\);",
          ).hasMatch(home),
          isTrue,
          reason: 'leave must only return a message, never act',
        );
        expect(home.contains('case \'app_open\':'), isTrue);
        print(
          'CASE routines: aliases canonicalize to safe actions; leave and '
          'open_app drop extras; unsafe actions refused',
        );
      },
    );
  });

  group('3. update deadline and range refusal', () {
    test('slow trickle and stall at the total deadline stop on time', () async {
      PcUpdate.debugInstalledBuild = 198;
      PcUpdate.debugFreeBytesOverride = 100 * 1024 * 1024;
      final List<int> apk = List<int>.generate(2048, (int i) => i % 251);
      final Directory folder = Directory.systemTemp.createTempSync(
        'nexus_r17_update_',
      );
      try {
        for (final String mode in <String>['trickle', 'stall']) {
          final _UpdateServer pc = _UpdateServer(mode: mode, apk: apk);
          await pc.start();
          try {
            final PcUpdateInfo info = await pc.manifestFor(apk);
            PcUpdate.debugDownloadTimeout = const Duration(seconds: 5);
            PcUpdate.debugDownloadTotalTimeout = const Duration(
              milliseconds: 500,
            );
            final Stopwatch watch = Stopwatch()..start();
            final PcDownloadResult result = await PcUpdate.download(
              pc.device(),
              info,
              folder: folder,
              freeBytes: () async => 100 * 1024 * 1024,
            );
            expect(result.ok, isFalse, reason: mode);
            expect(result.badDownload, isTrue, reason: mode);
            expect(
              watch.elapsed,
              lessThan(const Duration(seconds: 2)),
              reason: '$mode must stop at the total deadline, not the 5 s idle',
            );
            expect(folder.listSync(), isEmpty, reason: '$mode left files');
          } finally {
            await pc.close();
          }
        }
        print(
          'CASE update deadline: slow trickle and stall stop at the total '
          'limit, not the idle timeout',
        );
      } finally {
        try {
          folder.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('valid-looking 206 and 200 range responses fail closed', () async {
      PcUpdate.debugInstalledBuild = 198;
      PcUpdate.debugFreeBytesOverride = 100 * 1024 * 1024;
      final List<int> apk = List<int>.generate(1024, (int i) => (i * 5) % 251);
      final Directory folder = Directory.systemTemp.createTempSync(
        'nexus_r17_range_',
      );
      try {
        for (final String mode in <String>['range206', 'range200']) {
          final _UpdateServer pc = _UpdateServer(mode: mode, apk: apk);
          await pc.start();
          try {
            final PcUpdateInfo info = await pc.manifestFor(apk);
            final PcDownloadResult result = await PcUpdate.download(
              pc.device(),
              info,
              folder: folder,
              freeBytes: () async => 100 * 1024 * 1024,
            );
            expect(result.ok, isFalse, reason: mode);
            expect(result.badDownload, isTrue, reason: mode);
            expect(folder.listSync(), isEmpty, reason: '$mode left files');
          } finally {
            await pc.close();
          }
        }
        print('CASE update range: 206 and 200 Content-Range responses refused');
      } finally {
        try {
          folder.deleteSync(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('4. pairing latches under clock rollback and same-second pairs', () {
    test('failed pairing stays blocked on rollback; QR replay after latch fails', () async {
      final Directory tmp = await Directory.systemTemp.createTemp(
        'nexus_r17_pair_',
      );
      final NexusStore store = NexusStore(explicitPath: '${tmp.path}/a.json')
        ..port = await _freePort()
        ..pairingEnabled = true;
      final MeshService pc = MeshService(
        identity: DeviceInfo(id: 'r17-pair-pc', name: 'PC', platform: 'linux'),
        store: store,
        clipboard: _FakeClipboard(),
        connectTimeout: const Duration(milliseconds: 300),
      );
      final DateTime base = DateTime(2026, 12, 25, 12);
      pc.debugPairNow = () => base;
      await pc.start();
      try {
        final PairingSession code = pc.beginPairing();
        // Five failed attempts from the loopback source block it for 60 s.
        for (int i = 0; i < 5; i++) {
          final Socket s = await Socket.connect(
            '127.0.0.1',
            pc.port,
            timeout: const Duration(milliseconds: 500),
          );
          await _sendPairFrame(
            s,
            await _pairRequestFrame(
              code: 'WRONG${i}',
              from: 'bad-$i',
              id: 'bad-$i',
            ),
          );
          s.destroy();
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
        // Roll the clock back: the block must still hold, and the old code
        // cannot bypass it.
        pc.debugPairNow = () => base.subtract(const Duration(minutes: 10));
        for (int i = 0; i < 2; i++) {
          final Socket s = await Socket.connect(
            '127.0.0.1',
            pc.port,
            timeout: const Duration(milliseconds: 500),
          );
          await _sendPairFrame(
            s,
            await _pairRequestFrame(
              code: code.code,
              from: 'good-$i',
              id: 'good-$i',
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 150));
          s.destroy();
        }
        expect(pc.pairedDevices, isEmpty, reason: 'failed pairing block stays');

        // Move past the block but inside the code's life: the real code pairs.
        pc.debugPairNow = () => base.add(const Duration(seconds: 120));
        final Socket ok = await Socket.connect(
          '127.0.0.1',
          pc.port,
          timeout: const Duration(milliseconds: 500),
        );
        await _sendPairFrame(
          ok,
          await _pairRequestFrame(
            code: code.code,
            from: 'good-final',
            id: 'gf',
          ),
        );
        await _waitFor(() => pc.pairedDevices.length == 1);
        ok.destroy();
        expect(pc.pairedDevices.single.id, 'good-final');

        // QR: show, receive, deny (latches), roll clock back, replay.
        pc.debugPairNow = () => base;
        final PairingSession qr = pc.beginQrPairing();
        final QrPairingToken token = QrPairingToken.parse(
          qr.qrPayload,
          nowMs: base.millisecondsSinceEpoch,
        )!;
        final Uint8List key = await derivePairingKey(
          MeshService.qrSecretFor(token),
        );
        Map<String, dynamic> qrJson(String from, String id) =>
            <String, dynamic>{
              'type': NexusMessage.pairRequest,
              'from': from,
              'payload': <String, dynamic>{
                'name': 'QR phone',
                'platform': 'android',
                'port': 51820,
                'qrPid': token.pairingId,
                'qrPub': token.publicKey,
                'qrNonce': token.nonce,
                'qrCode': token.code,
                'transferToken': 'qr-token',
                'linkCert': 'b' * 64,
                'updatePublicKey': '',
              },
              'id': id,
              'ts': DateTime.now().millisecondsSinceEpoch,
            };
        Future<String> encQr(String from, String id) =>
            encryptToB64(utf8.encode(jsonEncode(qrJson(from, id))), key);
        final Socket s1 = await Socket.connect(
          '127.0.0.1',
          pc.port,
          timeout: const Duration(milliseconds: 500),
        );
        await _sendPairFrame(s1, await encQr('qr-first', 'qr-1'));
        await _waitFor(() => pc.pendingQrRequests.length == 1);
        await pc.rejectQrPairing(token.pairingId, 'no');
        s1.destroy();
        pc.debugPairNow = () => base.subtract(const Duration(minutes: 3));
        final Socket s2 = await Socket.connect(
          '127.0.0.1',
          pc.port,
          timeout: const Duration(milliseconds: 500),
        );
        await _sendPairFrame(s2, await encQr('qr-replay', 'qr-2'));
        await Future<void>.delayed(const Duration(milliseconds: 250));
        s2.destroy();
        expect(pc.pendingQrRequests, isEmpty);
        expect(
          pc.pairedDevices.map((d) => d.id),
          isNot(contains('qr-replay')),
          reason: 'a denied QR stays dead after clock rollback',
        );
        print(
          'CASE pairing latches: failed pairing block survives rollback; '
          'denied QR replay refused after rollback',
        );
      } finally {
        await pc.stop();
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('three phones pairing at the same second pair only once', () async {
      final Directory tmp = await Directory.systemTemp.createTemp(
        'nexus_r17_race_',
      );
      final NexusStore store = NexusStore(explicitPath: '${tmp.path}/a.json')
        ..port = await _freePort()
        ..pairingEnabled = true;
      final MeshService pc = MeshService(
        identity: DeviceInfo(id: 'r17-race-pc', name: 'PC', platform: 'linux'),
        store: store,
        clipboard: _FakeClipboard(),
        connectTimeout: const Duration(milliseconds: 300),
      );
      await pc.start();
      try {
        final PairingSession code = pc.beginPairing();
        final List<Future<String>> frames = <Future<String>>[
          for (int i = 0; i < 3; i++)
            _pairRequestFrame(
              code: code.code,
              from: 'same-second-$i',
              id: 'same-$i',
            ),
        ];
        final List<String> encs = await Future.wait(frames);
        final List<Socket> sockets = <Socket>[];
        for (int i = 0; i < 3; i++) {
          sockets.add(
            await Socket.connect(
              '127.0.0.1',
              pc.port,
              timeout: const Duration(milliseconds: 500),
            ),
          );
        }
        for (int i = 0; i < 3; i++) {
          await _sendPairFrame(sockets[i], encs[i]);
        }
        await _waitFor(() => pc.pairedDevices.isNotEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 350));
        for (final Socket s in sockets) {
          s.destroy();
        }
        expect(pc.pairedDevices.length, 1);

        // Two QR requests for the same shown QR at the same second: one is
        // staged, the other is dropped; accepting pairs exactly one.
        final PairingSession qr = pc.beginQrPairing();
        final QrPairingToken token = QrPairingToken.parse(
          qr.qrPayload,
          nowMs: DateTime.now().millisecondsSinceEpoch,
        )!;
        final Uint8List key = await derivePairingKey(
          MeshService.qrSecretFor(token),
        );
        Future<String> qrEnc(String from, String id) async {
          final Map<String, dynamic> msg = <String, dynamic>{
            'type': NexusMessage.pairRequest,
            'from': from,
            'payload': <String, dynamic>{
              'name': 'QR $from',
              'platform': 'android',
              'port': 51820,
              'qrPid': token.pairingId,
              'qrPub': token.publicKey,
              'qrNonce': token.nonce,
              'qrCode': token.code,
              'transferToken': 'qr-token',
              'linkCert': 'b' * 64,
              'updatePublicKey': '',
            },
            'id': id,
            'ts': DateTime.now().millisecondsSinceEpoch,
          };
          return encryptToB64(utf8.encode(jsonEncode(msg)), key);
        }

        final List<String> qrEncs = await Future.wait(<Future<String>>[
          qrEnc('qr-a', 'qr-a'),
          qrEnc('qr-b', 'qr-b'),
        ]);
        final List<Socket> qrSockets = <Socket>[];
        for (int i = 0; i < 2; i++) {
          qrSockets.add(
            await Socket.connect(
              '127.0.0.1',
              pc.port,
              timeout: const Duration(milliseconds: 500),
            ),
          );
        }
        for (int i = 0; i < 2; i++) {
          await _sendPairFrame(qrSockets[i], qrEncs[i]);
        }
        await _waitFor(() => pc.pendingQrRequests.length == 1);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(pc.pendingQrRequests.length, 1);
        expect(await pc.acceptQrPairing(token.pairingId), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        for (final Socket s in qrSockets) {
          s.destroy();
        }
        expect(pc.pairedDevices.length, 2);
        expect(pc.pairedDevices.where((d) => d.id.startsWith('qr-')).length, 1);
        print(
          'CASE pairing race: three code attempts pair once; two QR scanners '
          'stage one request and one pair',
        );
      } finally {
        await pc.stop();
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('5. iroh relay reservations', () {
    test('failed upstream bind frees its reservation; retry works', () async {
      final int fixedPort = await _freeUdpPort();
      final int localPort = await _freeUdpPort();
      final IrohUdpRelay relay = IrohUdpRelay(
        fixedPort: fixedPort,
        localPort: localPort,
      );
      int attempts = 0;
      bool allowBind = false;
      relay.debugBindUpstream = () async {
        attempts++;
        if (!allowBind) throw const SocketException('refused for test');
        return RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      };
      final RawDatagramSocket sender = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      try {
        expect(await relay.start(), isTrue);
        for (int i = 0; i < 3; i++) {
          sender.send(<int>[i], InternetAddress.loopbackIPv4, fixedPort);
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
        expect(attempts, 3);
        expect(relay.debugFlowCount, 0);
        expect(relay.debugInFlightCount, 0, reason: 'a failed bind frees slot');
        allowBind = true;
        sender.send(<int>[9], InternetAddress.loopbackIPv4, fixedPort);
        await _waitFor(() => relay.debugFlowCount == 1);
        expect(attempts, 4);
        print('CASE iroh relay: failed bind releases reservation; next opens');
      } finally {
        sender.close();
        await relay.close();
      }
    });

    test(
      'many concurrent opens stop at 256, including flows right at the cap',
      () async {
        final int fixedPort = await _freeUdpPort();
        final int localPort = await _freeUdpPort();
        final IrohUdpRelay relay = IrohUdpRelay(
          fixedPort: fixedPort,
          localPort: localPort,
        );
        await relay.start();
        try {
          // Delay each bind so all 320 opens race before any flow is committed;
          // the synchronous reservation must cap them at exactly 256.
          relay.debugBindUpstream = () async {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            return RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
          };
          await Future.wait(<Future<void>>[
            for (int i = 0; i < 320; i++)
              relay.debugForward(
                Datagram(
                  Uint8List.fromList(<int>[i & 0xff, (i >> 8) & 0xff]),
                  InternetAddress.loopbackIPv4,
                  40000 + i,
                ),
              ),
          ]);
          expect(relay.debugFlowCount, 256);
          expect(relay.debugInFlightCount, 256);
          // Sources past the cap are refused while all 256 remain.
          for (int i = 0; i < 64; i++) {
            await relay.debugForward(
              Datagram(
                Uint8List.fromList(<int>[7, i]),
                InternetAddress.loopbackIPv4,
                41000 + i,
              ),
            );
          }
          expect(relay.debugFlowCount, 256);
          // Duplicate packets from a source already at the cap do not add one.
          await relay.debugForward(
            Datagram(
              Uint8List.fromList(<int>[1, 2, 3]),
              InternetAddress.loopbackIPv4,
              40000,
            ),
          );
          print('CASE iroh relay: 320 concurrent opens stay at 256');
        } finally {
          await relay.close();
        }
      },
    );
  });

  group('6. owner approval for peer facts, reminders and routines', () {
    test('peer shares wait for approval; past-due reminder never arrives or fires', () async {
      final _Pair h = await _pair();
      final ReminderEngine engine = ReminderEngine();
      final List<Reminder> fired = <Reminder>[];
      engine.onFired = fired.add;
      try {
        h.phone.onReminderReceived = engine.adopt;

        // A past-due reminder is refused before it can even become an offer.
        await h.pc.broadcastReminder(
          jsonEncode(<String, Object?>{
            'id': 'past',
            'text': 'old reminder',
            'dueAt': '2020-01-01T10:00:00.000',
          }),
        );
        await Future<void>.delayed(const Duration(milliseconds: 250));
        expect(h.phone.pendingSyncOffers, isEmpty);
        expect(engine.reminders, isEmpty);
        expect(fired, isEmpty);

        // A future reminder waits as an offer; nothing fires or appears yet.
        await h.pc.broadcastReminder(
          jsonEncode(<String, Object?>{
            'id': 'future',
            'text': 'take out the trash',
            'dueAt': '2030-09-05T20:00:00.000',
          }),
        );
        await _waitFor(
          () => h.phone.pendingSyncOffers
              .where((o) => o.kind == SyncOfferKind.reminder)
              .isNotEmpty,
        );
        expect(engine.reminders, isEmpty);
        expect(fired, isEmpty);
        final SyncOffer offer = h.phone.pendingSyncOffers
            .where((o) => o.kind == SyncOfferKind.reminder)
            .single;
        expect(offer.preview, contains('take out the trash'));
        expect(
          offer.preview,
          matches(RegExp(r'^\d{4}-\d{2}-\d{2} \d{2}:\d{2} — ')),
        );
        expect(await h.phone.approveSyncOffer(offer.id), isTrue);
        await _waitFor(() => engine.reminders.length == 1);
        expect(engine.reminders.single.text, 'take out the trash');
        expect(fired, isEmpty);
        expect(h.phone.pendingSyncOffers, isEmpty);

        // A reminder that passes its due time while waiting for approval is
        // not adopted when the owner taps Add.
        await h.pc.broadcastReminder(
          jsonEncode(<String, Object?>{
            'id': 'stale',
            'text': 'stale reminder',
            'dueAt': '2027-01-02T10:00:00.000',
          }),
        );
        await _waitFor(
          () =>
              h.phone.pendingSyncOffers
                  .where((o) => o.kind == SyncOfferKind.reminder)
                  .length ==
              1,
        );
        final SyncOffer stale = h.phone.pendingSyncOffers.single;
        Reminders.nowOverride = () => DateTime(2027, 6, 1);
        await h.phone.approveSyncOffer(stale.id);
        expect(engine.reminders.length, 1, reason: 'stale reminder not added');
        expect(fired, isEmpty);

        // A fact from the PC does not enter the store until the owner says yes,
        // and Not now drops it without adopting.
        await h.pc.broadcastFact('the sky is blue');
        await _waitFor(
          () => h.phone.pendingSyncOffers
              .where((o) => o.kind == SyncOfferKind.fact)
              .isNotEmpty,
        );
        expect(h.phone.store.agentFacts, isEmpty);
        final SyncOffer fact = h.phone.pendingSyncOffers.firstWhere(
          (o) => o.kind == SyncOfferKind.fact,
        );
        expect(fact.preview, 'the sky is blue');
        expect(await h.phone.dismissSyncOffer(fact.id), isTrue);
        expect(h.phone.store.agentFacts, isEmpty);
        expect(h.phone.pendingSyncOffers, isEmpty);

        // A routine from the PC waits, is sanitized, and only runs as safe
        // actions after approval.
        final List<String> adoptedRoutines = <String>[];
        h.phone.onRoutineReceived = adoptedRoutines.add;
        await h.pc.broadcastRoutine(
          jsonEncode(<String, Object?>{
            'id': 'peer-routine',
            'name': 'peer routine',
            'steps': <Object?>[
              <String, Object?>{
                'action': 'open_app',
                'params': <String, Object?>{
                  'app_name': 'Clock',
                  'command': 'rm -rf /',
                },
              },
              <String, Object?>{'action': 'leave'},
            ],
          }),
        );
        await _waitFor(
          () => h.phone.pendingSyncOffers
              .where((o) => o.kind == SyncOfferKind.routine)
              .isNotEmpty,
        );
        expect(adoptedRoutines, isEmpty);
        final SyncOffer routine = h.phone.pendingSyncOffers.single;
        expect(routine.preview, contains('peer routine'));
        expect(routine.preview, contains('2 steps'));
        expect(routine.preview, contains('app_open'));
        expect(routine.preview, contains('leave'));
        expect(routine.preview, isNot(contains('open_app')));
        expect(await h.phone.approveSyncOffer(routine.id), isTrue);
        expect(adoptedRoutines, hasLength(1));
        final Routine? parsed = Routine.fromJsonLine(adoptedRoutines.single);
        expect(parsed, isNotNull);
        expect(parsed!.steps.first.action, 'app_open');
        expect(parsed.steps.first.params.keys, <String>['app_name']);
        print(
          'CASE approval: peer fact/reminder/routine wait, past-due refused, '
          'dismiss leaves store empty',
        );
      } finally {
        engine.stop();
        await h.stop();
      }
    });

    testWidgets('one card shows what arrived and Add adopts with one tap', (
      tester,
    ) async {
      final Directory tmp = Directory.systemTemp.createTempSync(
        'nexus_r17_ui_',
      );
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });
      final NexusStore store = NexusStore(explicitPath: '${tmp.path}/s.json');
      store.upsertPaired(<String, dynamic>{
        'id': 'pc',
        'name': 'PC',
        'platform': 'linux',
        'address': '127.0.0.1',
        'addresses': <String>['127.0.0.1'],
        'port': 51820,
      });
      final MeshService mesh = MeshService(
        identity: DeviceInfo(id: 'r17-ui', name: 'Phone', platform: 'android'),
        store: store,
        clipboard: _FakeClipboard(),
      );
      store.pendingSyncOffers = <SyncOffer>[
        const SyncOffer(
          id: 'offer-fact',
          kind: SyncOfferKind.fact,
          peerId: 'pc',
          peerName: 'PC',
          payload: 'the sky is blue',
          createdAtMs: 1,
        ),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SyncApprovalCard(mesh: mesh)),
        ),
      );
      expect(
        find.byKey(const ValueKey<String>('sync-approval-card')),
        findsOneWidget,
      );
      expect(find.text('Fact from PC'), findsOneWidget);
      expect(find.text('the sky is blue'), findsOneWidget);
      expect(find.text('Not now'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('sync-approval-add')));
      await tester.pump();
      for (
        int i = 0;
        i < 20 &&
            find
                .byKey(const ValueKey<String>('sync-approval-card'))
                .evaluate()
                .isNotEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(
        [for (final MemoryFact f in store.agentFacts) f.text],
        <String>['the sky is blue'],
      );
      expect(store.pendingSyncOffers, isEmpty);
      expect(
        find.byKey(const ValueKey<String>('sync-approval-card')),
        findsNothing,
      );

      // A second offer shows again; Not now drops it without adopting.
      store.pendingSyncOffers = <SyncOffer>[
        const SyncOffer(
          id: 'offer-routine',
          kind: SyncOfferKind.routine,
          peerId: 'pc',
          peerName: 'PC',
          payload: '{"id":"peer","name":"peer routine","steps":[{"action":"leave"},{"action":"play_music"}]}',
          createdAtMs: 2,
        ),
      ];
      final MeshService mesh2 = MeshService(
        identity: DeviceInfo(id: 'r17-ui2', name: 'Phone', platform: 'android'),
        store: store,
        clipboard: _FakeClipboard(),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SyncApprovalCard(mesh: mesh2)),
        ),
      );
      expect(find.text('Routine from PC'), findsOneWidget);
      expect(find.textContaining('peer routine'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey<String>('sync-approval-dismiss')),
      );
      await tester.pump();
      for (
        int i = 0;
        i < 20 &&
            find
                .byKey(const ValueKey<String>('sync-approval-card'))
                .evaluate()
                .isNotEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(store.pendingSyncOffers, isEmpty);
      expect(store.agentRoutines, isEmpty);
      // Let QueryLog's flush timer finish before the widget test ends.
      await tester.pump(const Duration(seconds: 4));
      print('CASE approval UI: one card, Add adopts once, Not now drops');
    });
  });
}
