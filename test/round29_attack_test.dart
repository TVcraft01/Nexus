// Round-twenty-nine attacks on file list/get request-id rules.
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

Future<Map<String, dynamic>?> _nextType(
  _Wire wire,
  String req,
  String type, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    final left = end.difference(DateTime.now());
    final msg = await wire.next(timeout: left);
    if (msg == null) return null;
    if (msg['payload']?['req'] == req && msg['type'] == type) return msg;
  }
  return null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SecureSecrets.setStoreForTesting(MemorySecretStore()));

  test('file list/get request ids: empty, overlong, hidden, duplicate, gone, reuse', () async {
    final Directory served = await Directory.systemTemp.createTemp('nexus_r29_srv');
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
    final wireA = await _wire(port, code, 'r28-pc', 'r28-phone');
    final wireB = await _wire(port, code, 'r28-pc', 'r28-phone');
    addTearDown(wireA.destroy);
    addTearDown(wireB.destroy);

    // Empty and over-long ids get no reply on either list or get, and the
    // connection stays usable.
    for (final bad in ['', 'x' * 129, 'z' * 500]) {
      await wireA.send(NexusMessage.fileList, {'req': bad, 'path': ''});
      await wireA.send(NexusMessage.fileGet, {'req': bad, 'path': 'hello.txt'});
    }
    expect(await wireA.next(timeout: const Duration(milliseconds: 300)), isNull);
    await wireA.send(NexusMessage.fileList, {'req': 'ok-list', 'path': ''});
    final okList = await _nextWithReq(wireA, 'ok-list');
    expect(okList?['type'], 'file.list.result');
    expect(okList?['payload']?['entries'], isA<List>());
    await wireA.send(NexusMessage.fileGet, {'req': 'ok-get', 'path': 'hello.txt'});
    final okGet = await _nextType(wireA, 'ok-get', 'file.chunk');
    expect(okGet?['payload']?['data'], base64.encode(utf8.encode('hello')));

    // Hidden characters in list and get ids are matched exactly and do not
    // break the frame or the next request.
    const hidden = 'a\u0000b\n\r\t\u007f';
    await wireA.send(NexusMessage.fileList, {'req': hidden, 'path': ''});
    expect((await _nextWithReq(wireA, hidden))?['type'], 'file.list.result');
    await wireA.send(NexusMessage.fileGet, {'req': hidden, 'path': 'hello.txt'});
    expect(await _nextType(wireA, hidden, 'file.chunk'), isNotNull);

    // Duplicate ids sent at once from one peer still get answers, and do not
    // wedge either socket or a later normal request.
    await wireA.send(NexusMessage.fileList, {'req': 'dup', 'path': ''});
    await wireB.send(NexusMessage.fileList, {'req': 'dup', 'path': ''});
    expect((await _nextWithReq(wireA, 'dup'))?['type'], 'file.list.result');
    expect((await _nextWithReq(wireB, 'dup'))?['type'], 'file.list.result');
    await wireB.send(NexusMessage.fileGet, {'req': 'after-dup', 'path': 'hello.txt'});
    expect(await _nextType(wireB, 'after-dup', 'file.chunk'), isNotNull);

    // A request whose socket is gone before its reply is produced must not
    // hold the id: a new socket reusing the id gets its own reply.
    final gone = await _wire(port, code, 'r28-pc', 'r28-phone');
    await gone.send(NexusMessage.fileGet, {'req': 'gone-id', 'path': 'hello.txt'});
    gone.destroy();
    await Future<void>.delayed(const Duration(milliseconds: 120));
    final fresh = await _wire(port, code, 'r28-pc', 'r28-phone');
    addTearDown(fresh.destroy);
    await fresh.send(NexusMessage.fileGet, {'req': 'gone-id', 'path': 'hello.txt'});
    final reused = await _nextType(fresh, 'gone-id', 'file.chunk');
    expect(reused?['payload']?['data'], base64.encode(utf8.encode('hello')));
    await fresh.send(NexusMessage.fileList, {'req': 'still-ok', 'path': ''});
    expect((await _nextWithReq(fresh, 'still-ok'))?['type'], 'file.list.result');
  }, timeout: const Timeout(Duration(seconds: 90)));
}
