// Round-twenty-eight attacks on reply socket matching, network-change route
// drops, discovered-id rejection and push transfer caps/partial files.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/crypto.dart';
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/protocol.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/core/pair_scope.dart';

class _FakeClipboard implements ClipboardBackend {
  @override
  Future<String?> readText() async => null;
  @override
  Future<void> writeText(String text) async {}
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

Future<bool> _waitFor(bool Function() test, Duration timeout) async {
  final DateTime end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    if (test()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 60));
  }
  return test();
}

MeshService _mesh(NexusStore store, String id, {String? fileRoot}) =>
    MeshService(
      identity: DeviceInfo(id: id, name: 'R28', platform: 'linux'),
      store: store,
      clipboard: _FakeClipboard(),
      fileRoot: fileRoot,
      onlineWindow: const Duration(seconds: 3),
      visibleWindow: const Duration(seconds: 3),
      heartbeatInterval: const Duration(seconds: 1),
      connectTimeout: const Duration(milliseconds: 300),
    );

class _Pair {
  _Pair(this.a, this.b, this.tmp, this.code);
  final MeshService a;
  final MeshService b;
  final Directory tmp;
  final String code;

  Future<void> stop() async {
    await a.stop();
    await b.stop();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  }
}

Future<_Pair> _pair({
  String aId = 'r28-pc',
  String bId = 'r28-phone',
  String? rootA,
  String? rootB,
}) async {
  final Directory tmp = await Directory.systemTemp.createTemp('nexus_r28');
  final NexusStore sa = NexusStore(explicitPath: '${tmp.path}/a.json');
  final NexusStore sb = NexusStore(explicitPath: '${tmp.path}/b.json');
  await sa.load();
  await sb.load();
  sa.port = await _freePort();
  sb.port = await _freePort();
  sa.pairingEnabled = true;
  sb.pairingEnabled = true;
  sa.fileShare = true;
  sb.fileShare = true;
  await sa.save();
  await sb.save();
  final MeshService a = _mesh(sa, aId, fileRoot: rootA);
  final MeshService b = _mesh(sb, bId, fileRoot: rootB);
  await a.start();
  await b.start();
  final PairingSession session = a.beginPairing();
  final PairResult result = await b.pairWith(
    address: '127.0.0.1',
    port: a.port,
    code: session.code,
  );
  expect(result.ok, isTrue, reason: result.error);
  await a.setDeviceScopes(bId, <PairScope>{PairScope.files}, freshYes: true);
  await b.setDeviceScopes(aId, <PairScope>{PairScope.files}, freshYes: true);
  return _Pair(a, b, tmp, session.code.trim().toUpperCase());
}

class _Wire {
  _Wire(this.socket, this.key, this.from, this.to) {
    socket.listen(
      (chunk) {
        _decoder.add(chunk);
        final frames = _decoder.takeFrames();
        if (frames == null) return;
        for (final raw in frames) {
          unawaited(_onFrame(raw));
        }
      },
      onError: (_) {},
      onDone: () {},
    );
  }

  final Socket socket;
  final Uint8List key;
  final String from;
  final String to;
  final FrameDecoder _decoder = FrameDecoder();
  final Queue<Map<String, dynamic>> _queue = Queue<Map<String, dynamic>>();
  Completer<Map<String, dynamic>?>? _waiter;

  Future<void> _onFrame(List<int> raw) async {
    try {
      final outer = jsonDecode(utf8.decode(raw));
      if (outer is! Map<String, dynamic>) return;
      final enc = outer['enc'];
      if (enc is! String) return;
      final clear = await decryptFromB64(enc, key);
      final msg = jsonDecode(utf8.decode(clear));
      if (msg is! Map<String, dynamic>) return;
      final waiter = _waiter;
      if (waiter != null && !waiter.isCompleted) {
        _waiter = null;
        waiter.complete(msg);
      } else {
        _queue.add(msg);
      }
    } catch (_) {}
  }

  Future<Map<String, dynamic>?> next({Duration timeout = const Duration(seconds: 3)}) async {
    if (_queue.isNotEmpty) return _queue.removeFirst();
    final completer = Completer<Map<String, dynamic>?>();
    _waiter = completer;
    try {
      return await completer.future.timeout(timeout);
    } on TimeoutException {
      if (identical(_waiter, completer)) _waiter = null;
      return null;
    }
  }

  Future<void> send(String type, Map<String, dynamic> payload) async {
    final msg = NexusMessage(
      type: type,
      from: from,
      to: to,
      payload: payload,
      id: 'w-${DateTime.now().microsecondsSinceEpoch}-${payload.hashCode}',
      ts: DateTime.now().millisecondsSinceEpoch,
    );
    final enc = await encryptToB64(utf8.encode(jsonEncode(msg.toJson())), key);
    socket.add(FrameDecoder.encodeFrame(utf8.encode(jsonEncode({'enc': enc}))));
    await socket.flush();
  }

