// Round-thirty-three attacks on pairing/identity, file edges, clock skew and soak.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/crypto.dart';
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/link_tls.dart';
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


Future<Map<String, dynamic>?> _sendPairReq({
  required int port,
  required String code,
  required String from,
  required String linkCert,
  required String name,
  String? id,
}) async {
  final key = await derivePairingKey(code.trim().toUpperCase());
  final msg = NexusMessage(
    type: NexusMessage.pairRequest,
    from: from,
    payload: {
      'name': name,
      'platform': 'android',
      'port': 51820,
      'transferToken': 'tok-$from',
      'linkCert': linkCert,
      'updatePublicKey': '',
    },
    id: id ?? 'pair-${DateTime.now().microsecondsSinceEpoch}',
    ts: DateTime.now().millisecondsSinceEpoch,
  );
  final enc = await encryptToB64(utf8.encode(jsonEncode(msg.toJson())), key);
  final socket = await Socket.connect(
    '127.0.0.1',
    port,
    timeout: const Duration(seconds: 2),
  );
  final completer = Completer<Map<String, dynamic>?>();
  final decoder = FrameDecoder();
  socket.listen((chunk) async {
    decoder.add(chunk);
    final frames = decoder.takeFrames();
    if (frames == null) return;
    for (final frame in frames) {
      try {
        final outer = jsonDecode(utf8.decode(frame));
        if (outer is! Map<String, dynamic> || outer['enc'] is! String) continue;
        final clear = await decryptFromB64(outer['enc'] as String, key);
        final reply = jsonDecode(utf8.decode(clear));
        if (reply is Map<String, dynamic> && !completer.isCompleted) {
          completer.complete(reply);
        }
      } catch (_) {}
    }
  }, onError: (_) {}, onDone: () {
    if (!completer.isCompleted) completer.complete(null);
  });
  socket.add(FrameDecoder.encodeFrame(utf8.encode(jsonEncode({'enc': enc}))));
  await socket.flush();
  final reply = await completer.future.timeout(
    const Duration(seconds: 3),
    onTimeout: () => null,
  );
  socket.destroy();
  return reply;
}

