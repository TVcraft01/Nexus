// Round 52 network parity tests: mesh 51820, discovery 51822 and TLS pins.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/crypto.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/link_tls.dart';
import 'package:nexus/core/protocol.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/discovery.dart';
import 'package:nexus/mesh/mesh_service.dart';

Future<int> _freeTcpPort() async {
  final ServerSocket s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final int p = s.port;
  await s.close();
  return p;
}

Future<int> _freeUdpPort() async {
  final RawDatagramSocket s =
      await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
  final int p = s.port;
  s.close();
  return p;
}

Future<void> _waitFor(bool Function() check,
    {Duration limit = const Duration(seconds: 3)}) async {
  final DateTime end = DateTime.now().add(limit);
  while (!check() && DateTime.now().isBefore(end)) {
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
}

class _FakeClipboard implements ClipboardBackend {
  final List<String> writes = <String>[];
  @override
  Future<String?> readText() async => null;
  @override
  Future<void> writeText(String text) async {
    writes.add(text);
  }
}

Future<void> _cleanupDir(Directory dir) async {
  for (int i = 0; i < 10; i++) {
    try {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 25));
    if (!dir.existsSync()) return;
  }
}

Map<String, dynamic> _ping(String from, String id, int ts) => <String, dynamic>{
      'type': 'ping',
      'from': from,
      'to': 'ignored',
      'payload': <String, dynamic>{
        'name': 'Stranger\u202e',
        'platform': 'ANDROID\u202e',
        'port': 51820,
      },
      'id': id,
      'ts': ts,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SecureSecrets.setStoreForTesting(MemorySecretStore());
  });

  test('frame codec reassembles split frames and refuses oversized prefix/flood',
      () {
    final Uint8List f1 =
        FrameDecoder.encodeFrame(encodeJson(<String, dynamic>{'n': 1}));
    // A one-byte-at-a-time feed returns the frame exactly once.
    final FrameDecoder d2 = FrameDecoder();
    List<Uint8List>? got;
    for (final int b in f1) {
      d2.add(<int>[b]);
      got = d2.takeFrames() ?? got;
    }
    expect(got, hasLength(1));
    expect(d2.failed, isFalse);

    final FrameDecoder big = FrameDecoder();
    big.add(<int>[0x00, 0x10]);
    big.add(<int>[0x00, 0x01]);
    expect(big.takeFrames(), isNull);
    expect(big.failed, isTrue, reason: 'split oversized prefix must fail');

    final FrameDecoder flood = FrameDecoder();
    flood.add(List<int>.filled(FrameDecoder.maxFrameBytes + 1, 0));
    flood.add(List<int>.filled(FrameDecoder.maxFrameBytes + 1, 0));
    expect(flood.failed, isTrue);
  });

  test('plaintext ping needs fresh unique id, valid from and refuses hostile shapes',
      () async {
    final Directory tmp =
        Directory.systemTemp.createTempSync('nexus_r52_mesh_');
    final NexusStore store = NexusStore(explicitPath: '${tmp.path}/state.json');
    await store.load();
    store.port = await _freeTcpPort();
    final MeshService mesh = MeshService(
      identity: DeviceInfo(id: 'r52-pc', name: 'R52', platform: 'linux'),
      store: store,
      clipboard: _FakeClipboard(),
      heartbeatInterval: const Duration(milliseconds: 100),
      connectTimeout: const Duration(milliseconds: 200),
    );
    await mesh.start();
    addTearDown(() async {
      try {
        await mesh.stop();
      } catch (_) {}
      await _cleanupDir(tmp);
    });
    final Socket sock =
        await Socket.connect('127.0.0.1', mesh.port, timeout: const Duration(seconds: 2));
    addTearDown(sock.destroy);
    final List<Map<String, dynamic>> replies = <Map<String, dynamic>>[];
    final FrameDecoder dec = FrameDecoder();
    final Completer<void> closed = Completer<void>();
    sock.listen((List<int> chunk) {
      dec.add(chunk);
      final List<Uint8List>? fs = dec.takeFrames();
      if (fs != null) {
        for (final Uint8List raw in fs) {
          try {
            replies.add(jsonDecode(utf8.decode(raw)) as Map<String, dynamic>);
          } catch (_) {}
        }
      }
    }, onDone: () {
      if (!closed.isCompleted) closed.complete();
    }, onError: (_) {
      if (!closed.isCompleted) closed.complete();
    });
    Future<void> send(Map<String, dynamic> msg) async {
      sock.add(FrameDecoder.encodeFrame(encodeJson(msg)));
      await sock.flush();
    }

    final int now = DateTime.now().millisecondsSinceEpoch;
    final Map<String, dynamic> good = _ping('stranger-r52', 'r52-good-1', now);
    await send(good);
    await _waitFor(() => replies.any((Map<String, dynamic> m) => m['type'] == 'pong'));
    expect(replies.where((m) => m['type'] == 'pong').length, 1);
    expect(mesh.lastHeardAt('stranger-r52'), isNull,
        reason: 'unpaired plaintext ping is heard, not verified');
    for (final DiscoveredDevice d
        in mesh.nearbyDevices.where((DiscoveredDevice d) => d.id == 'stranger-r52')) {
      expect(d.name.contains('\u202e'), isFalse,
          reason: 'untrusted ping name must be sanitized');
      expect(d.platform, isNot(contains('\u202e')));
    }

    // Replay same id: no second pong.
    await send(good);
    // Stale timestamp, invalid id and unknown type: no pong.
    await send(_ping('stranger-r52', 'r52-stale', now - 200000));
    await send(_ping('bad id', 'r52-badfrom', now));
    await send(<String, dynamic>{
      'type': 'mystery',
      'from': 'stranger-r52',
      'id': 'r52-unknown',
      'ts': now,
    });
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(replies.where((m) => m['type'] == 'pong').length, 1);

    // Oversized prefix then normal frame: connection is dropped.
    sock.add(<int>[0x00, 0x10, 0x00, 0x01]);
    await sock.flush();
    await closed.future.timeout(const Duration(seconds: 2));
    expect(closed.isCompleted, isTrue);
  });

  test('empty pairing secret cannot encrypt as a paired peer or forge presence',
      () async {
    final Directory tmp =
        Directory.systemTemp.createTempSync('nexus_r52_empty_');
    final NexusStore store = NexusStore(explicitPath: '${tmp.path}/state.json');
    await store.load();
    store.port = await _freeTcpPort();
    store.upsertPaired(<String, dynamic>{
      'id': 'ghost-r52',
      'name': 'Ghost',
      'platform': 'android',
      'address': '127.0.0.1',
      'port': 51820,
    });
    await store.save();
    final _FakeClipboard clip = _FakeClipboard();
    final MeshService mesh = MeshService(
      identity: DeviceInfo(id: 'r52-pc', name: 'R52', platform: 'linux'),
      store: store,
      clipboard: clip,
      heartbeatInterval: const Duration(milliseconds: 100),
      connectTimeout: const Duration(milliseconds: 200),
    );
    await mesh.start();
    addTearDown(() async {
      try {
        await mesh.stop();
      } catch (_) {}
      await _cleanupDir(tmp);
    });
    expect(mesh.pairedDevices.any((dynamic d) => d.id == 'ghost-r52'), isTrue);

    final Uint8List key = await deriveSessionKey(
      pairingSecret: '',
      myId: 'ghost-r52',
      peerId: mesh.identity.id,
    );
    final String enc = await encryptToB64(
      encodeJson(<String, dynamic>{
        'type': NexusMessage.clipboard,
        'from': 'ghost-r52',
        'to': mesh.identity.id,
        'payload': <String, dynamic>{'text': 'SECRET-CLIP'},
        'id': 'r52-empty-clip',
        'ts': DateTime.now().millisecondsSinceEpoch,
      }),
      key,
    );
    final int now = DateTime.now().millisecondsSinceEpoch;
    final String auth = await presenceTag(
      key: key,
      kind: NexusMessage.ping,
      from: 'ghost-r52',
      id: 'r52-empty-ping',
      ts: now,
    );
    final Map<String, dynamic> forgedPing = <String, dynamic>{
      'type': NexusMessage.ping,
      'from': 'ghost-r52',
      'to': mesh.identity.id,
      'payload': <String, dynamic>{
        'name': 'Ghost',
        'platform': 'android',
        'port': 51820,
        'auth': auth,
      },
      'id': 'r52-empty-ping',
      'ts': now,
    };
    final Socket sock = await Socket.connect('127.0.0.1', mesh.port,
        timeout: const Duration(seconds: 2));
    addTearDown(sock.destroy);
    sock.listen((_) {});
    sock.add(FrameDecoder.encodeFrame(
        encodeJson(<String, dynamic>{'enc': enc})));
    sock.add(FrameDecoder.encodeFrame(encodeJson(forgedPing)));
    await sock.flush();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(clip.writes, isEmpty);
    expect(mesh.lastIncomingClip, isNull);
    expect(mesh.lastHeardAt('ghost-r52'), isNull,
        reason: 'empty-secret presence tag is not proof');
  });

  test('discovery rejects hostile ids/ports and limits one id across sources',
      () async {
    final int port = await _freeUdpPort();
    final List<DiscoveredDevice> heard = <DiscoveredDevice>[];
    final DiscoveryService service = DiscoveryService(
      identity: DeviceInfo(id: 'r52-disc', name: 'Disc', platform: 'linux'),
      onDiscovered: heard.add,
      port: port,
      probeWait: const Duration(milliseconds: 30),
      probeTries: 2,
      repairBackoff: const Duration(milliseconds: 30),
      networkWatchInterval: Duration.zero,
    );
    await service.start();
    addTearDown(service.stop);
    await _waitFor(() => service.status.boundPort == port);

    final RawDatagramSocket s1 =
        await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final RawDatagramSocket s2 =
        await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(s1.close);
    addTearDown(s2.close);
    final List<List<int>> r1 = <List<int>>[];
    final List<List<int>> r2 = <List<int>>[];
    s1.listen((RawSocketEvent e) {
      if (e == RawSocketEvent.read) {
        final Datagram? d = s1.receive();
        if (d != null) r1.add(d.data);
      }
    });
    s2.listen((RawSocketEvent e) {
      if (e == RawSocketEvent.read) {
        final Datagram? d = s2.receive();
        if (d != null) r2.add(d.data);
      }
    });

    void send(RawDatagramSocket s, Map<String, Object?> m) {
      s.send(utf8.encode(jsonEncode(m)), InternetAddress.loopbackIPv4, port);
    }

    // Hostile shapes: no device and no reply.
    for (final Map<String, Object?> bad in <Map<String, Object?>>[
      <String, Object?>{'v': 1, 'id': 'has space', 'port': 51820},
      <String, Object?>{'v': 1, 'id': 'bad\u202eid', 'port': 51820},
      <String, Object?>{'v': 1, 'id': 'bad-port', 'port': 70000},
      <String, Object?>{'v': 1, 'id': 'bad-port2', 'port': -1},
      <String, Object?>{'v': 1, 'id': 'bad-port3', 'port': '51820'},
    ]) {
      send(s1, bad);
    }
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(heard, isEmpty);
    expect(r1, isEmpty);

    // One id from two source addresses within the reply window: only first gets
    // a reply; numeric name/platform are sanitized instead of throwing.
    final Map<String, Object?> good = <String, Object?>{
      'v': 1,
      'id': 'dup-r52',
      'name': 42,
      'platform': 7,
      'port': 51820,
    };
    send(s1, good);
    await _waitFor(() => r1.isNotEmpty);
    send(s2, good);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(heard.where((DiscoveredDevice d) => d.id == 'dup-r52'), isNotEmpty);
    expect(r1, isNotEmpty);
    expect(r2, isEmpty,
        reason: 'same id must not pull a reply from a second source address');
    final DiscoveredDevice d = heard.firstWhere((DiscoveredDevice x) => x.id == 'dup-r52');
    expect(d.name, 'Unknown device');
    expect(d.platform, 'other');
  });

  test('forgotten device does not come back through discovery this session',
      () async {
    final Directory tmp =
        Directory.systemTemp.createTempSync('nexus_r52_forget_');
    final NexusStore store = NexusStore(explicitPath: '${tmp.path}/state.json');
    await store.load();
    store.port = await _freeTcpPort();
    final MeshService mesh = MeshService(
      identity: DeviceInfo(id: 'r52-pc', name: 'R52', platform: 'linux'),
      store: store,
      clipboard: _FakeClipboard(),
      heartbeatInterval: const Duration(seconds: 5),
      connectTimeout: const Duration(milliseconds: 200),
    );
    await mesh.start();
    addTearDown(() async {
      try {
        await mesh.stop();
      } catch (_) {}
      await _cleanupDir(tmp);
    });
    final DateTime now = DateTime.now();
    mesh.debugDiscoveryHeard(DiscoveredDevice(
      id: 'gone-r52',
      name: 'Gone',
      platform: 'android',
      address: '10.2.2.2',
      port: 51820,
      lastSeen: now,
    ));
    expect(mesh.nearbyDevices.any((DiscoveredDevice d) => d.id == 'gone-r52'), isTrue);
    await mesh.forgetDevice('gone-r52');
    expect(mesh.nearbyDevices.any((DiscoveredDevice d) => d.id == 'gone-r52'), isFalse);
    mesh.debugDiscoveryHeard(DiscoveredDevice(
      id: 'gone-r52',
      name: 'Gone',
      platform: 'android',
      address: '10.2.2.2',
      port: 51820,
      lastSeen: DateTime.now(),
    ));
    expect(mesh.nearbyDevices.any((DiscoveredDevice d) => d.id == 'gone-r52'), isFalse,
        reason: 'a forgotten id must stay out of discovery this session');
  });

  test('TLS pin checks and corrupt, mismatched or symlinked identity files',
      () async {
    final LinkIdentity a = await LinkIdentity.generate();
    final LinkIdentity b = await LinkIdentity.generate();
    expect(LinkTls.verifyPin(Uint8List(0), a.fingerprint), isFalse);
    expect(LinkTls.verifyPin(Uint8List(0), ''), isFalse);
    expect(LinkTls.verifyPin(Uint8List(0), 'g' * 64), isFalse);
    expect(LinkTls.verifyPin(Uint8List(0), a.fingerprint.substring(0, 63)), isFalse);

    final Directory dir =
        Directory.systemTemp.createTempSync('nexus_r52_tls_');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    // Mismatched cert/key pair is replaced with a fresh working pair.
    File('${dir.path}/link.crt').writeAsStringSync(a.certPem);
    File('${dir.path}/link.key').writeAsStringSync(b.keyPem);
    final LinkIdentity fixed = await LinkIdentity.loadOrCreate(dir);
    expect(fixed.fingerprint, isNot(a.fingerprint));
    expect(fixed.fingerprint, isNot(b.fingerprint));
    final LinkIdentity again = await LinkIdentity.loadOrCreate(dir);
    expect(again.fingerprint, fixed.fingerprint);

    // Garbage files are replaced, not thrown.
    File('${dir.path}/link.crt').writeAsStringSync('-----BEGIN CERTIFICATE-----\nbad');
    File('${dir.path}/link.key').writeAsStringSync('garbage');
    final LinkIdentity repaired = await LinkIdentity.loadOrCreate(dir);
    expect(repaired.fingerprint, isNot(fixed.fingerprint));

    // Symlinked cert/key are replaced as regular files; target is untouched.
    final Directory linkDir =
        Directory.systemTemp.createTempSync('nexus_r52_tls_link_');
    addTearDown(() {
      if (linkDir.existsSync()) linkDir.deleteSync(recursive: true);
    });
    final File victimCert = File('${linkDir.path}/victim.crt')
      ..writeAsStringSync('VICTIM-CERT');
    final File victimKey = File('${linkDir.path}/victim.key')
      ..writeAsStringSync('VICTIM-KEY');
    Link('${linkDir.path}/link.crt').createSync(victimCert.path);
    Link('${linkDir.path}/link.key').createSync(victimKey.path);
    final LinkIdentity fresh = await LinkIdentity.loadOrCreate(linkDir);
    expect(fresh.fingerprint, hasLength(64));
    expect(victimCert.readAsStringSync(), 'VICTIM-CERT');
    expect(victimKey.readAsStringSync(), 'VICTIM-KEY');
    expect(
      FileSystemEntity.typeSync('${linkDir.path}/link.crt', followLinks: false),
      FileSystemEntityType.file,
    );
    expect(
      FileSystemEntity.typeSync('${linkDir.path}/link.key', followLinks: false),
      FileSystemEntityType.file,
    );
  });
}
