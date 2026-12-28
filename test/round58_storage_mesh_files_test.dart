// Round 58 Job 2: storage attacks on the Flutter mesh file link.
// Real paired meshes, real files and real sockets on loopback/free ports.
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

MeshService _mesh(NexusStore store, String id, String root) => MeshService(
  identity: DeviceInfo(id: id, name: id, platform: 'linux'),
  store: store,
  clipboard: _FakeClipboard(),
  fileRoot: root,
  onlineWindow: const Duration(seconds: 3),
  visibleWindow: const Duration(seconds: 3),
  heartbeatInterval: const Duration(seconds: 1),
  connectTimeout: const Duration(milliseconds: 500),
);

class _Pair {
  _Pair(this.a, this.b, this.code);
  final MeshService a;
  final MeshService b;
  final String code;
  Future<void> stop() async {
    await a.stop();
    await b.stop();
  }
}

Future<_Pair> _pairAt(
  Directory base, {
  required String rootA,
  required String rootB,
  String aId = 'r58-pc',
  String bId = 'r58-phone',
}) async {
  final NexusStore sa = NexusStore(explicitPath: '${base.path}/a.json');
  final NexusStore sb = NexusStore(explicitPath: '${base.path}/b.json');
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
  final MeshService a = _mesh(sa, aId, rootA);
  final MeshService b = _mesh(sb, bId, rootB);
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
  return _Pair(a, b, session.code.trim().toUpperCase());
}

Future<MeshService> _addDevice(
  Directory base,
  MeshService host,
  String hostId,
  String newId,
  String root,
  String storeFile,
) async {
  final NexusStore s = NexusStore(explicitPath: '${base.path}/$storeFile');
  await s.load();
  s.port = await _freePort();
  s.pairingEnabled = true;
  s.fileShare = true;
  await s.save();
  final MeshService m = _mesh(s, newId, root);
  await m.start();
  final PairingSession session = host.beginPairing();
  final PairResult result = await m.pairWith(
    address: '127.0.0.1',
    port: host.port,
    code: session.code,
  );
  expect(result.ok, isTrue, reason: result.error);
  await host.setDeviceScopes(newId, <PairScope>{PairScope.files}, freshYes: true);
  await m.setDeviceScopes(hostId, <PairScope>{PairScope.files}, freshYes: true);
  return m;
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

  Future<Map<String, dynamic>?> next({
    Duration timeout = const Duration(seconds: 4),
  }) async {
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
  final Socket socket = await Socket.connect(
    '127.0.0.1',
    port,
    timeout: const Duration(seconds: 2),
  );
  return _Wire(socket, key, from, to);
}

Future<Map<String, dynamic>?> _nextWithReq(
  _Wire wire,
  String req, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final DateTime end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    final Map<String, dynamic>? msg = await wire.next(
      timeout: end.difference(DateTime.now()),
    );
    if (msg == null) return null;
    if (msg['payload']?['req'] == req) return msg;
  }
  return null;
}

Future<Map<String, dynamic>?> _pushRaw(
  _Wire wire, {
  required String req,
  required String name,
  required String text,
  String? destination,
  bool overwrite = true,
}) async {
  final bytes = utf8.encode(text);
  await wire.send(NexusMessage.filePush, <String, dynamic>{
    'req': req,
    'name': name,
    if (destination != null) 'destination': destination,
    'offset': 0,
    'data': base64.encode(bytes),
    'total': bytes.length,
    'done': true,
    'overwrite': overwrite,
  });
  return _nextWithReq(wire, req);
}