Future<String> _storedLinkCert(MeshService service, String peerId) async {
  final row = service.pairedDevices.firstWhere((d) => d.id == peerId);
  return row.linkCertFingerprint;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SecureSecrets.setStoreForTesting(MemorySecretStore()));

  test('round33 pairing: reuse/key conflict, unpair grants, no-row, rate limit and expiry', () async {
    final Directory tmp = await Directory.systemTemp.createTemp('nexus_r33_pair');
    final NexusStore store = NexusStore(explicitPath: '${tmp.path}/pc.json')
      ..port = await _freePort()
      ..pairingEnabled = true;
    await store.load();
    final MeshService pc = _mesh(store, 'r33-pc');
    final DateTime base = DateTime(2026, 12, 25, 12);
    pc.debugPairNow = () => base;
    await pc.start();
    addTearDown(() async {
      await pc.stop();
      try { await tmp.delete(recursive: true); } catch (_) {}
    });

    // Pair the first device.
    final s1 = pc.beginPairing();
    final ok1 = await _sendPairReq(
      port: pc.port, code: s1.code, from: 'shared-device',
      linkCert: 'key-a', name: 'First device',
    );
    expect(ok1?['type'], NexusMessage.pairAccept);
    expect(await _storedLinkCert(pc, 'shared-device'), 'key-a');

    // Same id with a different device key is refused; row and code stay.
    final s2 = pc.beginPairing();
    final bad = await _sendPairReq(
      port: pc.port, code: s2.code, from: 'shared-device',
      linkCert: 'key-b', name: 'Attacker',
    );
    expect(bad?['type'], NexusMessage.pairReject);
    expect(
      (bad?['payload']?['reason'] as String?) ?? '',
      contains('different device key'),
    );
    expect(pc.pairedDevices.single.name, 'First device');
    expect(await _storedLinkCert(pc, 'shared-device'), 'key-a');
    expect(pc.pendingCodeActive, isTrue, reason: 'refusal must not consume the code');
    // Code still works for a legitimate different id.
    final good = await _sendPairReq(
      port: pc.port, code: s2.code, from: 'other-device',
      linkCert: 'key-c', name: 'Other',
    );
    expect(good?['type'], NexusMessage.pairAccept);

    // Old id with missing/empty key also cannot overwrite a pinned row.
    final s3 = pc.beginPairing();
    final emptyKey = await _sendPairReq(
      port: pc.port, code: s3.code, from: 'shared-device',
      linkCert: '', name: 'Attacker 2',
    );
    expect(emptyKey?['type'], NexusMessage.pairReject);
    expect(await _storedLinkCert(pc, 'shared-device'), 'key-a');

    // Same id with the same key is a legitimate re-pair and keeps the row.
    final sameKey = await _sendPairReq(
      port: pc.port, code: s3.code, from: 'shared-device',
      linkCert: 'key-a', name: 'First device renamed',
    );
    expect(sameKey?['type'], NexusMessage.pairAccept);
    expect(pc.pairedDevices.firstWhere((d) => d.id == 'shared-device').name,
        'First device renamed');

    // Unpair clears both grant maps; re-pair with a new key after removal works.
    await pc.setDeviceScopes('shared-device', <PairScope>{PairScope.files}, freshYes: true);
    store.setPeerGrants('shared-device', [NexusPermission.readFiles]);
    expect(store.hasPermission('shared-device', NexusPermission.readFiles), isTrue);
    await pc.forgetDevice('shared-device');
    expect(store.hasPermission('shared-device', NexusPermission.readFiles), isFalse);
    expect(store.peerGrants('shared-device'), isEmpty);
    final s4 = pc.beginPairing();
    final readd = await _sendPairReq(
      port: pc.port, code: s4.code, from: 'shared-device',
      linkCert: 'key-new', name: 'Replacement',
    );
    expect(readd?['type'], NexusMessage.pairAccept);
    expect(await _storedLinkCert(pc, 'shared-device'), 'key-new');
    expect(store.hasPermission('shared-device', NexusPermission.readFiles), isFalse);

    // A peer with no pair row cannot send encrypted file frames.
    final ghostKey = await deriveSessionKey(
      pairingSecret: s1.code.trim().toUpperCase(), myId: 'ghost-device', peerId: 'r33-pc',
    );
    final ghost = await Socket.connect('127.0.0.1', pc.port,
        timeout: const Duration(seconds: 2));
    final ghostMsg = NexusMessage(
      type: NexusMessage.filePush, from: 'ghost-device', to: 'r33-pc',
      payload: {'req': 'ghost-1', 'name': 'ghost.txt', 'offset': 0,
        'data': base64.encode(utf8.encode('x')), 'total': 1,
        'done': true, 'overwrite': true},
      id: 'ghost-frame-1', ts: DateTime.now().millisecondsSinceEpoch,
    );
    final ghostEnc = await encryptToB64(
      utf8.encode(jsonEncode(ghostMsg.toJson())), ghostKey);
    ghost.add(FrameDecoder.encodeFrame(
        utf8.encode(jsonEncode({'enc': ghostEnc}))));
    await ghost.flush();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    ghost.destroy();
    expect(pc.pairedDevices.any((d) => d.id == 'ghost-device'), isFalse);

    // Five wrong codes block this source; after the block a fresh code works.
    pc.debugPairNow = () => base;
    final codeBlocked = pc.beginPairing();
    for (int i = 0; i < 5; i++) {
      await _sendPairReq(
        port: pc.port, code: 'WRONG${i}9', from: 'attacker-$i',
        linkCert: 'bad-$i', name: 'Bad $i',
      );
    }
    final blocked = await _sendPairReq(
      port: pc.port, code: codeBlocked.code, from: 'good-after-block',
      linkCert: 'good-key', name: 'Blocked',
    );
    expect(blocked, isNull, reason: 'blocked source gets no accept or reply');
    expect(pc.pairedDevices.any((d) => d.id == 'good-after-block'), isFalse);
    pc.debugPairNow = () => base.add(const Duration(seconds: 61));
    final afterBlock = await _sendPairReq(
      port: pc.port, code: codeBlocked.code, from: 'good-after-block',
      linkCert: 'good-key', name: 'Now allowed',
    );
    expect(afterBlock?['type'], NexusMessage.pairAccept);
    // Replay of the spent code is refused with a clear reason.
    final replay = await _sendPairReq(
      port: pc.port, code: codeBlocked.code, from: 'replay-device',
      linkCert: 'replay-key', name: 'Replay',
    );
    expect(replay?['type'], NexusMessage.pairReject);
    expect((replay?['payload']?['reason'] as String?) ?? '',
        contains('already been used'));
    expect(pc.pairedDevices.any((d) => d.id == 'replay-device'), isFalse);

    // Expired code cannot pair.
    final beforeExpiry = pc.debugPairNow();
    final exp = pc.beginPairing();
    final expStart = pc.debugPairNow();
    final expiredAt = expStart.add(const Duration(minutes: 6));
    pc.debugPairNow = () => expiredAt;
    final expired = await _sendPairReq(
      port: pc.port, code: exp.code, from: 'late-device',
      linkCert: 'late-key', name: 'Late',
    );
    expect(expired, isNull);
    expect(pc.pairedDevices.any((d) => d.id == 'late-device'), isFalse);
    pc.debugPairNow = () => beforeExpiry;

    // A transparent man-in-the-middle relay cannot take over the first pair:
    // frames stay encrypted with the code key and the phone pins the real PC's
    // link certificate; a substituted or empty certificate fails the pin.
    final Directory mitmTmp =
        await Directory.systemTemp.createTemp('nexus_r33_mitm');
    final NexusStore ps = NexusStore(explicitPath: '${mitmTmp.path}/phone.json')
      ..port = await _freePort()
      ..pairingEnabled = true;
    await ps.load();
    final MeshService phone = _mesh(ps, 'mitm-phone');
    await phone.start();
    final ServerSocket proxy =
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final List<Socket> relayed = <Socket>[];
    final StreamSubscription<Socket> sub = proxy.listen((client) async {
      try {
        final Socket upstream = await Socket.connect('127.0.0.1', pc.port,
            timeout: const Duration(seconds: 2));
        relayed..add(client)..add(upstream);
        client.listen(upstream.add,
            onError: (_) {}, onDone: () => upstream.destroy());
        upstream.listen(client.add,
            onError: (_) {}, onDone: () => client.destroy());
      } catch (_) {
        client.destroy();
      }
    });
    try {
      final s5 = pc.beginPairing();
      final viaMitm = await phone.pairWith(
        address: '127.0.0.1', port: proxy.port, code: s5.code,
      );
      expect(viaMitm.ok, isTrue, reason: viaMitm.error);
      expect(phone.pairedDevices.single.id, 'r33-pc');
      expect(pc.pairedDevices.any((d) => d.id == 'mitm-phone'), isTrue);
      final String pinned = await _storedLinkCert(phone, 'r33-pc');
      expect(RegExp(r'^[0-9a-f]{64}$').hasMatch(pinned), isTrue);
      expect(LinkTls.verifyPin(Uint8List(0), pinned), isFalse);
      expect(LinkTls.verifyPin(Uint8List.fromList([1, 2, 3]), pinned), isFalse);
      expect(pc.pairedDevices.any((d) => d.id == 'attacker-relay'), isFalse);
    } finally {
      await sub.cancel();
      await proxy.close();
      for (final s in relayed) {
        s.destroy();
      }
      await phone.stop();
      try { await mitmTmp.delete(recursive: true); } catch (_) {}
    }
  });

  test('round33 file edges, clock skew, many peers and soak', () async {
    final Directory servedA = await Directory.systemTemp.createTemp('nexus_r33_a');
    final Directory servedB = await Directory.systemTemp.createTemp('nexus_r33_b');
    final h = await _pair(rootA: servedA.path, rootB: servedB.path);
    addTearDown(() async {
      await h.stop();
      try { await servedA.delete(recursive: true); } catch (_) {}
      try { await servedB.delete(recursive: true); } catch (_) {}
    });
    final incoming = Directory('${servedB.path}/Nexus Incoming');
    final tmpDir = Directory('${incoming.path}/.nexus-tmp');
    final wire = await _wire(h.b.port, h.code, 'r28-pc', 'r28-phone');
    addTearDown(wire.destroy);
    final receiptPath = '${tmpDir.path}/.nexus-receipts.json';
    Map<String, dynamic> receipts() => jsonDecode(File(receiptPath).readAsStringSync())
        as Map<String, dynamic>;
    List<String> tempParts() =>
        tmpDir.existsSync()
            ? (tmpDir.listSync().whereType<Directory>()
                  .expand((d) => d.listSync().whereType<File>())
                  .where((f) => f.path.endsWith('part.nexus-part'))
                  .map((f) => f.path)
                  .toList())
            : <String>[];
    Future<Map<String, dynamic>?> push({
      required _Wire w, required String req, required String name,
      String data = '', int total = 0, int offset = 0,
      bool done = true, bool overwrite = true,
    }) async {
      await w.send(NexusMessage.filePush, {
        'req': req, 'name': name, 'offset': offset,
        'data': base64.encode(utf8.encode(data)), 'total': total,
        'done': done, 'overwrite': overwrite,
      });
      return _nextWithReq(w, req);
    }

    // Zero-byte file.
    final zero = await push(w: wire, req: 'r33-zero', name: 'zero.txt', total: 0);
    expect(zero?['type'], NexusMessage.filePushAck);
    expect(File('${incoming.path}/zero.txt').lengthSync(), 0);
    expect(receipts().keys.any((k) => k.endsWith('\u0000r33-zero')), isTrue);

    // Huge names and traversal names are refused with no state change.
    final badNames = <String>[
      '${'a' * 300}.txt',
      '../escape.txt',
      'dir/slash.txt',
      'back\\slash.txt',
      '..',
      '.',
      'bad\u0000name.txt',
      'line\nbreak.txt',
    ];
    for (int i = 0; i < badNames.length; i++) {
      final res = await push(w: wire, req: 'r33-bad-$i', name: badNames[i], data: 'x', total: 1);
      expect(res?['type'], NexusMessage.fileError, reason: 'name $i must fail');
      expect((res?['payload']?['message'] as String?) ?? '',
          contains('invalid'), reason: 'name ${badNames[i]}');
    }
    expect(File('${servedB.parent.path}/escape.txt').existsSync(), isFalse);
    expect(receipts().keys.any((k) => k.contains('r33-bad-')), isFalse);
    expect(tempParts(), isEmpty);

    // Over the 512 MiB cap is refused; an existing file and receipt stay.
    final old = await push(w: wire, req: 'r33-keep', name: 'keep.txt', data: 'old', total: 3);
    expect(old?['type'], NexusMessage.filePushAck);
    final big = await push(w: wire, req: 'r33-big', name: 'big.bin',
        total: 512 * 1024 * 1024 + 1, done: false);
    expect(big?['type'], NexusMessage.fileError);
    expect((big?['payload']?['message'] as String?) ?? '', contains('too large'));
    final bigKeep = await push(w: wire, req: 'r33-big-keep', name: 'keep.txt',
        data: 'new', total: 512 * 1024 * 1024 + 1, done: false);
    expect(bigKeep?['type'], NexusMessage.fileError);
    expect(File('${incoming.path}/keep.txt').readAsStringSync(), 'old');
    expect(receipts().keys.any((k) => k.contains('r33-big')), isFalse);
    expect(tempParts(), isEmpty);

    // A clock jump mid-push: an active temp made very old by a wall-clock jump
    // must not be swept while another push opens.
    await wire.send(NexusMessage.filePush, {
      'req': 'r33-skew-a', 'name': 'skew.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('part1')), 'total': 10,
      'done': false, 'overwrite': true,
    });
    await Future<void>.delayed(const Duration(milliseconds: 250));
    final activePart = tempParts().single;
    Process.runSync('touch', ['-d', '2000-01-01', File(activePart).parent.path]);
    await wire.send(NexusMessage.filePush, {
      'req': 'r33-skew-b', 'name': 'skew-b.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('z')), 'total': 1,
      'done': false, 'overwrite': true,
    });
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(File(activePart).existsSync(), isTrue,
        reason: 'active push temp survives an old timestamp during another open');
    await wire.send(NexusMessage.filePush, {
      'req': 'r33-skew-a', 'name': 'skew.txt', 'offset': 5,
      'data': base64.encode(utf8.encode('part2')), 'total': 10,
      'done': true, 'overwrite': true,
    });
    expect(await _nextType(wire, 'r33-skew-a', 'file.push.ack'), isNotNull);
    expect(File('${incoming.path}/skew.txt').readAsStringSync(), 'part1part2');
    await wire.send(NexusMessage.filePush, {
      'req': 'r33-skew-b', 'name': 'skew-b.txt', 'offset': 1,
      'data': '', 'total': 1, 'done': true, 'overwrite': true,
    });
    expect(await _nextType(wire, 'r33-skew-b', 'file.push.ack'), isNotNull);
    expect(File('${incoming.path}/skew-b.txt').readAsStringSync(), 'z');

    // Many peers at once: pair four peers on the phone side and push together.
    final peers = <String, String>{};
    for (int i = 0; i < 4; i++) {
      final id = 'soak-peer-$i';
      final session = h.b.beginPairing();
      final reply = await _sendPairReq(
        port: h.b.port, code: session.code, from: id,
        linkCert: 'soak-key-$i', name: 'Soak $i',
      );
      expect(reply?['type'], NexusMessage.pairAccept);
      peers[id] = session.code.trim().toUpperCase();
      await h.b.setDeviceScopes(id, <PairScope>{PairScope.files}, freshYes: true);
    }
    final soakWires = <_Wire>[];
    for (int i = 0; i < 4; i++) {
      final id = 'soak-peer-$i';
      final w = await _wire(h.b.port, peers[id]!, id, 'r28-phone');
      addTearDown(w.destroy);
      soakWires.add(w);
    }
    final results = await Future.wait([
      for (int i = 0; i < 4; i++)
        () async {
          await soakWires[i].send(NexusMessage.filePush, {
            'req': 'r33-many-$i', 'name': 'many-$i.txt', 'offset': 0,
            'data': base64.encode(utf8.encode('many-$i-')), 'total': 11,
            'done': false, 'overwrite': true,
          });
          await soakWires[i].send(NexusMessage.filePush, {
            'req': 'r33-many-$i', 'name': 'many-$i.txt', 'offset': 7,
            'data': base64.encode(utf8.encode('tail')), 'total': 11,
            'done': true, 'overwrite': true,
          });
          return _nextType(soakWires[i], 'r33-many-$i', 'file.push.ack');
        }(),
    ]);
    for (int i = 0; i < 4; i++) {
      expect(results[i], isNotNull, reason: 'peer $i push failed');
      expect(File('${incoming.path}/many-$i.txt').readAsStringSync(), 'many-$i-tail');
    }

    // Soak: repeated overwrite and new-file pushes on a peer, then clean stop.
    for (int i = 0; i < 30; i++) {
      final body = 'round-$i';
      final res = await push(
        w: soakWires[0], req: 'r33-soak-$i', name: 'soak.txt',
        data: body, total: body.length, overwrite: true,
      );
      expect(res?['type'], NexusMessage.filePushAck, reason: 'soak push $i');
    }
    expect(File('${incoming.path}/soak.txt').readAsStringSync(), 'round-29');
    expect(tempParts(), isEmpty);
    await h.b.stop();
    await h.a.stop();
    expect(await _freePort(), isPositive);
  });
}
