// Fix 2: a control request must be signed, even from a device this shell knows.
//
// The old rule accepted an unsigned ping from a known id, which meant "the id
// in a header is a device we paired" — a claim anything on the network can
// make. This pins the refusal, and pins that a peer which has signed once is
// never accepted unsigned again, including after a restart.
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/mesh/file_transfer_service.dart';
import 'package:nexus/mesh/signed_control_peers.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _receiverToken = 'receiver-token-0123456789';
const String _senderId = 'study-laptop-0000000000000000000001';

Future<FileTransferService> _receiver() async {
  final Directory folder = Directory.systemTemp.createTempSync('nexus-signed-');
  final FileTransferService service = FileTransferService(
    port: 0,
    directory: () async => folder,
    token: _receiverToken,
  );
  await service.start();
  expect(service.running, isTrue, reason: service.problem);
  addTearDown(() async {
    await service.stop();
    if (folder.existsSync()) folder.deleteSync(recursive: true);
  });
  return service;
}

Future<String> _sign(String canonical) async {
  final Mac mac = await Hmac.sha256().calculateMac(
    utf8.encode(canonical),
    secretKey: SecretKey(utf8.encode(_receiverToken)),
  );
  return base64Encode(mac.bytes);
}

/// One hand-built POST, so a test can send exactly the request it means to —
/// including the one with no signature at all.
Future<int> _post(int port, Map<String, String> headers) async {
  final HttpClient client = HttpClient();
  try {
    final HttpClientRequest request = await client.postUrl(
      Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: port,
        path: kNexusPingPath,
      ),
    );
    headers.forEach(request.headers.set);
    request.contentLength = 0;
    final HttpClientResponse response = await request.close();
    await response.drain<void>();
    return response.statusCode;
  } finally {
    client.close(force: true);
  }
}

void main() {
  setUp(() {
    // A fresh signer set per test: the set is persisted on purpose, so one
    // test's signed peer would otherwise lock the next test's anonymous one.
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SignedControlPeers.debugReset();
  });

  tearDown(SignedControlPeers.debugReset);

  test('an unsigned ping from a known device is refused', () async {
    final FileTransferService receiver = await _receiver();
    // The exact situation the old rule accepted: a device this shell knows.
    receiver.peerNameLookup = (String id) => id == _senderId
        ? 'Kitchen tablet'
        : null;

    final int status = await _post(receiver.boundPort, <String, String>{
      kHeaderDevice: _senderId,
      kHeaderName: 'Kitchen tablet',
    });

    expect(status, HttpStatus.unauthorized);
  });

  test('a signed ping is accepted', () async {
    final FileTransferService receiver = await _receiver();
    receiver.peerNameLookup = (String id) =>
        id == _senderId ? 'Kitchen tablet' : null;

    final int ts = DateTime.now().millisecondsSinceEpoch;
    final String signature = await _sign(
      pingSignaturePayload(senderId: _senderId, nonce: 'n-1', ts: ts),
    );

    expect(
      await _post(receiver.boundPort, <String, String>{
        kHeaderDevice: _senderId,
        kHeaderName: 'Kitchen tablet',
        kHeaderNonce: 'n-1',
        kHeaderTimestamp: '$ts',
        kHeaderSignature: signature,
      }),
      HttpStatus.ok,
    );
  });

  test('a peer that signed once cannot fall back, even after a restart',
      () async {
    final FileTransferService first = await _receiver();
    first.peerNameLookup = (String id) => id == _senderId ? 'Kitchen tablet' : null;

    final int ts = DateTime.now().millisecondsSinceEpoch;
    final String signature = await _sign(
      pingSignaturePayload(senderId: _senderId, nonce: 'n-2', ts: ts),
    );
    expect(
      await _post(first.boundPort, <String, String>{
        kHeaderDevice: _senderId,
        kHeaderName: 'Kitchen tablet',
        kHeaderNonce: 'n-2',
        kHeaderTimestamp: '$ts',
        kHeaderSignature: signature,
      }),
      HttpStatus.ok,
    );
    await first.stop();

    // The restart: nothing about the peer is in memory any more.
    SignedControlPeers.debugReset();
    final SignedControlPeers reloaded = SignedControlPeers.instance;
    expect(await reloaded.contains(_senderId), isTrue,
        reason: 'the lock has to be on disk, or a restart unlocks it');

    final FileTransferService second = await _receiver();
    second.peerNameLookup = (String id) =>
        id == _senderId ? 'Kitchen tablet' : null;
    expect(
      await _post(second.boundPort, <String, String>{
        kHeaderDevice: _senderId,
        kHeaderName: 'Kitchen tablet',
      }),
      HttpStatus.unauthorized,
    );
  });
}
