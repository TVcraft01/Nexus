// Round-thirty-one attacks on phone-side push temp folders, ids, caps and rename failures.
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

  test('phone receiver: hidden temp folder, bad offsets/totals, peer rebuild, cap, rename failure', () async {
    final Directory servedA = await Directory.systemTemp.createTemp('nexus_r31_a');
    final Directory servedB = await Directory.systemTemp.createTemp('nexus_r31_b');
    final Directory servedC = await Directory.systemTemp.createTemp('nexus_r31_c');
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

    // Hidden folder attacks: user files inside it, dot names, key-like names,
    // symlinks to files and folders, and mixed user folders all survive.
    final outside = Directory('${servedB.path}/outside')..createSync(recursive: true);
    final outsideFile = File('${outside.path}/target.txt')..writeAsStringSync('outside');
    final userInside = File('${tmpDir.path}/.nexus-tmp-user.nexus-part')..writeAsStringSync('mine');
    final dotInside = File('${tmpDir.path}/.nexus-tmp-.hidden.nexus-part')..writeAsStringSync('dot');
    final keyLike = File('${tmpDir.path}/.nexus-tmp-r31-key.nexus-part')..writeAsStringSync('key');
    for (final f in [userInside, dotInside, keyLike]) {
      f.setLastModifiedSync(DateTime.now().subtract(const Duration(minutes: 5)));
    }
    final linkFile = Link('${tmpDir.path}/.nexus-tmp-deadbeef.nexus-part')
      ..createSync(outsideFile.path);
    final linkDir = Link('${tmpDir.path}/.nexus-tmp-eeeeeeeeeeeeeeeeeeeeeeee')
      ..createSync(outside.path);
    final mixed = Directory('${tmpDir.path}/.nexus-tmp-ffffffffffffffffffffffff')..createSync();
    File('${mixed.path}/part.nexus-part').writeAsStringSync('user');
    File('${mixed.path}/notes.txt').writeAsStringSync('keep');
    Process.runSync('touch', ['-d', '5 minutes ago', mixed.path]);
    await wire.send(NexusMessage.filePush, {
      'req': 'r31-clean', 'name': 'clean.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('c')), 'total': 1,
      'done': true, 'overwrite': true,
    });
    expect(await _nextType(wire, 'r31-clean', 'file.push.ack'), isNotNull);
    expect(userInside.readAsStringSync(), 'mine');
    expect(dotInside.readAsStringSync(), 'dot');
    expect(keyLike.readAsStringSync(), 'key');
    expect(linkFile.existsSync(), isTrue);
    expect(linkDir.existsSync(), isTrue);
    expect(outsideFile.readAsStringSync(), 'outside');
    expect(File('${mixed.path}/part.nexus-part').readAsStringSync(), 'user');
    expect(File('${mixed.path}/notes.txt').readAsStringSync(), 'keep');

    // Chunk after done is refused and leaves the finished file unchanged.
    await wire.send(NexusMessage.filePush, {
      'req': 'r31-clean', 'name': 'clean.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('evil')), 'total': 4,
      'done': true, 'overwrite': true,
    });
    final afterDone = await _nextType(wire, 'r31-clean', 'file.error');
    expect(afterDone, isNotNull);
    expect('${afterDone!['payload']?['message']}', contains('already finished'));
    expect(File('${incoming.path}/clean.txt').readAsStringSync(), 'c');

    // Negative/string/huge offsets and bad totals are refused; repeated equal
    // offsets are refused and clean up.
    final badCases = <Map<String, dynamic>>[
      {'req': 'r31-off-neg', 'name': 'off-neg.txt', 'offset': -1, 'total': 1},
      {'req': 'r31-off-str', 'name': 'off-str.txt', 'offset': '0', 'total': 1},
      {'req': 'r31-off-huge', 'name': 'off-huge.txt', 'offset': 9223372036854775807, 'total': 1},
      {'req': 'r31-total-neg', 'name': 'total-neg.txt', 'offset': 0, 'total': -5},
      {'req': 'r31-total-big', 'name': 'total-big.txt', 'offset': 0, 'total': 536870913},
      {'req': 'r31-total-str', 'name': 'total-str.txt', 'offset': 0, 'total': '1'},
    ];
    for (final c in badCases) {
      await wire.send(NexusMessage.filePush, {
        'req': c['req'], 'name': c['name'], 'offset': c['offset'],
        'data': base64.encode(utf8.encode('X')), 'total': c['total'],
        'done': true, 'overwrite': true,
      });
      expect(await _nextType(wire, c['req'] as String, 'file.error'), isNotNull, reason: '${c['req']}');
      expect(File('${incoming.path}/${c['name']}').existsSync(), isFalse);
    }
    await wire.send(NexusMessage.filePush, {
      'req': 'r31-repeat', 'name': 'repeat.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('A')), 'total': 2,
      'done': false, 'overwrite': true,
    });
    await wire.send(NexusMessage.filePush, {
      'req': 'r31-repeat', 'name': 'repeat.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('B')), 'total': 2,
      'done': false, 'overwrite': true,
    });
    expect(await _nextType(wire, 'r31-repeat', 'file.error'), isNotNull);
    expect(File('${incoming.path}/repeat.txt').existsSync(), isFalse);

    // A different/rebuilt paired peer reusing the same request and destination
    // is refused by the persisted completed key.
    final tmpC = await Directory.systemTemp.createTemp('nexus_r31_store');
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
    final pairC = await meshC.pairWith(
      address: '127.0.0.1', port: h.b.port, code: sessionC.code,
    );
    expect(pairC.ok, isTrue, reason: pairC.error);
    await h.b.setDeviceScopes('r28-c', <PairScope>{PairScope.files}, freshYes: true);
    final codeC = sessionC.code.trim().toUpperCase();
    final wireC = await _wire(portB, codeC, 'r28-c', 'r28-phone');
    addTearDown(wireC.destroy);
    await wire.send(NexusMessage.filePush, {
      'req': 'r31-shared', 'name': 'shared.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('one')), 'total': 3,
      'done': true, 'overwrite': true,
    });
    expect(await _nextType(wire, 'r31-shared', 'file.push.ack'), isNotNull);
    await wireC.send(NexusMessage.filePush, {
      'req': 'r31-shared', 'name': 'shared.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('evil')), 'total': 4,
      'done': true, 'overwrite': true,
    });
    final rebuilt = await _nextType(wireC, 'r31-shared', 'file.error');
    expect(rebuilt, isNotNull);
    expect('${rebuilt!['payload']?['message']}', contains('already finished'));
    expect(File('${incoming.path}/shared.txt').readAsStringSync(), 'one');

    // Full completed list for a fresh folder refuses a legitimate new push
    // cleanly with no file or temp left.
    final other = Directory('${servedB.path}/other')..createSync(recursive: true);
    final otherTmp = Directory('${other.path}/.nexus-tmp')..createSync(recursive: true);
    final receipts = <String, String>{};
    for (int i = 0; i < 4096; i++) {
      receipts['${other.path}/f$i.txt\u0000r31-fill-$i'] = 'r28-c';
    }
    File('${otherTmp.path}/.nexus-receipts.json').writeAsStringSync(jsonEncode(receipts));
    await wireC.send(NexusMessage.filePush, {
      'req': 'r31-overcap', 'name': 'overcap.txt',
      'destination': '${other.path}/overcap.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('x')), 'total': 1,
      'done': true, 'overwrite': true,
    });
    final overcap = await _nextType(wireC, 'r31-overcap', 'file.error');
    expect(overcap, isNotNull);
    expect('${overcap!['payload']?['message']}'.toLowerCase(), contains('too many'));
    expect(File('${other.path}/overcap.txt').existsSync(), isFalse);
    expect(otherTmp.listSync().whereType<Directory>(), isEmpty);

    // Full open-push table: four open pushes allowed, fifth refused, first can
    // still finish, and the refused request can be retried once a slot frees.
    for (int i = 0; i < 4; i++) {
      await wire.send(NexusMessage.filePush, {
        'req': 'r31-open-$i', 'name': 'open-$i.txt', 'offset': 0,
        'data': base64.encode(utf8.encode('A')), 'total': 2,
        'done': false, 'overwrite': true,
      });
    }
    await wire.send(NexusMessage.filePush, {
      'req': 'r31-open-4', 'name': 'open-4.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('A')), 'total': 1,
      'done': true, 'overwrite': true,
    });
    final full = await _nextType(wire, 'r31-open-4', 'file.error');
    expect(full, isNotNull);
    expect('${full!['payload']?['message']}', contains('Too many'));
    expect(File('${incoming.path}/open-4.txt').existsSync(), isFalse);
    await wire.send(NexusMessage.filePush, {
      'req': 'r31-open-0', 'name': 'open-0.txt', 'offset': 1,
      'data': base64.encode(utf8.encode('B')), 'total': 2,
      'done': true, 'overwrite': true,
    });
    expect(await _nextType(wire, 'r31-open-0', 'file.push.ack'), isNotNull);
    expect(File('${incoming.path}/open-0.txt').readAsStringSync(), 'AB');
    for (int i = 1; i < 4; i++) {
      await wire.send(NexusMessage.filePush, {
        'req': 'r31-open-$i', 'name': 'open-$i.txt', 'offset': 1,
        'data': base64.encode(utf8.encode('B')), 'total': 2,
        'done': true, 'overwrite': true,
      });
      expect(await _nextType(wire, 'r31-open-$i', 'file.push.ack'), isNotNull);
    }
    await wire.send(NexusMessage.filePush, {
      'req': 'r31-open-4', 'name': 'open-4.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('A')), 'total': 1,
      'done': true, 'overwrite': true,
    });
    expect(await _nextType(wire, 'r31-open-4', 'file.push.ack'), isNotNull);

    // Failed rename keeps the old file and leaves no temp subdir.
    File('${incoming.path}/rename.txt').writeAsStringSync('old');
    await wire.send(NexusMessage.filePush, {
      'req': 'r31-rename', 'name': 'rename.txt', 'offset': 0,
      'data': base64.encode(utf8.encode('new')), 'total': 3,
      'done': false, 'overwrite': true,
    });
    // Wait until the first chunk has created the temp file before locking dir.
    var ready = false;
    for (int i = 0; i < 50; i++) {
      final dirs = tmpDir.listSync().whereType<Directory>().where(
        (d) => File('${d.path}/part.nexus-part').existsSync(),
      );
      if (dirs.isNotEmpty) { ready = true; break; }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(ready, isTrue);
    await Process.run('chmod', ['0555', incoming.path]);
    addTearDown(() async {
      await Process.run('chmod', ['0755', incoming.path]);
    });
    await wire.send(NexusMessage.filePush, {
      'req': 'r31-rename', 'name': 'rename.txt', 'offset': 3,
      'data': base64.encode(utf8.encode('')), 'total': 3,
      'done': true, 'overwrite': true,
    });
    final renameErr = await _nextType(wire, 'r31-rename', 'file.error');
    expect(renameErr, isNotNull);
    await Process.run('chmod', ['0755', incoming.path]);
    expect(File('${incoming.path}/rename.txt').readAsStringSync(), 'old');
    expect(
      tmpDir.listSync().whereType<Directory>().where(
        (d) => d.path != mixed.path && File('${d.path}/part.nexus-part').existsSync(),
      ),
      isEmpty,
    );
  }, timeout: const Timeout(Duration(seconds: 120)));
}
