// Fix 4: no pairing id, code or token is written down.
//
// The audit log is persisted and the debug console is captured into bug
// reports, so both are places a pairing secret must never reach. The redactor
// is the rule; the mesh test proves the real flow goes through it.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/pairing_redact.dart';
import 'package:nexus/core/qr_pairing.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/mesh_service.dart';

import 'mesh_test.dart' show FakeClipboard;

Future<int> _freePort() async {
  final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = probe.port;
  await probe.close();
  return port;
}

void main() {
  group('redactPairingDetail', () {
    test('removes pids, codes, nonces and tokens by name', () {
      const String detail =
          'pid=abc123 code=XY12 nonce=n-9 token=pair-secret sid=s-1';
      final String clean = redactPairingDetail(detail);

      for (final String secret in <String>[
        'abc123',
        'XY12',
        'n-9',
        'pair-secret',
        's-1',
      ]) {
        expect(clean, isNot(contains(secret)), reason: secret);
      }
      expect(clean, contains('[redacted]'));
    });

    test('removes a bare long token with no name in front of it', () {
      const String token = 'Zm9vYmFyYmF6cXV4MTIzNDU2Nzg5MGFiY2RlZg';
      expect(redactPairingDetail('pairing $token'), isNot(contains(token)));
    });

    test('keeps the words that are not secrets', () {
      expect(
        redactPairingDetail('qr-accepted by user'),
        'qr-accepted by user',
      );
      expect(redactPairingDetail(''), '');
    });
  });

  test('a real pairing writes no pairing material to the audit log', () async {
    final Directory tmp = await Directory.systemTemp.createTemp('nexus_audit');
    final NexusStore storeA = NexusStore(explicitPath: '${tmp.path}/a.json')
      ..port = await _freePort()
      ..pairingEnabled = true;
    final NexusStore storeB = NexusStore(explicitPath: '${tmp.path}/b.json')
      ..port = await _freePort()
      ..pairingEnabled = true;
    await storeA.save();
    await storeB.save();

    MeshService mesh({
      required String id,
      required String name,
      required NexusStore store,
    }) => MeshService(
      identity: DeviceInfo(id: id, name: name, platform: 'linux'),
      store: store,
      clipboard: FakeClipboard(),
      heartbeatInterval: const Duration(seconds: 30),
      connectTimeout: const Duration(seconds: 3),
    );

    final MeshService a = mesh(id: 'audit-device-a', name: 'A', store: storeA);
    final MeshService b = mesh(id: 'audit-device-b', name: 'B', store: storeB);
    await a.start();
    await b.start();
    addTearDown(() async {
      await a.stop();
      await b.stop();
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    final PairingSession session = a.beginQrPairing();
    final QrPairingToken token = QrPairingToken.parse(session.qrPayload)!;
    final Future<PairResult> request = b.pairWithQr(
      token: token,
      address: '127.0.0.1',
    );
    QrInboundRequest? staged;
    for (var i = 0; i < 100 && staged == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final reqs = a.pendingQrRequests;
      if (reqs.isNotEmpty) staged = reqs.first;
    }
    expect(staged, isNotNull);
    expect(await a.acceptQrPairing(staged!.key), isTrue);
    expect((await request).ok, isTrue);

    // Every detail on both sides, read the way a support engineer would.
    for (final NexusStore store in <NexusStore>[storeA, storeB]) {
      for (final Map<String, dynamic> event in store.pairingAudit) {
        final String detail = (event['detail'] as String?) ?? '';
        expect(detail, isNot(contains('pid=')), reason: event['event']);
        expect(detail, isNot(contains('code=')), reason: event['event']);
        expect(detail, isNot(contains(token.code)), reason: event['event']);
        expect(detail, isNot(contains(token.pairingId)), reason: event['event']);
        expect(detail, isNot(contains('qr:')), reason: event['event']);
      }
    }
    // The events themselves are still there: redaction is not deletion.
    expect(
      storeA.pairingAudit.map((Map<String, dynamic> e) => e['event']),
      containsAll(<String>['qr-shown', 'qr-request-got', 'paired']),
    );
  });
}
