// Fix 6: with pairing off, the v1 path answers instead of going quiet.
//
// The request already decrypted with the code on screen, which means this
// device can reply with the one thing that is true. Silence was a scanner
// waiting twelve seconds to be told nothing.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/identity.dart';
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
  required String name,
  required NexusStore store,
}) => MeshService(
  identity: DeviceInfo(id: id, name: name, platform: 'linux'),
  store: store,
  clipboard: FakeClipboard(),
  heartbeatInterval: const Duration(seconds: 30),
  connectTimeout: const Duration(seconds: 2),
);

void main() {
  test('a code scanner is told pairing is off, not left waiting', () async {
    final Directory tmp = await Directory.systemTemp.createTemp('nexus_off');
    final NexusStore storeA = NexusStore(explicitPath: '${tmp.path}/a.json')
      ..port = await _freePort()
      ..pairingEnabled = true;
    final NexusStore storeB = NexusStore(explicitPath: '${tmp.path}/b.json')
      ..port = await _freePort()
      ..pairingEnabled = true;
    await storeA.save();
    await storeB.save();

    final MeshService a = _mesh(id: 'off-device-a', name: 'A', store: storeA);
    final MeshService b = _mesh(id: 'off-device-b', name: 'B', store: storeB);
    await a.start();
    await b.start();
    addTearDown(() async {
      await a.stop();
      await b.stop();
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    // A shows a code (v1, the typed one), then the user turns pairing off
    // while the sheet is still open — a real state, and the one where the
    // old code returned without a word.
    final PairingSession session = a.beginPairing();
    storeA.pairingEnabled = false;

    final PairResult result = await b.pairWith(
      address: '127.0.0.1',
      port: storeA.port,
      code: session.code,
    );

    expect(result.ok, isFalse);
    expect(result.error, contains('Pairing is off'),
        reason: 'the scanner has to learn why, not time out');
    expect(a.isPaired('off-device-b'), isFalse);
    expect(b.isPaired('off-device-a'), isFalse);
  });
}
