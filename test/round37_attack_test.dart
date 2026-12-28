// Round 37 attack tests: the network between devices, discovery spoofing and
// untrusted display identities, the Dart file-link nonce order, and the vision
// answer staying on-device.
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/link_tls.dart';
import 'package:nexus/core/ml_vision_service.dart';
import 'package:nexus/core/on_device_ai_service.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/discovery.dart';
import 'package:nexus/mesh/file_transfer_service.dart';
import 'package:nexus/mesh/mesh_service.dart';

Future<int> _ownPort() async {
  final RawDatagramSocket probe =
      await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
  final int port = probe.port;
  probe.close();
  return port;
}

Future<void> _waitFor(
  bool Function() check, {
  Duration limit = const Duration(seconds: 3),
}) async {
  final DateTime deadline = DateTime.now().add(limit);
  while (!check() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  return;
}

void main() {
  test('device names and platform tokens are stripped, bounded and safe', () {
    expect(sanitizeDeviceName(' \u202eEvil\u200b\nPC '), 'Evil PC');
    expect(sanitizeDeviceName('x' * 80), hasLength(24));
    expect(sanitizePlatformToken('LINUX\n'), 'linux');
    expect(sanitizePlatformToken('Android\u202eEvil'), 'other');
    expect(sanitizePlatformToken(''), 'other');
  });

  test('discovery sanitizes a peer announcement and rejects invalid ports',
      () async {
    final List<DiscoveredDevice> heard = <DiscoveredDevice>[];
    final DiscoveryService service = DiscoveryService(
      identity: DeviceInfo(
        id: 'r37-discovery-device',
        name: 'Round 37 phone',
        platform: 'android',
      ),
      onDiscovered: heard.add,
      port: await _ownPort(),
    );
    await service.start();
    addTearDown(service.stop);

    final int port = service.status.boundPort!;
    final RawDatagramSocket sender =
        await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(sender.close);
    sender.send(
      utf8.encode(
        jsonEncode(<String, Object?>{
          'v': 1,
          'id': 'r37-peer',
          'name': 'Evil\u202e\n\u200bPC',
          'platform': 'LINUX\u202e',
          'port': 51820,
        }),
      ),
      InternetAddress.loopbackIPv4,
      port,
    );
    sender.send(
      utf8.encode(
        jsonEncode(<String, Object?>{
          'v': 1,
          'id': 'r37-bad-port',
          'name': 'Bad port',
          'platform': 'linux',
          'port': 70000,
        }),
      ),
      InternetAddress.loopbackIPv4,
      port,
    );
    await _waitFor(() => heard.any((DiscoveredDevice d) => d.id == 'r37-peer'));

    final DiscoveredDevice peer = heard.firstWhere(
      (DiscoveredDevice d) => d.id == 'r37-peer',
    );
    expect(peer.name, 'Evil PC');
    expect(peer.platform, 'linux');
    expect(peer.name.contains('\u202e'), isFalse);
    expect(peer.name.contains('\u200b'), isFalse);
    expect(
      heard.where((DiscoveredDevice d) => d.id == 'r37-bad-port'),
      isEmpty,
    );
  });

  test('a paired id announced from another address is ignored by the mesh',
      () async {
    final Directory tmp =
        Directory.systemTemp.createTempSync('nexus-r37-mesh-');
    final NexusStore store = NexusStore(explicitPath: '${tmp.path}/state.json');
    store.upsertPaired(<String, dynamic>{
      'id': 'phone-paired',
      'name': 'Phone',
      'platform': 'android',
      'address': '10.0.0.5',
      'port': 51820,
    });
    final MeshService mesh = MeshService(
      identity: DeviceInfo(
        id: 'pc-r37',
        name: 'Round 37 PC',
        platform: 'linux',
      ),
      store: store,
    );
    addTearDown(() async {
      await mesh.stop();
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final DateTime now = DateTime.now();

    mesh.debugDiscoveryHeard(
      DiscoveredDevice(
        id: 'phone-paired',
        name: 'Fake\nPC',
        platform: 'linux',
        address: '10.9.9.9',
        port: 51820,
        lastSeen: now,
      ),
    );
    expect(
      mesh.nearbyDevices.where((DiscoveredDevice d) => d.id == 'phone-paired'),
      isEmpty,
      reason: 'a stranger must not paint a paired device online elsewhere',
    );

    mesh.debugDiscoveryHeard(
      DiscoveredDevice(
        id: 'phone-paired',
        name: 'Phone\u202e\nX',
        platform: 'ANDROID\n',
        address: '10.0.0.5',
        port: 51820,
        lastSeen: now,
      ),
    );
    final DiscoveredDevice row = mesh.nearbyDevices.singleWhere(
      (DiscoveredDevice d) => d.id == 'phone-paired',
    );
    expect(row.name, 'Phone X');
    expect(row.platform, 'android');
  });

  test('Dart file link does not burn a nonce on a bad signature', () async {
    LinkTls.debugUsePlainHttp = true;
    final Directory dir =
        Directory.systemTemp.createTempSync('nexus-r37-rx-');
    const String token = 'r37-token-0123456789';
    final FileTransferService rx = FileTransferService(
      port: 0,
      directory: () async => dir,
      token: token,
    );
    await rx.start();
    addTearDown(() async {
      await rx.stop();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
      LinkTls.debugUsePlainHttp = false;
    });
    expect(rx.running, isTrue, reason: rx.problem ?? 'no problem said');

    final HttpClient client = HttpClient();
    addTearDown(() => client.close(force: true));
    final HttpClientRequest helloReq = await client.getUrl(
      Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: rx.boundPort,
        path: kNexusHelloPath,
      ),
    );
    final HttpClientResponse helloResp = await helloReq.close();
    final Map<String, dynamic> hello =
        jsonDecode(await utf8.decoder.bind(helloResp).join())
            as Map<String, dynamic>;
    final String nonce = hello['nonce'] as String;

    final List<int> bytes = utf8.encode('round 37');
    const String senderId = 'sender-device-0001';
    rx.peerNameLookup = (String id) => id == senderId ? 'Sender' : null;
    const String filename = 'note.txt';
    Future<int> post(String signature) async {
      final HttpClientRequest request = await client.postUrl(
        Uri(
          scheme: 'http',
          host: '127.0.0.1',
          port: rx.boundPort,
          path: kNexusFilePath,
        ),
      );
      request.headers
        ..set(kHeaderDevice, senderId)
        ..set(kHeaderName, 'Sender')
        ..set(kHeaderNonce, nonce)
        ..set(kHeaderSignature, signature)
        ..set(kHeaderFilename, filename)
        ..set(kHeaderSize, '${bytes.length}');
      request.contentLength = bytes.length;
      request.add(bytes);
      final HttpClientResponse response = await request.close();
      await response.drain<void>();
      return response.statusCode;
    }

    expect(await post('bad-signature'), HttpStatus.unauthorized);
    final Mac mac = await Hmac.sha256().calculateMac(
      utf8.encode(
        transferSignaturePayload(
          senderId: senderId,
          nonce: nonce,
          filename: filename,
          size: bytes.length,
        ),
      ),
      secretKey: SecretKey(utf8.encode(token)),
    );
    final String good = base64Encode(mac.bytes);
    expect(await post(good), HttpStatus.ok);
    expect(await post(good), HttpStatus.unauthorized);
    expect(rx.received, hasLength(1));
  });

  test('vision brain stays on-device and never falls back to the PC model', () {
    expect(MlVisionService.debugDefaultVisionBrain, isA<OnDeviceAiService>());
  });
}
