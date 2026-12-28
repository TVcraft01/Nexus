// Round-thirty-two attacks on phone receipts, strict temp ids and record windows.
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

  test('round32 phone: strict temp ids, user folder, corrupt receipts, caps', () async {
    final Directory servedA = await Directory.systemTemp.createTemp('nexus_r32_a');
    final Directory servedB = await Directory.systemTemp.createTemp('nexus_r32_b');
    final h = await _pair(rootA: servedA.path, rootB: servedB.path);
    final code = h.code;
    final portB = h.b.port;
    addTearDown(() async {
      await h.stop();
      try { await servedA.delete(recursive: true); } catch (_) {}
      try { await servedB.delete(recursive: true); } catch (_) {}
    });
    final incoming = Directory('${servedB.path}/Nexus Incoming')..createSync(recursive: true);
    final tmpDir = Directory('${incoming.path}/.nexus-tmp')..createSync(recursive: true);
    final wire = await _wire(portB, code, 'r28-pc', 'r28-phone');
    addTearDown(wire.destroy);
    void old(Directory d) => Process.runSync('touch', ['-d', '5 minutes ago', d.path]);
    Directory appDir(String name, {bool part = true, bool marker = true}) {
      final d = Directory('${tmpDir.path}/$name')..createSync();
      if (marker) File('${d.path}/.nexus-owner-marker').writeAsStringSync('nexus-push-temp');
      if (part) File('${d.path}/part.nexus-part').writeAsStringSync('old');
      old(d);
      return d;
    }
    final invalid = <String>[
      '.nexus-tmp-AAAAAAAAAAAAAAAAAAAAAAAA',
      '.nexus-tmp-AaBbCcDdEeFf001122334455',
      '.nexus-tmp-${'a' * 23}',
      '.nexus-tmp-${'a' * 25}',
      '.nexus-tmp-gggggggggggggggggggggggg',
      '.nexus-tmp-${'\u0430' * 24}',
    ];
    final invalidDirs = [for (final n in invalid) appDir(n)];
    // Also old layout invalid names with only part.nexus-part.
    final legacyUpper = Directory('${tmpDir.path}/.nexus-tmp-BBBBBBBBBBBBBBBBBBBBBBBB')..createSync();
    File('${legacyUpper.path}/part.nexus-part').writeAsStringSync('old');
    old(legacyUpper);
    final nested = Directory('${tmpDir.path}/.nexus-tmp-111111111111111111111111')..createSync();
    Directory('${nested.path}/inner').createSync();
    File('${nested.path}/.nexus-owner-marker').writeAsStringSync('nexus-push-temp');
    File('${nested.path}/inner/part.nexus-part').writeAsStringSync('nested');
    old(nested);
    final extra = appDir('.nexus-tmp-222222222222222222222222');
    File('${extra.path}/notes.txt').writeAsStringSync('keep');
    old(extra);
    // A real user folder with exact valid name, part only and no marker.
    final userOwn = Directory('${tmpDir.path}/.nexus-tmp-333333333333333333333333')..createSync();
    File('${userOwn.path}/part.nexus-part').writeAsStringSync('user');
    old(userOwn);
    final staleApp = appDir('.nexus-tmp-444444444444444444444444');
    final remnant = appDir('.nexus-tmp-555555555555555555555555', part: false);

    await wire.send(NexusMessage.filePush, {
      'req': 'r32-clean', 'name': 'clean.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('c')), 'total': 1,
      'done': true, 'overwrite': true,
    });
    expect(await _nextType(wire, 'r32-clean', 'file.push.ack'), isNotNull);
    for (final d in invalidDirs) {
      expect(File('${d.path}/part.nexus-part').readAsStringSync(), 'old', reason: d.path);
    }
    expect(File('${legacyUpper.path}/part.nexus-part').existsSync(), isTrue);
    expect(File('${nested.path}/inner/part.nexus-part').existsSync(), isTrue);
    expect(File('${extra.path}/part.nexus-part').existsSync(), isTrue);
    expect(File('${extra.path}/notes.txt').existsSync(), isTrue);
    expect(File('${userOwn.path}/part.nexus-part').readAsStringSync(), 'user');
    expect(staleApp.existsSync(), isFalse);
    expect(remnant.existsSync(), isFalse);

    // Corrupted, empty, truncated and malformed receipt files fail closed.
    final badContents = <String>['', '{', 'not json', '[]', '{"x":1}', '{"badkey":"r28-pc"}', '{"\\u0000req":"r28-pc"}', '{"dest\\u0000req":""}'];
    for (var i = 0; i < badContents.length; i++) {
      final dir = Directory('${servedB.path}/bad$i')..createSync();
      final t = Directory('${dir.path}/.nexus-tmp')..createSync();
      File('${t.path}/.nexus-receipts.json').writeAsStringSync(badContents[i]);
      await wire.send(NexusMessage.filePush, {
        'req': 'r32-bad-$i', 'name': 'file.txt',
        'destination': '${dir.path}/file.txt', 'offset': 0,
        'data': base64.encode(utf8.encode('evil')), 'total': 4,
        'done': true, 'overwrite': true,
      });
      final err = await _nextType(wire, 'r32-bad-$i', 'file.error');
      expect(err, isNotNull, reason: 'bad record $i');
      expect('${err!['payload']?['message']}', contains('damaged'), reason: 'bad record $i');
      expect(File('${dir.path}/file.txt').existsSync(), isFalse);
      expect(t.listSync().whereType<Directory>(), isEmpty);
    }
    // Hand-edited but well-formed record is honored.
    final good = Directory('${servedB.path}/good')..createSync();
    final goodTmp = Directory('${good.path}/.nexus-tmp')..createSync();
    File('${goodTmp.path}/.nexus-receipts.json').writeAsStringSync(jsonEncode({
      '${good.path}/done.txt\u0000r32-hand': 'r28-pc',
    }));
    await wire.send(NexusMessage.filePush, {
      'req': 'r32-hand', 'name': 'done.txt',
      'destination': '${good.path}/done.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('evil')), 'total': 4,
      'done': true, 'overwrite': true,
    });
    final hand = await _nextType(wire, 'r32-hand', 'file.error');
    expect(hand, isNotNull);
    expect('${hand!['payload']?['message']}', contains('already finished'));
    expect(File('${good.path}/done.txt').existsSync(), isFalse);

    // Global cap of 16384 receipts refuses one more push from a peer with 0.
    final cap = Directory('${servedB.path}/cap')..createSync();
    final capTmp = Directory('${cap.path}/.nexus-tmp')..createSync();
    final capMap = <String, String>{};
    for (var i = 0; i < 16384; i++) {
      capMap['${cap.path}/f$i.txt\u0000r32-g-$i'] = 'other-peer';
    }
    File('${capTmp.path}/.nexus-receipts.json').writeAsStringSync(jsonEncode(capMap));
    await wire.send(NexusMessage.filePush, {
      'req': 'r32-global-over', 'name': 'over.txt',
      'destination': '${cap.path}/over.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('x')), 'total': 1,
      'done': true, 'overwrite': true,
    });
    final over = await _nextType(wire, 'r32-global-over', 'file.error');
    expect(over, isNotNull);
    expect('${over!['payload']?['message']}', contains('too many'));
    expect(File('${cap.path}/over.txt').existsSync(), isFalse);
    expect(capTmp.listSync().whereType<Directory>(), isEmpty);
  }, timeout: const Timeout(Duration(seconds: 120)));

  test('round32 phone: per-peer cap, active req, race, record windows and read-only folder', () async {
    final Directory servedA = await Directory.systemTemp.createTemp('nexus_r32b_a');
    final Directory servedB = await Directory.systemTemp.createTemp('nexus_r32b_b');
    final Directory servedC = await Directory.systemTemp.createTemp('nexus_r32b_c');
    final h = await _pair(rootA: servedA.path, rootB: servedB.path);
    final code = h.code;
    final portB = h.b.port;
    addTearDown(() async {
      await h.stop();
      try { await servedA.delete(recursive: true); } catch (_) {}
      try { await servedB.delete(recursive: true); } catch (_) {}
      try { await servedC.delete(recursive: true); } catch (_) {}
    });
    final incoming = Directory('${servedB.path}/Nexus Incoming')..createSync(recursive: true);
    final tmpDir = Directory('${incoming.path}/.nexus-tmp')..createSync(recursive: true);
    final wire = await _wire(portB, code, 'r28-pc', 'r28-phone');
    addTearDown(wire.destroy);
    // Second paired peer for same-req and race tests.
    final tmpC = await Directory.systemTemp.createTemp('nexus_r32b_store');
    final storeC = NexusStore(explicitPath: '${tmpC.path}/c.json');
    await storeC.load();
    storeC.port = await _freePort();
    storeC.pairingEnabled = true;
    await storeC.save();
    final meshC = _mesh(storeC, 'r28-c', fileRoot: servedC.path);
    await meshC.start();
    addTearDown(() async {
      await meshC.stop();
      try { await tmpC.delete(recursive: true); } catch (_) {}
    });
    final sessionC = h.b.beginPairing();
    final pairC = await meshC.pairWith(address: '127.0.0.1', port: h.b.port, code: sessionC.code);
    expect(pairC.ok, isTrue, reason: pairC.error);
    await h.b.setDeviceScopes('r28-c', <PairScope>{PairScope.files}, freshYes: true);
    final codeC = sessionC.code.trim().toUpperCase();
    final wireC = await _wire(portB, codeC, 'r28-c', 'r28-phone');
    addTearDown(wireC.destroy);

    // Same active req from two peers is refused globally.
    await wire.send(NexusMessage.filePush, {
      'req': 'r32-active', 'name': 'a.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('A')), 'total': 2,
      'done': false, 'overwrite': true,
    });
    for (var i = 0; i < 60; i++) {
      if (tmpDir.listSync().whereType<Directory>().any((d) => File('${d.path}/part.nexus-part').existsSync())) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await wireC.send(NexusMessage.filePush, {
      'req': 'r32-active', 'name': 'b.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('B')), 'total': 1,
      'done': true, 'overwrite': true,
    });
    final activeErr = await _nextType(wireC, 'r32-active', 'file.error');
    expect(activeErr, isNotNull);
    expect('${activeErr!['payload']?['message']}', contains('already in progress'));
    await wire.send(NexusMessage.filePush, {
      'req': 'r32-active', 'name': 'a.txt', 'offset': 1,
      'data': base64.encode(utf8.encode('B')), 'total': 2,
      'done': true, 'overwrite': true,
    });
    expect(await _nextType(wire, 'r32-active', 'file.push.ack'), isNotNull);
    expect(File('${incoming.path}/a.txt').readAsStringSync(), 'AB');
    expect(File('${incoming.path}/b.txt').existsSync(), isFalse);

    // Req reuse after a failure works.
    await wire.send(NexusMessage.filePush, {
      'req': 'r32-reuse', 'name': 'retry.txt', 'offset': 1,
      'data': base64.encode(utf8.encode('X')), 'total': 1,
      'done': true, 'overwrite': true,
    });
    expect(await _nextType(wire, 'r32-reuse', 'file.error'), isNotNull);
    await wire.send(NexusMessage.filePush, {
      'req': 'r32-reuse', 'name': 'retry.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('Y')), 'total': 1,
      'done': true, 'overwrite': true,
    });
    expect(await _nextType(wire, 'r32-reuse', 'file.push.ack'), isNotNull);
    expect(File('${incoming.path}/retry.txt').readAsStringSync(), 'Y');

    // Two peers finishing at the same moment write a valid record with both.
    await Future.wait([
      wire.send(NexusMessage.filePush, {
        'req': 'r32-race-a', 'name': 'race-a.txt', 'offset': 0,
        'data': base64.encode(utf8.encode('AA')), 'total': 2,
        'done': true, 'overwrite': true,
      }),
      wireC.send(NexusMessage.filePush, {
        'req': 'r32-race-b', 'name': 'race-b.txt', 'offset': 0,
        'data': base64.encode(utf8.encode('BB')), 'total': 2,
        'done': true, 'overwrite': true,
      }),
    ]);
    expect(await _nextType(wire, 'r32-race-a', 'file.push.ack'), isNotNull);
    expect(await _nextType(wireC, 'r32-race-b', 'file.push.ack'), isNotNull);
    expect(File('${incoming.path}/race-a.txt').readAsStringSync(), 'AA');
    expect(File('${incoming.path}/race-b.txt').readAsStringSync(), 'BB');
    final receipts = File('${tmpDir.path}/.nexus-receipts.json');
    expect(receipts.existsSync(), isTrue);
    final map = jsonDecode(receipts.readAsStringSync()) as Map<String, dynamic>;
    expect(map.containsKey('${incoming.path}/race-a.txt\u0000r32-race-a'), isTrue);
    expect(map.containsKey('${incoming.path}/race-b.txt\u0000r32-race-b'), isTrue);

    // Req reuse after success is refused in memory even after the record file
    // is deleted while the app runs.
    await wire.send(NexusMessage.filePush, {
      'req': 'r32-gone', 'name': 'gone.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('done')), 'total': 4,
      'done': true, 'overwrite': true,
    });
    expect(await _nextType(wire, 'r32-gone', 'file.push.ack'), isNotNull);
    receipts.deleteSync();
    await wire.send(NexusMessage.filePush, {
      'req': 'r32-gone', 'name': 'gone.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('evil')), 'total': 4,
      'done': true, 'overwrite': true,
    });
    final goneErr = await _nextType(wire, 'r32-gone', 'file.error');
    expect(goneErr, isNotNull);
    expect('${goneErr!['payload']?['message']}', contains('already finished'));
    expect(File('${incoming.path}/gone.txt').readAsStringSync(), 'done');

    // Failed rename reverts the record and keeps the old file.
    File('${incoming.path}/ren.txt').writeAsStringSync('old');
    await wire.send(NexusMessage.filePush, {
      'req': 'r32-ren', 'name': 'ren.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('ne')), 'total': 3,
      'done': false, 'overwrite': true,
    });
    var ready = false;
    for (var i = 0; i < 60; i++) {
      if (tmpDir.listSync().whereType<Directory>().any((d) => File('${d.path}/part.nexus-part').existsSync())) {
        ready = true;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(ready, isTrue);
    await Process.run('chmod', ['0555', incoming.path]);
    addTearDown(() async { await Process.run('chmod', ['0755', incoming.path]); });
    await wire.send(NexusMessage.filePush, {
      'req': 'r32-ren', 'name': 'ren.txt', 'offset': 2,
      'data': base64.encode(utf8.encode('w')), 'total': 3,
      'done': true, 'overwrite': true,
    });
    expect(await _nextType(wire, 'r32-ren', 'file.error'), isNotNull);
    await Process.run('chmod', ['0755', incoming.path]);
    expect(File('${incoming.path}/ren.txt').readAsStringSync(), 'old');
    final afterRen = receipts.existsSync()
        ? (jsonDecode(receipts.readAsStringSync()) as Map<String, dynamic>)
        : <String, dynamic>{};
    expect(afterRen.keys.where((k) => k.endsWith('\u0000r32-ren')), isEmpty);
    expect(tmpDir.listSync().whereType<Directory>().where((d) => File('${d.path}/part.nexus-part').existsSync()), isEmpty);

    // Read-only record folder during done keeps the old file and leaves no part.
    final ro = Directory('${servedB.path}/ro')..createSync();
    final roTmp = Directory('${ro.path}/.nexus-tmp')..createSync();
    File('${ro.path}/keep.txt').writeAsStringSync('old');
    await wire.send(NexusMessage.filePush, {
      'req': 'r32-ro', 'name': 'keep.txt',
      'destination': '${ro.path}/keep.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('ne')), 'total': 3,
      'done': false, 'overwrite': true,
    });
    var roReady = false;
    for (var i = 0; i < 60; i++) {
      if (roTmp.listSync().whereType<Directory>().any((d) => File('${d.path}/part.nexus-part').existsSync())) {
        roReady = true;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(roReady, isTrue);
    await Process.run('chmod', ['0555', roTmp.path]);
    addTearDown(() async { await Process.run('chmod', ['0755', roTmp.path]); });
    await wire.send(NexusMessage.filePush, {
      'req': 'r32-ro', 'name': 'keep.txt',
      'destination': '${ro.path}/keep.txt', 'offset': 2,
      'data': base64.encode(utf8.encode('w')), 'total': 3,
      'done': true, 'overwrite': true,
    });
    final roErr = await _nextType(wire, 'r32-ro', 'file.error');
    expect(roErr, isNotNull);
    await Process.run('chmod', ['0755', roTmp.path]);
    expect(File('${ro.path}/keep.txt').readAsStringSync(), 'old');
    expect(roTmp.listSync().whereType<Directory>().where((d) => File('${d.path}/part.nexus-part').existsSync()), isEmpty);

    // Crash between saving the record and the rename: old file stays and the
    // recorded request is refused from the reloaded record.
    final crash = Directory('${servedB.path}/crash')..createSync();
    final crashTmp = Directory('${crash.path}/.nexus-tmp')..createSync();
    File('${crash.path}/crash.txt').writeAsStringSync('old');
    File('${crashTmp.path}/.nexus-receipts.json').writeAsStringSync(jsonEncode({
      '${crash.path}/crash.txt\u0000r32-crash': 'r28-pc',
    }));
    await wire.send(NexusMessage.filePush, {
      'req': 'r32-crash', 'name': 'crash.txt',
      'destination': '${crash.path}/crash.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('evil')), 'total': 4,
      'done': true, 'overwrite': true,
    });
    final crashErr = await _nextType(wire, 'r32-crash', 'file.error');
    expect(crashErr, isNotNull);
    expect('${crashErr!['payload']?['message']}', contains('already finished'));
    expect(File('${crash.path}/crash.txt').readAsStringSync(), 'old');

    // Per-peer cap 4096 refuses that peer's next push.
    final per = Directory('${servedB.path}/per')..createSync();
    final perTmp = Directory('${per.path}/.nexus-tmp')..createSync();
    final perMap = <String, String>{};
    for (var i = 0; i < 4096; i++) {
      perMap['${per.path}/f$i.txt\u0000r32-p-$i'] = 'r28-pc';
    }
    File('${perTmp.path}/.nexus-receipts.json').writeAsStringSync(jsonEncode(perMap));
    await wire.send(NexusMessage.filePush, {
      'req': 'r32-per-over', 'name': 'over.txt',
      'destination': '${per.path}/over.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('x')), 'total': 1,
      'done': true, 'overwrite': true,
    });
    final perErr = await _nextType(wire, 'r32-per-over', 'file.error');
    expect(perErr, isNotNull);
    expect('${perErr!['payload']?['message']}', contains('too many'));
    expect(File('${per.path}/over.txt').existsSync(), isFalse);
    expect(perTmp.listSync().whereType<Directory>(), isEmpty);

    expect(File('${crash.path}/crash.txt').readAsStringSync(), 'old');
  }, timeout: const Timeout(Duration(seconds: 120)));
}
