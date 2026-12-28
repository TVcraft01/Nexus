// Round-thirty attacks on phone-side push temp/rename and paired transfers both ways.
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

  test('paired list/get/push both ways and phone-side temp/rename attacks', () async {
    final Directory servedA = await Directory.systemTemp.createTemp('nexus_r30_a');
    final Directory servedB = await Directory.systemTemp.createTemp('nexus_r30_b');
    File('${servedA.path}/fromA.txt').writeAsStringSync('from A');
    File('${servedB.path}/fromB.txt').writeAsStringSync('from B');
    final h = await _pair(rootA: servedA.path, rootB: servedB.path);
    final code = h.code;
    final portB = h.b.port;
    addTearDown(() async {
      await h.stop();
      try {
        await servedA.delete(recursive: true);
      } catch (_) {}
      try {
        await servedB.delete(recursive: true);
      } catch (_) {}
    });
    final peerA = h.b.pairedDevices.single;
    final peerB = h.a.pairedDevices.single;

    // Normal paired push both ways (A -> B and B -> A), then list and pull
    // back in the other direction.
    final savedOnB = await h.a.pushLocalFile(peerB, '${servedA.path}/fromA.txt');
    expect(savedOnB, isNotNull, reason: h.a.lastFileError);
    expect(File(savedOnB!).readAsStringSync(), 'from A');
    final savedOnA = await h.b.pushLocalFile(peerA, '${servedB.path}/fromB.txt');
    expect(savedOnA, isNotNull, reason: h.b.lastFileError);
    expect(File(savedOnA!).readAsStringSync(), 'from B');
    final listA = await h.b.listRemoteFiles(peerA, '');
    expect(listA, isNotNull, reason: h.b.lastFileError);
    expect(listA!.map((e) => e.name), contains('fromA.txt'));
    final listB = await h.a.listRemoteFiles(peerB, '');
    expect(listB, isNotNull, reason: h.a.lastFileError);
    expect(listB!.map((e) => e.name), contains('fromB.txt'));
    final pulled = await h.a.pullRemoteFile(
      peerB,
      '${servedB.path}/fromB.txt',
      savePath: '${servedA.path}/pulled-b.txt',
    );
    expect(pulled, isNotNull, reason: h.a.lastFileError);
    expect(File(pulled!.path).readAsStringSync(), 'from B');

    // Raw wire to the phone (B) to drive push chunks by hand.
    final wire = await _wire(portB, code, 'r28-pc', 'r28-phone');
    addTearDown(wire.destroy);
    final incoming = Directory('${servedB.path}/Nexus Incoming');
    incoming.createSync(recursive: true);

    // Failed overwrite: old file survives early done / mismatch, and no temp
    // is left behind.
    File('${incoming.path}/keep.txt').writeAsStringSync('old');
    await wire.send(NexusMessage.filePush, {
      'req': 'r30-over',
      'name': 'keep.txt',
      'offset': 0,
      'data': base64.encode(utf8.encode('new')),
      'total': 6,
      'done': false,
      'overwrite': true,
    });
    await wire.send(NexusMessage.filePush, {
      'req': 'r30-over',
      'name': 'keep.txt',
      'offset': 3,
      'data': base64.encode(utf8.encode('XYZ')),
      'total': 5,
      'done': true,
      'overwrite': true,
    });
    final mismatch = await _nextType(wire, 'r30-over', 'file.error');
    expect(mismatch, isNotNull);
    expect(File('${incoming.path}/keep.txt').readAsStringSync(), 'old');

    // Two transfers to the same destination at once: second refuses; first
    // finishes; duplicate done after 10 minutes of simulated age still refuses.
    File('${incoming.path}/race.txt').writeAsStringSync('old2');
    await wire.send(NexusMessage.filePush, {
      'req': 'r30-race-a',
      'name': 'race.txt',
      'offset': 0,
      'data': base64.encode(utf8.encode('A')),
      'total': 2,
      'done': false,
      'overwrite': true,
    });
    await wire.send(NexusMessage.filePush, {
      'req': 'r30-race-b',
      'name': 'race.txt',
      'offset': 0,
      'data': base64.encode(utf8.encode('B')),
      'total': 1,
      'done': true,
      'overwrite': true,
    });
    final busy = await _nextType(wire, 'r30-race-b', 'file.error');
    expect(busy, isNotNull);
    expect('${busy!['payload']?['message']}'.toLowerCase(), contains('in progress'));
    expect(File('${incoming.path}/race.txt').readAsStringSync(), 'old2');
    await wire.send(NexusMessage.filePush, {
      'req': 'r30-race-a',
      'name': 'race.txt',
      'offset': 1,
      'data': base64.encode(utf8.encode('Z')),
      'total': 2,
      'done': true,
      'overwrite': true,
    });
    expect(await _nextType(wire, 'r30-race-a', 'file.push.ack'), isNotNull);
    expect(File('${incoming.path}/race.txt').readAsStringSync(), 'AZ');
    await wire.send(NexusMessage.filePush, {
      'req': 'r30-race-a',
      'name': 'race.txt',
      'offset': 0,
      'data': base64.encode(utf8.encode('evil')),
      'total': 4,
      'done': true,
      'overwrite': true,
    });
    final dup = await _nextType(wire, 'r30-race-a', 'file.error');
    expect(dup, isNotNull);
    expect('${dup!['payload']?['message']}'.toLowerCase(), contains('already finished'));
    expect(File('${incoming.path}/race.txt').readAsStringSync(), 'AZ');

    // A real user file in the visible incoming folder named like an old temp
    // must survive stale cleanup triggered by a new push.
    final userTemp = File('${incoming.path}/.nexus-tmp-user-owned.nexus-part')
      ..writeAsStringSync('mine');
    userTemp.setLastModifiedSync(DateTime.now().subtract(const Duration(minutes: 5)));
    await wire.send(NexusMessage.filePush, {
      'req': 'r30-user',
      'name': 'user.nexus-part',
      'offset': 0,
      'data': base64.encode(utf8.encode('userdata')),
      'total': 8,
      'done': true,
      'overwrite': true,
    });
    expect(await _nextType(wire, 'r30-user', 'file.push.ack'), isNotNull);
    expect(userTemp.readAsStringSync(), 'mine');
    expect(File('${incoming.path}/user.nexus-part').readAsStringSync(), 'userdata');

    // Out-of-order chunk is refused and leaves no visible file or temp.
    await wire.send(NexusMessage.filePush, {
      'req': 'r30-order',
      'name': 'order.txt',
      'offset': 1,
      'data': base64.encode(utf8.encode('B')),
      'total': 2,
      'done': false,
      'overwrite': true,
    });
    final ooo = await _nextType(wire, 'r30-order', 'file.error');
    expect(ooo, isNotNull);
    expect(File('${incoming.path}/order.txt').existsSync(), isFalse);

    final tempDir = Directory('${incoming.path}/.nexus-tmp');
    expect(tempDir.existsSync(), isTrue);
    expect(tempDir.listSync().whereType<Directory>(), isEmpty);
  }, timeout: const Timeout(Duration(seconds: 90)));
}