  void destroy() => socket.destroy();
}

Future<_Wire> _wire(int port, String code, String from, String to) async {
  final key = await deriveSessionKey(
    pairingSecret: code,
    myId: from,
    peerId: to,
  );
  final socket = await Socket.connect(
    '127.0.0.1',
    port,
    timeout: const Duration(seconds: 2),
  );
  return _Wire(socket, key, from, to);
}

Future<Map<String, dynamic>?> _nextWithReq(
  _Wire wire,
  String req, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    final left = end.difference(DateTime.now());
    final msg = await wire.next(timeout: left);
    if (msg == null) return null;
    if (msg['payload']?['req'] == req) return msg;
  }
  return null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SecureSecrets.setStoreForTesting(MemorySecretStore()));

  test('reply matching: two sockets, reused id, closed socket, hidden chars, overlong, flood', () async {
    final Directory served = await Directory.systemTemp.createTemp('nexus_r28_srv');
    File('${served.path}/hello.txt').writeAsStringSync('hello');
    final h = await _pair(rootB: served.path);
    final code = h.code;
    final port = h.b.port;
    addTearDown(() async {
      await h.stop();
      try {
        await served.delete(recursive: true);
      } catch (_) {}
    });

    // 1. Two sockets in flight with different request ids each get their own
    // reply on the requesting socket.
    final wireA = await _wire(port, code, 'r28-pc', 'r28-phone');
    final wireB = await _wire(port, code, 'r28-pc', 'r28-phone');
    addTearDown(wireA.destroy);
    addTearDown(wireB.destroy);
    await wireA.send(NexusMessage.fileList, {'req': 'req-A', 'path': ''});
    await wireB.send(NexusMessage.fileList, {'req': 'req-B', 'path': ''});
    final replyA = await wireA.next();
    final replyB = await wireB.next();
    expect(replyA?['payload']?['req'], 'req-A');
    expect(replyB?['payload']?['req'], 'req-B');

    // 2. Reusing the same request id on another socket still reaches the new
    // socket (and does not break the older one).
    await wireA.send(NexusMessage.fileList, {'req': 'same', 'path': ''});
    expect((await wireA.next())?['payload']?['req'], 'same');
    await wireB.send(NexusMessage.fileList, {'req': 'same', 'path': ''});
    expect((await wireB.next())?['payload']?['req'], 'same');

    // 3. A request whose socket is closed immediately must not wedge replies.
    final gone = await _wire(port, code, 'r28-pc', 'r28-phone');
    await gone.send(NexusMessage.fileList, {'req': 'closed', 'path': ''});
    gone.destroy();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await wireA.send(NexusMessage.fileList, {'req': 'after-close', 'path': ''});
    expect((await _nextWithReq(wireA, 'after-close'))?['payload']?['req'], 'after-close');

    // 4. Hidden characters in request ids are matched exactly.
    const hidden = 'a\u0000b\n\r\t';
    await wireA.send(NexusMessage.fileList, {'req': hidden, 'path': ''});
    expect((await _nextWithReq(wireA, hidden))?['payload']?['req'], hidden);

    // 5. An over-long request id is refused (no reply), and the connection is
    // still usable for a normal request afterwards.
    await wireA.send(NexusMessage.fileList, {'req': 'x' * 129, 'path': ''});
    expect(await wireA.next(timeout: const Duration(milliseconds: 300)), isNull);
    await wireA.send(NexusMessage.fileList, {'req': 'normal-after-long', 'path': ''});
    expect((await _nextWithReq(wireA, 'normal-after-long'))?['payload']?['req'], 'normal-after-long');

    // 6. A flood of request ids stays bounded and cannot displace another
    // socket's live request mapping.
    for (int i = 0; i < 90; i++) {
      await wireA.send(NexusMessage.fileList, {'req': 'f$i', 'path': ''});
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await wireB.send(NexusMessage.fileList, {'req': 'after-flood', 'path': ''});
    Map<String, dynamic>? after;
    for (int i = 0; i < 120; i++) {
      final m = await wireB.next(timeout: const Duration(seconds: 2));
      if (m == null) break;
      if (m['payload']?['req'] == 'after-flood') {
        after = m;
        break;
      }
    }
    expect(after, isNotNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('duplicate request ids from two peers stay separate', () async {
    final Directory tmp = await Directory.systemTemp.createTemp('nexus_r28_dup');
    final NexusStore phoneStore = NexusStore(explicitPath: '${tmp.path}/phone.json');
    final NexusStore aStore = NexusStore(explicitPath: '${tmp.path}/a.json');
    final NexusStore bStore = NexusStore(explicitPath: '${tmp.path}/b.json');
    await phoneStore.load();
    await aStore.load();
    await bStore.load();
    phoneStore.port = await _freePort();
    aStore.port = await _freePort();
    bStore.port = await _freePort();
    for (final s in [phoneStore, aStore, bStore]) {
      s.pairingEnabled = true;
      s.fileShare = true;
      await s.save();
    }
    final Directory served = Directory('${tmp.path}/served')..createSync();
    File('${served.path}/a.txt').writeAsStringSync('a');
    final MeshService phone = _mesh(phoneStore, 'r28-phone2', fileRoot: served.path);
    final MeshService a = _mesh(aStore, 'r28-a');
    final MeshService b = _mesh(bStore, 'r28-b');
    await phone.start();
    await a.start();
    await b.start();
    addTearDown(() async {
      await phone.stop();
      await a.stop();
      await b.stop();
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
    final s1 = phone.beginPairing();
    final r1 = await a.pairWith(address: '127.0.0.1', port: phone.port, code: s1.code);
    expect(r1.ok, isTrue, reason: r1.error);
    final s2 = phone.beginPairing();
    final r2 = await b.pairWith(address: '127.0.0.1', port: phone.port, code: s2.code);
    expect(r2.ok, isTrue, reason: r2.error);
    await phone.setDeviceScopes('r28-a', <PairScope>{PairScope.files}, freshYes: true);
    await phone.setDeviceScopes('r28-b', <PairScope>{PairScope.files}, freshYes: true);

    final wa = await _wire(phone.port, s1.code.trim().toUpperCase(), 'r28-a', 'r28-phone2');
    final wb = await _wire(phone.port, s2.code.trim().toUpperCase(), 'r28-b', 'r28-phone2');
    addTearDown(wa.destroy);
    addTearDown(wb.destroy);
    await wa.send(NexusMessage.fileList, {'req': 'dup', 'path': ''});
    await wb.send(NexusMessage.fileList, {'req': 'dup', 'path': ''});
    final ra = await wa.next();
    final rb = await wb.next();
    expect(ra?['payload']?['req'], 'dup');
    expect(rb?['payload']?['req'], 'dup');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('network change drops cached outbound sockets and fast flips stay alive', () async {
    final Directory dir = await Directory.systemTemp.createTemp('nexus_r28_net');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final ServerSocket silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final List<Socket> held = <Socket>[];
    silent.listen(held.add);
    addTearDown(() async {
      for (final s in held) {
        s.destroy();
      }
      await silent.close();
    });
    final NexusStore store = NexusStore(explicitPath: '${dir.path}/s.json');
    await store.load();
    store.port = await _freePort();
    store.pairingEnabled = true;
    store.upsertPaired(<String, dynamic>{
      'id': 'silent-peer',
      'name': 'Silent PC',
      'platform': 'linux',
      'address': '127.0.0.1',
      'addresses': <String>['127.0.0.1'],
      'port': silent.port,
      'pairingSecret': 'shared-secret',
    });
    await SecureSecrets.setPeerPairingSecret('silent-peer', 'shared-secret');
    await store.save();
    final MeshService mesh = _mesh(store, 'r28-phone3');
    await mesh.start();
    addTearDown(mesh.stop);
    expect(await _waitFor(() => held.isNotEmpty, const Duration(seconds: 4)), isTrue);

    // A network change must drop the cached route even before the supervisor
    // has marked the link down, so the retry opens a fresh connection.
    await mesh.supervisor!.onNetworkChanged(available: true);
    expect(
      await _waitFor(() => held.length >= 2, const Duration(seconds: 5)),
      isTrue,
      reason: 'network change must redial a fresh socket, not reuse the cached one',
    );

    // Fast loss/return flips must not throw or stop the supervisor.
    for (int i = 0; i < 8; i++) {
      await mesh.supervisor!.onNetworkChanged(available: false);
      await mesh.supervisor!.onNetworkChanged(available: true);
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(mesh.supervisor!.running, isTrue);
    expect(mesh.supervisor!.links.single.id, 'silent-peer');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('restarting the server clears old reply sockets and new requests work', () async {
    final Directory served = await Directory.systemTemp.createTemp('nexus_r28_re');
    File('${served.path}/one.txt').writeAsStringSync('one');
    final h = await _pair(rootB: served.path);
    final code = h.code;
    addTearDown(() async {
      await h.stop();
      try {
        await served.delete(recursive: true);
      } catch (_) {}
    });
    final oldWire = await _wire(h.b.port, code, 'r28-pc', 'r28-phone');
    addTearDown(oldWire.destroy);
    await oldWire.send(NexusMessage.fileList, {'req': 'before-restart', 'path': ''});
    expect((await oldWire.next())?['payload']?['req'], 'before-restart');
    await h.b.stop();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await h.b.start();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final fresh = await _wire(h.b.port, code, 'r28-pc', 'r28-phone');
    addTearDown(fresh.destroy);
    await fresh.send(NexusMessage.fileList, {'req': 'after-restart', 'path': ''});
    expect((await fresh.next())?['payload']?['req'], 'after-restart');
  }, timeout: const Timeout(Duration(seconds: 60)));
}
