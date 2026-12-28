// Round-six attacks: TLS pinning both directions, fake/plain connections,
// dedicated update signing key, pairing listener throttle and the pairing
// secret vault migration.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/crypto.dart';
import 'package:nexus/core/file_link.dart' show FileSendResult;
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/link_tls.dart';
import 'package:nexus/core/pair_invite.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/core/protocol.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/file_transfer_service.dart';
import 'package:nexus/mesh/mesh_service.dart' as mesh;

class _BrokenSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => throw StateError('keystore broken');
  @override
  Future<void> write(String key, String value) async =>
      throw StateError('keystore broken');
  @override
  Future<void> delete(String key) async =>
      throw StateError('keystore broken');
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

Future<void> _sendFrame(Socket socket, String enc) async {
  socket.add(FrameDecoder.encodeFrame(utf8.encode(jsonEncode({'enc': enc}))));
  await socket.flush();
}

Future<String> _pairFrame({
  required String code,
  required String from,
  String id = 'm1',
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('TLS identity', () {
    test('self-signed cert/key are created 0600 and reload with same pin',
        () async {
      final Directory dir = Directory.systemTemp.createTempSync('nexus_tls_id_');
      try {
        final LinkIdentity first = await LinkIdentity.loadOrCreate(dir);
        expect(first.fingerprint, matches(RegExp(r'^[0-9a-f]{64}$')));
        expect(first.certPem, contains('BEGIN CERTIFICATE'));
        expect(first.keyPem, contains('BEGIN PRIVATE KEY'));
        for (final String name in <String>['link.crt', 'link.key']) {
          final File f = File('${dir.path}/$name');
          final String mode = (f.statSync().mode & 0x1ff).toRadixString(8);
          expect(mode, '600', reason: '$name must be 0600');
        }
        final LinkIdentity reloaded = await LinkIdentity.loadOrCreate(dir);
        expect(reloaded.fingerprint, first.fingerprint);
        final LinkIdentity other = await LinkIdentity.generate();
        expect(other.fingerprint, isNot(first.fingerprint));
        expect(LinkTls.verifyPin(
          base64.decode(first.certPem
              .split('\n')
              .where((String l) => !l.startsWith('-----') && l.isNotEmpty)
              .join()),
          first.fingerprint,
        ), isTrue);
      } finally {
        dir.deleteSync(recursive: true);
      }
    });
  });

  group('TLS file link', () {
    late Directory root;
    late Directory rx;
    late FileTransferService receiver;
    late FileTransferService sender;
    late String senderId;

    PairedDevice deviceFor({
      required String token,
      String? pin,
    }) => PairedDevice(
      id: 'phone-receiver',
      name: 'Receiver',
      publicKey: 'key',
      addresses: const <String>['127.0.0.1'],
      port: receiver.boundPort,
      code: token,
      linkCertFingerprint: pin ?? receiver.certFingerprint,
    );

    setUp(() async {
      root = Directory.systemTemp.createTempSync('nexus_tls_link_');
      rx = Directory('${root.path}/rx')..createSync();
      senderId = 'phone-sender';
      PairIdentity.override = () => PairIdentity(
        name: 'Sender phone',
        id: senderId,
        publicKey: 'pk',
        addresses: const <String>['127.0.0.1'],
        platform: 'android',
      );
      receiver = FileTransferService(
        port: 0,
        directory: () async => rx,
        token: 'receiver-token',
      );
      receiver.peerNameLookup = (String id) =>
          id == senderId ? 'Sender phone' : null;
      sender = FileTransferService(
        port: 0,
        directory: () async => Directory('${root.path}/tx'),
        token: 'sender-token',
      );
      await receiver.start();
      await sender.start();
      expect(receiver.certFingerprint, hasLength(64));
    });

    tearDown(() async {
      PairIdentity.override = null;
      await sender.stop();
      await receiver.stop();
      if (root.existsSync()) root.deleteSync(recursive: true);
    });

    test('pinned TLS transfer succeeds in the PC-to-phone direction', () async {
      final File src = File('${root.path}/src.bin')
        ..writeAsBytesSync(List<int>.generate(4096, (int i) => i % 251));
      final Future<ReceivedFile> arriving = receiver.incoming.first;
      final FileSendResult result = await sender.send(
        path: src.path,
        device: deviceFor(token: 'receiver-token'),
      );
      expect(result.ok, isTrue, reason: result.message);
      final ReceivedFile got = await arriving.timeout(const Duration(seconds: 5));
      expect(File(got.path).readAsBytesSync(), src.readAsBytesSync());
    });

    test('wrong or unknown certificate pin is refused', () async {
      final File src = File('${root.path}/src.bin')
        ..writeAsBytesSync(List<int>.generate(1024, (int i) => i));
      for (final String badPin in <String>['0' * 64, '', 'abc']) {
        final FileSendResult result = await sender.send(
          path: src.path,
          device: deviceFor(token: 'receiver-token', pin: badPin),
        );
        expect(result.ok, isFalse, reason: 'pin "$badPin" must fail');
        expect(result.message, contains('reachable'));
      }
      expect(receiver.received, isEmpty);
    });

    test('plain HTTP to the TLS listener gets no HTTP response', () async {
      final Socket socket = await Socket.connect(
        '127.0.0.1',
        receiver.boundPort,
      );
      socket.add(utf8.encode(
        'GET /nexus/hello HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n',
      ));
      await socket.flush();
      final List<int> out = <int>[];
      try {
        await for (final List<int> chunk in socket.timeout(
          const Duration(milliseconds: 500),
        )) {
          out.addAll(chunk);
        }
      } catch (_) {
        // Timeout or reset is the expected result.
      }
      socket.destroy();
      final String text = latin1.decode(out, allowInvalid: true);
      expect(text, isNot(contains('HTTP/1.1 200')));
      expect(text, isNot(contains('"nonce"')));
      expect(text, isNot(contains('"ok":true')));
    });
  });

  group('pairing secret vault', () {
    late Directory tmp;
    late NexusStore store;

    setUp(() async {
      tmp = Directory.systemTemp.createTempSync('nexus_r6_pairsec_');
      SecureSecrets.setStoreForTesting(MemorySecretStore());
      store = NexusStore(explicitPath: '${tmp.path}/state.json');
      await store.load();
    });

    tearDown(() async {
      SecureSecrets.setStoreForTesting(null);
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('plain pairingSecret migrates to secure storage and is scrubbed',
        () async {
      store.upsertPaired(<String, dynamic>{
        'id': 'pc-a',
        'name': 'PC',
        'platform': 'linux',
        'address': '127.0.0.1',
        'port': 51820,
        'pairingSecret': 'LEGACY-SECRET-1234',
        'transferToken': 'LEGACY-TOKEN-5678',
        'pairingProtocol': 0,
      });
      await store.save();
      final String before = await File('${tmp.path}/state.json').readAsString();
      expect(before, contains('LEGACY-SECRET-1234'));

      await SecureSecrets.migratePeerPairingSecrets(store);
      final String after = await File('${tmp.path}/state.json').readAsString();
      expect(after, isNot(contains('pairingSecret')));
      expect(after, isNot(contains('LEGACY-SECRET-1234')));
      expect(
        (SecureSecrets.store as MemorySecretStore)
            .values[SecureSecrets.keyPeerPairingSecrets],
        contains('LEGACY-SECRET-1234'),
      );
      expect(SecureSecrets.peerPairingSecret('pc-a'), 'LEGACY-SECRET-1234');
    });

    test('no plain fallback: fromJson ignores pairingSecret in JSON', () {
      final mesh.PairedDevice device = mesh.PairedDevice.fromJson(<String, dynamic>{
        'id': 'pc-a',
        'name': 'PC',
        'platform': 'linux',
        'address': '127.0.0.1',
        'port': 51820,
        'pairingSecret': 'PLAIN-ONLY-SECRET',
      });
      expect(device.pairingSecret, isEmpty);
      final Map<String, dynamic> row = device.toJson();
      expect(row.containsKey('pairingSecret'), isFalse);
    });

    test('broken secure store scrubs plain and does not fall back', () async {
      SecureSecrets.setStoreForTesting(_BrokenSecrets());
      store.upsertPaired(<String, dynamic>{
        'id': 'pc-a',
        'name': 'PC',
        'platform': 'linux',
        'address': '127.0.0.1',
        'port': 51820,
        'pairingSecret': 'LEGACY-PLAIN',
      });
      await store.save();
      await SecureSecrets.migratePeerPairingSecrets(store);
      final String text = await File('${tmp.path}/state.json').readAsString();
      expect(text, isNot(contains('LEGACY-PLAIN')));
      expect(SecureSecrets.peerPairingSecret('pc-a'), isEmpty);
    });
  });

  group('phone pairing listener throttle', () {
    late Directory tmp;
    late NexusStore store;
    late mesh.MeshService service;

    setUp(() async {
      tmp = Directory.systemTemp.createTempSync('nexus_r6_throttle_');
      SecureSecrets.setStoreForTesting(MemorySecretStore());
      store = NexusStore(explicitPath: '${tmp.path}/state.json');
      await store.load();
      store.port = await _freePort();
      store.pairingEnabled = true;
      await store.save();
      service = mesh.MeshService(
        identity: DeviceInfo(id: 'phone-r6', name: 'Phone', platform: 'android'),
        store: store,
        connectTimeout: const Duration(milliseconds: 300),
      );
      await service.start();
    });

    tearDown(() async {
      await service.stop();
      SecureSecrets.setStoreForTesting(null);
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('5 wrong codes in 60s block the source for 60s; table is capped',
        () async {
      DateTime now = DateTime(2026, 12, 24, 12, 0, 0);
      service.debugPairNow = () => now;
      final mesh.PairingSession session = service.beginPairing();
      final int port = service.port;

      // Five wrong frames from loopback -> source blocked.
      for (int i = 0; i < 5; i++) {
        final Socket s = await Socket.connect('127.0.0.1', port);
        await _sendFrame(
          s,
          await _pairFrame(
            code: 'WRNG-0000',
            from: 'attacker-$i',
            id: 'wrong-$i',
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 40));
        s.destroy();
      }

      // Correct code from the blocked source is ignored.
      final Socket blocked = await Socket.connect('127.0.0.1', port);
      await _sendFrame(
        blocked,
        await _pairFrame(code: session.code, from: 'good-phone', id: 'good-1'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 350));
      blocked.destroy();
      expect(service.pairedDevices, isEmpty,
          reason: 'blocked source must not pair');

      // After 60s the source is allowed again.
      now = now.add(const Duration(seconds: 61));
      final Socket allowed = await Socket.connect('127.0.0.1', port);
      await _sendFrame(
        allowed,
        await _pairFrame(code: session.code, from: 'good-phone', id: 'good-2'),
      );
      for (int i = 0; i < 20 && service.pairedDevices.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      allowed.destroy();
      expect(service.pairedDevices, isNotEmpty,
          reason: 'source allowed after the 60s block expired');
      expect(service.pairedDevices.first.linkCertFingerprint, 'a' * 64);

      // Source table cap: never grows past 1024 entries.
      for (int i = 0; i < 1100; i++) {
        service.debugPairNoteSourceForTest('10.1.${i ~/ 256}.${i % 256}');
      }
      expect(service.debugPairThrottleCount(), lessThanOrEqualTo(1024));
    });
  });
}