Future<void> _removeDir(Directory dir) async {
  for (var i = 0; i < 20; i++) {
    try {
      if (dir.existsSync()) await dir.delete(recursive: true);
      return;
    } catch (_) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
}

Future<void> _removeDirLater(Directory dir) async {
  // Mesh.stop can trigger a last store save; let it land, then remove any
  // folder it recreated.
  await Future<void>.delayed(const Duration(milliseconds: 350));
  await _removeDir(dir);
  await Future<void>.delayed(const Duration(milliseconds: 150));
  if (dir.existsSync()) await _removeDir(dir);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SecureSecrets.setStoreForTesting(MemorySecretStore()));
  tearDown(() => debugMeshFileChunkWriteHook = null);

  test('path, symlink, hardlink, FIFO and device attacks never touch outside files', () async {
    final Directory base = await Directory.systemTemp.createTemp(
      'nexus_r58_mesh_a',
    );
    final Directory rootA = Directory('${base.path}/servedA')..createSync();
    final Directory rootB = Directory('${base.path}/servedB')..createSync();
    final Directory outside = Directory('${base.path}/outside')..createSync();
    final File victim = File('${outside.path}/victim.txt')
      ..writeAsStringSync('VICTIM');
    final File normal = File('${rootB.path}/normal.txt')
      ..writeAsStringSync('normal');
    final _Pair h = await _pairAt(base, rootA: rootA.path, rootB: rootB.path);
    addTearDown(() async {
      await h.stop();
      await _removeDirLater(base);
    });
    final PairedDevice peerB = h.a.pairedDevices.single;
    final _Wire wire = await _wire(h.b.port, h.code, 'r58-pc', 'r58-phone');
    addTearDown(wire.destroy);

    // Peer-supplied names and paths with traversal/absolute escape.
    for (final String badName in <String>[
      '../evil.txt',
      '/tmp/evil.txt',
      'a/b',
      '..',
    ]) {
      final Map<String, dynamic>? r = await _pushRaw(
        wire,
        req: 'bad-${badName.hashCode}',
        name: badName,
        text: 'evil',
      );
      expect(r?['type'], NexusMessage.fileError, reason: badName);
    }
    expect(File('${base.path}/evil.txt').existsSync(), isFalse);
    expect(File('/tmp/evil.txt').existsSync(), isFalse);
    expect(Directory('${rootB.path}/Nexus Incoming').existsSync(), isFalse);

    final Map<String, dynamic>? escape = await _pushRaw(
      wire,
      req: 'escape',
      name: 'escaped.txt',
      destination: '${rootB.path}/../escaped.txt',
      text: 'evil',
    );
    expect(escape?['type'], NexusMessage.fileError);
    expect(File('${base.path}/escaped.txt').existsSync(), isFalse);

    final Map<String, dynamic>? abs = await _pushRaw(
      wire,
      req: 'abs',
      name: 'abs.txt',
      destination: '${outside.path}/abs.txt',
      text: 'evil',
    );
    expect(abs?['type'], NexusMessage.fileError);
    expect(File('${outside.path}/abs.txt').existsSync(), isFalse);

    if (Platform.isLinux || Platform.isMacOS) {
      // A symlinked folder with a missing child: the old code skipped the
      // containment check because File(destination).parent did not exist.
      final Link dirLink = Link('${rootB.path}/linkdir');
      await dirLink.create(outside.path);
      final Map<String, dynamic>? through = await _pushRaw(
        wire,
        req: 'through-link',
        name: 'evil2.txt',
        destination: '${rootB.path}/linkdir/newsub/evil2.txt',
        text: 'evil',
      );
      expect(through?['type'], NexusMessage.fileError);
      expect(Directory('${outside.path}/newsub').existsSync(), isFalse);
      expect(victim.readAsStringSync(), 'VICTIM');

      final Link fileLink = Link('${rootB.path}/link.txt');
      await fileLink.create(victim.path);
      final File hard = File('${rootB.path}/hard.txt');
      final ProcessResult ln = await Process.run('ln', <String>[
        victim.path,
        hard.path,
      ]);
      expect(ln.exitCode, 0);
      final File fifo = File('${rootB.path}/pipe.fifo');
      final ProcessResult mk = await Process.run('mkfifo', <String>[fifo.path]);
      expect(mk.exitCode, 0);

      // Existing link, hardlink and FIFO destinations are refused even with
      // overwrite true, and none of them follows or blocks.
      for (final String p in <String>[fileLink.path, hard.path, fifo.path]) {
        final Map<String, dynamic>? r = await _pushRaw(
          wire,
          req: 'overwrite-${p.hashCode}',
          name: 'x.txt',
          destination: p,
          text: 'EVIL',
        );
        expect(r?['type'], NexusMessage.fileError, reason: p);
        expect(victim.readAsStringSync(), 'VICTIM');
      }
      expect(
        FileSystemEntity.typeSync(fileLink.path, followLinks: false),
        FileSystemEntityType.link,
      );
      expect(fifo.existsSync(), isTrue);

      // Reading, copying, renaming and deleting those entries is refused
      // without hanging or touching the outside victim.
      final File? pulledLink = await h.a
          .pullRemoteFile(
            peerB,
            fileLink.path,
            savePath: '${base.path}/pull-link.txt',
          )
          .timeout(const Duration(seconds: 5));
      expect(pulledLink, isNull);
      final File? pulledHard = await h.a
          .pullRemoteFile(
            peerB,
            hard.path,
            savePath: '${base.path}/pull-hard.txt',
          )
          .timeout(const Duration(seconds: 5));
      expect(pulledHard, isNull);
      final File? pulledFifo = await h.a
          .pullRemoteFile(
            peerB,
            fifo.path,
            savePath: '${base.path}/pull-fifo.txt',
          )
          .timeout(const Duration(seconds: 5));
      expect(pulledFifo, isNull);
      for (final String p in <String>[fileLink.path, hard.path, fifo.path]) {
        expect(
          await h.a.operateRemoteFile(
            peerB,
            operation: 'copy',
            source: p,
            destination: '${rootB.path}/copy.txt',
          ),
          isNull,
        );
        expect(await h.a.deleteRemoteFile(peerB, p), isFalse);
      }
      expect(victim.readAsStringSync(), 'VICTIM');
      expect(File('${rootB.path}/copy.txt').existsSync(), isFalse);

      // The listing hides links, hardlinks and special files.
      final List<FileEntry>? listed = await h.a.listRemoteFiles(
        peerB,
        rootB.path,
      );
      expect(listed, isNotNull);
      final Set<String> names = listed!.map((FileEntry e) => e.name).toSet();
      expect(names, contains('normal.txt'));
      expect(names, isNot(contains('link.txt')));
      expect(names, isNot(contains('hard.txt')));
      expect(names, isNot(contains('pipe.fifo')));

      // A symlink/hardlink/FIFO or symlinked parent chosen as the local save
      // path is refused; the victim outside is untouched.
      final Link saveLink = Link('${base.path}/save-link.txt');
      await saveLink.create(victim.path);
      final File saveHard = File('${base.path}/save-hard.txt');
      await Process.run('ln', <String>[victim.path, saveHard.path]);
      final File saveFifo = File('${base.path}/save-fifo');
      await Process.run('mkfifo', <String>[saveFifo.path]);
      final Link saveDirLink = Link('${base.path}/savedir');
      await saveDirLink.create(outside.path);
      for (final String p in <String>[
        saveLink.path,
        saveHard.path,
        saveFifo.path,
        '${saveDirLink.path}/new.txt',
      ]) {
        final File? r = await h.a
            .pullRemoteFile(peerB, normal.path, savePath: p)
            .timeout(const Duration(seconds: 5));
        expect(r, isNull, reason: p);
        expect(victim.readAsStringSync(), 'VICTIM', reason: p);
      }
      expect(File('${outside.path}/new.txt').existsSync(), isFalse);

      // Direct device path is outside the served root and refused.
      final Map<String, dynamic>? dev = await _pushRaw(
        wire,
        req: 'device',
        name: 'null',
        destination: '/dev/null',
        text: 'x',
      );
      expect(dev?['type'], NexusMessage.fileError);
    }
    expect(normal.readAsStringSync(), 'normal');
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('sizes, concurrent writers, delete during write and full disk keep store valid', () async {
    final Directory base = await Directory.systemTemp.createTemp(
      'nexus_r58_mesh_b',
    );
    final Directory rootA = Directory('${base.path}/servedA')..createSync();
    final Directory rootC = Directory('${base.path}/servedC')..createSync();
    final Directory rootB = Directory('${base.path}/servedB')..createSync();
    final File zero = File('${rootA.path}/zero.bin')..writeAsBytesSync(<int>[]);
    final File one = File('${rootA.path}/one.bin')..writeAsBytesSync(<int>[7]);
    final File sameA = File('${rootA.path}/same.txt')
      ..writeAsStringSync('from A');
    final File sameC = File('${rootC.path}/same.txt')
      ..writeAsStringSync('from C');
    final _Pair h = await _pairAt(base, rootA: rootA.path, rootB: rootB.path);
    final MeshService c = await _addDevice(
      base,
      h.b,
      'r58-phone',
      'r58-other',
      rootC.path,
      'c.json',
    );
    addTearDown(() async {
      await c.stop();
      await h.stop();
      debugMeshFileChunkWriteHook = null;
      await _removeDirLater(base);
    });
    final PairedDevice peerB = h.a.pairedDevices.single;
    final Directory incoming = Directory('${rootB.path}/Nexus Incoming');

    // 0 and 1 byte files complete both ways.
    final String? zSaved = await h.a.pushLocalFile(peerB, zero.path);
    expect(zSaved, isNotNull, reason: h.a.lastFileError);
    expect(File(zSaved!).lengthSync(), 0);
    final String? oSaved = await h.a.pushLocalFile(peerB, one.path);
    expect(oSaved, isNotNull, reason: h.a.lastFileError);
    expect(File(oSaved!).readAsBytesSync(), <int>[7]);
    final File? zPull = await h.a.pullRemoteFile(
      peerB,
      zSaved,
      savePath: '${base.path}/zero-down.bin',
    );
    expect(zPull, isNotNull, reason: h.a.lastFileError);
    expect(zPull!.lengthSync(), 0);
    final File? oPull = await h.a.pullRemoteFile(
      peerB,
      oSaved,
      savePath: '${base.path}/one-down.bin',
    );
    expect(oPull, isNotNull, reason: h.a.lastFileError);
    expect(oPull!.readAsBytesSync(), <int>[7]);

    // Huge push is refused and huge pull is refused before reading it out.
    final _Wire wire = await _wire(h.b.port, h.code, 'r58-pc', 'r58-phone');
    addTearDown(wire.destroy);
    final Map<String, dynamic>? hugePush = await _pushRaw(
      wire,
      req: 'huge-push',
      name: 'huge.bin',
      destination: '${rootB.path}/huge-push.bin',
      text: 'x',
    );
    expect(hugePush, isNotNull);
    // Replace the small total with an oversized one: the chunk itself is small,
    // so use a raw frame with the claimed huge total.
    await wire.send(NexusMessage.filePush, <String, dynamic>{
      'req': 'huge-total',
      'name': 'huge.bin',
      'offset': 0,
      'data': base64.encode(<int>[1]),
      'total': 513 * 1024 * 1024,
      'done': false,
      'overwrite': true,
    });
    final Map<String, dynamic>? hugeErr = await _nextWithReq(
      wire,
      'huge-total',
    );
    expect(hugeErr?['type'], NexusMessage.fileError);
    expect(File('${rootB.path}/Nexus Incoming/huge.bin').existsSync(), isFalse);
    final File sparseHuge = File('${rootB.path}/huge-source.bin');
    final RandomAccessFile raf = sparseHuge.openSync(mode: FileMode.write);
    raf.truncateSync(513 * 1024 * 1024);
    raf.closeSync();
    final File? hugePull = await h.a
        .pullRemoteFile(
          peerB,
          sparseHuge.path,
          savePath: '${base.path}/huge-down.bin',
        )
        .timeout(const Duration(seconds: 8));
    expect(hugePull, isNull);
    expect(h.a.lastFileError, contains('too large'));
    expect(File('${base.path}/huge-down.bin').existsSync(), isFalse);
    sparseHuge.deleteSync();

    // Two devices write the same default incoming name at once: both arrive,
    // one under a conflict name; neither is lost.
    final List<String?> saved = await Future.wait(<Future<String?>>[
      h.a.pushLocalFile(peerB, sameA.path),
      c.pushLocalFile(peerB, sameC.path),
    ]);
    expect(saved[0], isNotNull, reason: h.a.lastFileError);
    expect(saved[1], isNotNull, reason: c.lastFileError);
    expect(saved[0], isNot(saved[1]));
    final Set<String> contents = saved
        .map((String? p) => File(p!).readAsStringSync())
        .toSet();
    expect(contents, <String>{'from A', 'from C'});

    // One device deletes the old visible file while the other is still
    // writing a replacement: the write completes whole, with no partial file.
    final File delWhile = File('${incoming.path}/delwhile.bin')
      ..writeAsStringSync('old');
    await wire.send(NexusMessage.filePush, <String, dynamic>{
      'req': 'delw',
      'name': 'delwhile.bin',
      'offset': 0,
      'data': base64.encode(utf8.encode('part')),
      'total': 8,
      'done': false,
      'overwrite': true,
    });
    await Future<void>.delayed(const Duration(milliseconds: 80));
    await wire.send(NexusMessage.fileDelete, <String, dynamic>{
      'req': 'del-old',
      'path': delWhile.path,
    });
    final Map<String, dynamic>? delAck = await _nextWithReq(wire, 'del-old');
    expect(delAck?['type'], NexusMessage.fileDeleteAck);
    await wire.send(NexusMessage.filePush, <String, dynamic>{
      'req': 'delw',
      'name': 'delwhile.bin',
      'offset': 4,
      'data': base64.encode(utf8.encode('tail')),
      'total': 8,
      'done': true,
      'overwrite': true,
    });
    final Map<String, dynamic>? delwAck = await _nextWithReq(wire, 'delw');
    expect(delwAck?['type'], NexusMessage.filePushAck);
    expect(
      File('${incoming.path}/delwhile.bin').readAsStringSync(),
      'parttail',
    );
    expect(
      Directory('${incoming.path}/.nexus-tmp')
          .listSync(followLinks: false)
          .whereType<Directory>(),
      isEmpty,
    );

    // Full disk in the middle of a push: existing file stays, no temp or
    // partial visible file, receipt record stays valid, next write succeeds.
    final File keep = File('${incoming.path}/keep.bin')
      ..writeAsStringSync('keep');
    debMeshFullDisk(bool fail) {
      debugMeshFileChunkWriteHook = fail
          ? (String path, int bytes) =>
                throw FileSystemException('No space left on device', path)
          : null;
    }

    debMeshFullDisk(true);
    final File fullSource = File('${rootA.path}/full.bin')
      ..writeAsBytesSync(List<int>.filled(400 * 1024, 3));
    final String? failedPush = await h.a.pushLocalFile(peerB, fullSource.path);
    expect(failedPush, isNull);
    expect(h.a.lastFileError, isNotNull);
    expect(File('${incoming.path}/full.bin').existsSync(), isFalse);
    expect(keep.readAsStringSync(), 'keep');
    final Directory tmpDir = Directory('${incoming.path}/.nexus-tmp');
    expect(
      tmpDir.listSync(followLinks: false).whereType<Directory>(),
      isEmpty,
      reason: 'failed push must clean its temp folder',
    );
    final File receipts = File('${tmpDir.path}/.nexus-receipts.json');
    if (receipts.existsSync()) {
      expect(() => jsonDecode(receipts.readAsStringSync()), returnsNormally);
    }

    // Full disk in the middle of a pull: no partial or temp file remains.
    final File? failedPull = await h.a.pullRemoteFile(
      peerB,
      '${incoming.path}/keep.bin',
      savePath: '${base.path}/full-pull.bin',
    );
    expect(failedPull, isNull);
    expect(File('${base.path}/full-pull.bin').existsSync(), isFalse);
    expect(
      Directory(base.path)
          .listSync()
          .where((e) => e.path.contains('full-pull')),
      isEmpty,
    );
    // Full disk during a remote copy: no partial copy is visible.
    expect(
      await h.a.operateRemoteFile(
        peerB,
        operation: 'copy',
        source: keep.path,
        destination: '${rootB.path}/copy-full.bin',
      ),
      isNull,
    );
    expect(File('${rootB.path}/copy-full.bin').existsSync(), isFalse);
    expect(
      Directory(rootB.path)
          .listSync()
          .where((e) => e.path.contains('copy-full')),
      isEmpty,
    );

    debMeshFullDisk(false);
    expect(await h.a.pushLocalFile(peerB, fullSource.path), isNotNull);
    expect(
      await h.a.pullRemoteFile(
        peerB,
        keep.path,
        savePath: '${base.path}/recovered.bin',
      ),
      isNotNull,
    );
    expect(File('${base.path}/recovered.bin').readAsStringSync(), 'keep');
  }, timeout: const Timeout(Duration(seconds: 120)));

  test('clock changes, same size/time swaps, rename/delete order and reconnect keep data', () async {
    final Directory base = await Directory.systemTemp.createTemp(
      'nexus_r58_mesh_c',
    );
    final Directory rootA = Directory('${base.path}/servedA')..createSync();
    final Directory rootB = Directory('${base.path}/servedB')..createSync();
    final File swap = File('${rootB.path}/swap.txt')..writeAsStringSync('AAAA');
    final DateTime fixedTime = DateTime.utc(2020, 1, 2, 3, 4, 5);
    swap.setLastModifiedSync(fixedTime);
    final _Pair h = await _pairAt(base, rootA: rootA.path, rootB: rootB.path);
    addTearDown(() async {
      await h.stop();
      await _removeDirLater(base);
    });
    final PairedDevice peerB = h.a.pairedDevices.single;

    final File? first = await h.a.pullRemoteFile(
      peerB,
      swap.path,
      savePath: '${base.path}/out.txt',
    );
    expect(first, isNotNull, reason: h.a.lastFileError);
    expect(first!.readAsStringSync(), 'AAAA');

    // Same size and same mtime, different content: the fresh bytes must still
    // arrive (no stale cache keyed on name/size/time).
    swap.writeAsStringSync('BBBB');
    swap.setLastModifiedSync(fixedTime);
    final File? second = await h.a.pullRemoteFile(
      peerB,
      swap.path,
      savePath: '${base.path}/out2.txt',
    );
    expect(second, isNotNull, reason: h.a.lastFileError);
    expect(second!.readAsStringSync(), 'BBBB');

    // A second pull to the same path keeps the old file and lands a conflict
    // copy, not an overwrite.
    final File? conflict = await h.a.pullRemoteFile(
      peerB,
      swap.path,
      savePath: '${base.path}/out.txt',
    );
    expect(conflict, isNotNull, reason: h.a.lastFileError);
    expect(conflict!.path, isNot('${base.path}/out.txt'));
    expect(File('${base.path}/out.txt').readAsStringSync(), 'AAAA');
    expect(conflict.readAsStringSync(), 'BBBB');

    // An old incoming file with a future clock time still does not win over
    // the new push: a conflict copy is kept.
    final Directory incoming = Directory('${rootB.path}/Nexus Incoming')
      ..createSync(recursive: true);
    final File oldClock = File('${incoming.path}/clock.txt')
      ..writeAsStringSync('OLD')
      ..setLastModifiedSync(DateTime.now().add(const Duration(days: 3650)));
    final File newClock = File('${rootA.path}/clock.txt')
      ..writeAsStringSync('NEW');
    final String? savedClock = await h.a.pushLocalFile(peerB, newClock.path);
    expect(savedClock, isNotNull, reason: h.a.lastFileError);
    expect(savedClock, isNot(oldClock.path));
    expect(savedClock, endsWith('clock (1).txt'));
    expect(oldClock.readAsStringSync(), 'OLD');
    expect(File(savedClock!).readAsStringSync(), 'NEW');

    // Rename then a stale delete of the old name: the renamed file survives.
    final File flow = File('${rootB.path}/flow.txt')..writeAsStringSync('FLOW');
    final String? renamed = await h.a.operateRemoteFile(
      peerB,
      operation: 'rename',
      source: flow.path,
      destination: '${rootB.path}/renamed.txt',
    );
    expect(renamed, '${rootB.path}/renamed.txt', reason: h.a.lastFileError);
    expect(await h.a.deleteRemoteFile(peerB, flow.path), isFalse);
    expect(File(renamed!).readAsStringSync(), 'FLOW');

    // Reconnect and try the operations in the wrong order: a late rename of
    // the deleted old name cannot recreate or overwrite the new file, and the
    // delete of the new name removes it cleanly.
    await h.b.stop();
    await h.b.start();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(
      await h.a.operateRemoteFile(
        peerB,
        operation: 'rename',
        source: flow.path,
        destination: '${rootB.path}/renamed.txt',
      ),
      isNull,
    );
    expect(File(renamed).readAsStringSync(), 'FLOW');
    expect(
      await h.a.deleteRemoteFile(peerB, '${rootB.path}/renamed.txt'),
      isTrue,
      reason: h.a.lastFileError,
    );
    expect(File(renamed).existsSync(), isFalse);
    expect(
      await h.a.operateRemoteFile(
        peerB,
        operation: 'rename',
        source: flow.path,
        destination: '${rootB.path}/renamed.txt',
      ),
      isNull,
    );
    expect(File(renamed).existsSync(), isFalse);
  }, timeout: const Timeout(Duration(seconds: 90)));
}
