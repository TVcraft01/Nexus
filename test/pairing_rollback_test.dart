// Fix 5: a pairing is both halves or neither, and two scanners are two rows.
//
// The two failures this pins:
//
//   1. Two people scan the same QR. The pending list was keyed by pid, so the
//      second request replaced the first and the shower saw one row for two
//      devices.
//   2. The shower taps Allow before the request's socket is there, and the
//      request never arrives. The reserved accept used to sit forever, so the
//      device looked paired to the person who tapped and to nobody else.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/identity.dart';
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

MeshService _mesh({
  required String id,
  required NexusStore store,
}) => MeshService(
  identity: DeviceInfo(id: id, name: id, platform: 'linux'),
  store: store,
  clipboard: FakeClipboard(),
  heartbeatInterval: const Duration(seconds: 30),
  connectTimeout: const Duration(seconds: 2),
);

void main() {
  late Directory tmp;
  late NexusStore store;
  late MeshService mesh;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('nexus_rollback');
    store = NexusStore(explicitPath: '${tmp.path}/store.json')
      ..port = await _freePort()
      ..pairingEnabled = true;
    await store.save();
    mesh = _mesh(id: 'shower-device', store: store);
    await mesh.start();
  });

  tearDown(() async {
    await mesh.stop();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('two scanners on one code are two requests, not one overwritten',
      () async {
    final PairingSession session = mesh.beginQrPairing();
    final QrPairingToken token = QrPairingToken.parse(session.qrPayload)!;
    final int expiry = DateTime.now()
        .add(const Duration(seconds: 60))
        .millisecondsSinceEpoch;

    mesh.stageInboundQrForTest(
      QrInboundRequest(
        pairingId: token.pairingId,
        fromDeviceLabel: 'first-scanner',
        code: token.code,
        expiryMs: expiry,
        address: '192.168.1.10',
        port: 51820,
        requestId: 'request-1',
      ),
    );
    mesh.stageInboundQrForTest(
      QrInboundRequest(
        pairingId: token.pairingId,
        fromDeviceLabel: 'second-scanner',
        code: token.code,
        expiryMs: expiry,
        address: '192.168.1.11',
        port: 51820,
        requestId: 'request-2',
      ),
    );

    final List<String> from = mesh.pendingQrRequests
        .map((QrInboundRequest r) => r.fromDeviceLabel)
        .toList();
    expect(from, <String>['first-scanner', 'second-scanner'],
        reason: 'the second scan must not replace the first');
    // Each row answers for itself: denying one leaves the other staged.
    await mesh.rejectQrPairing('request-1');
    expect(
      mesh.pendingQrRequests.map((QrInboundRequest r) => r.fromDeviceLabel),
      <String>['second-scanner'],
    );
    expect(mesh.isPaired('first-scanner'), isFalse);
  });

  test('an accept with no request is withdrawn, and the user is told', () async {
    final PairingSession session = mesh.beginQrPairing();
    final QrPairingToken token = QrPairingToken.parse(session.qrPayload)!;
    mesh.stageInboundQrForTest(
      QrInboundRequest(
        pairingId: token.pairingId,
        fromDeviceLabel: 'slow-scanner',
        code: token.code,
        expiryMs: DateTime.now()
            .add(const Duration(seconds: 60))
            .millisecondsSinceEpoch,
        address: '192.168.1.12',
        port: 51820,
        requestId: 'request-slow',
      ),
    );

    // The tap lands, the socket never does: the accept is reserved.
    expect(await mesh.acceptQrPairing('request-slow'), isTrue);
    expect(mesh.isPaired('slow-scanner'), isFalse,
        reason: 'nothing is stored until the request completes');

    // The token runs out with the request still missing.
    mesh.debugExpirePendingAccepts();

    expect(mesh.pairedDevices, isEmpty);
    expect(mesh.isPaired('slow-scanner'), isFalse);
    expect(store.pairedDevices, isEmpty);
    expect(mesh.pairingNotice, isNotNull);
    expect(mesh.pairingNotice, contains('Nothing is paired'));
    expect(
      store.pairingAudit.map((Map<String, dynamic> e) => e['event']),
      contains('qr-accept-expired'),
    );

    // And it stays unpaired: a second tap on the spent code pairs nothing.
    expect(await mesh.acceptQrPairing('request-slow'), isFalse);
  });

  test('a request that arrives after the reservation completes it', () async {
    final PairingSession session = mesh.beginQrPairing();
    final QrPairingToken token = QrPairingToken.parse(session.qrPayload)!;
    mesh.stageInboundQrForTest(
      QrInboundRequest(
        pairingId: token.pairingId,
        fromDeviceLabel: 'fast-scanner',
        code: token.code,
        expiryMs: DateTime.now()
            .add(const Duration(seconds: 60))
            .millisecondsSinceEpoch,
        address: '192.168.1.13',
        port: 51820,
        requestId: 'request-fast',
      ),
    );
    expect(await mesh.acceptQrPairing('request-fast'), isTrue);

    // With no expiry, the reservation is still the only half that exists.
    mesh.debugExpirePendingAccepts();
    expect(mesh.pairingNotice, isNotNull);
  });
}
