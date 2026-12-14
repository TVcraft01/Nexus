// Removing a device is a revocation, not a local hide.
//
// The fault these tests hold shut: `revokePairing` forgot the row on this
// device and nothing else, so the removed device kept the pairing secret and
// the session key derived from it. It could still read what this device sent
// and its frames still authenticated. A removal now writes the id to a
// revocation list (checked before any decryption) and rotates the salt every
// session and control key is derived with, handing the new salt only to the
// devices that are still paired.
import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/crypto.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/protocol.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/mesh_service.dart';

const String _secretAB = 'secret-device-a-to-b';
const String _secretAC = 'secret-device-a-to-c';

/// The secret `debugNotePairedForTest` writes for a peer it invents.
const String _debugPeerSecret = 'debug-pair-ABCD-2345';

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  final DateTime deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  fail('condition was still false after ${timeout.inSeconds}s');
}

MeshService _mesh(NexusStore store, String id) => MeshService(
  identity: DeviceInfo(id: id, name: id, platform: 'linux'),
  store: store,
  onlineWindow: const Duration(seconds: 1),
  visibleWindow: const Duration(seconds: 1),
  heartbeatInterval: const Duration(seconds: 30),
  connectTimeout: const Duration(milliseconds: 300),
);

/// A paired row in [store], as the handshake would have written it.
Future<void> _pairRow(
  NexusStore store, {
  required String id,
  required String secret,
  required String address,
  required int port,
}) async {
  store.upsertPaired(
    PairedDevice(
      id: id,
      name: id,
      platform: 'linux',
      address: address,
      port: port,
      pairingSecret: secret,
    ).toJson(),
  );
  await store.save();
}

/// A presence ping whose proof is bound to the frame, as a real peer sends it.
Future<Map<String, dynamic>> _ping({
  required MeshService from,
  required List<int> key,
  required String id,
}) async {
  final int ts = DateTime.now().millisecondsSinceEpoch;
  return <String, dynamic>{
    'type': NexusMessage.ping,
    'from': from.identity.id,
    'payload': <String, dynamic>{
      'name': from.identity.name,
      'port': from.store.port,
      'platform': from.identity.platform,
      'brain': false,
      'auth': await presenceTag(
        key: key,
        kind: NexusMessage.ping,
        from: from.identity.id,
        id: id,
        ts: ts,
      ),
    },
    'id': id,
    'ts': ts,
  };
}

/// One encrypted frame to [port], over a socket the receiver has never seen.
Future<void> _sendFrame(
  int port,
  List<int> key,
  Map<String, dynamic> frame,
) async {
  final Socket socket = await Socket.connect(
    '127.0.0.1',
    port,
    timeout: const Duration(seconds: 3),
  );
  final String enc = await encryptToB64(encodeJson(frame), key);
  socket.add(
    FrameDecoder.encodeFrame(encodeJson(<String, dynamic>{'enc': enc})),
  );
  await socket.flush();
  await Future<void>.delayed(const Duration(milliseconds: 200));
  await socket.close();
}

void main() {
  group('the fault, as it was', () {
    test(
      'the key a removed device holds no longer opens what we seal',
      () async {
        // The removed device's view of the world: the pairing secret and the
        // session key it derives with no salt — exactly what it held before the
        // removal and still holds after it.
        final Uint8List oldKey = await deriveSessionKey(
          pairingSecret: _secretAB,
          myId: 'device-a',
          peerId: 'device-b',
        );
        // The group rotates the salt. The new key is never sent to the removed
        // device, so it cannot compute this one.
        final String salt = generateGroupSalt();
        final Uint8List newKey = await deriveSessionKey(
          pairingSecret: _secretAB,
          myId: 'device-a',
          peerId: 'device-b',
          groupSalt: salt,
        );
        expect(newKey, isNot(equals(oldKey)));

        // What we send now cannot be read with what it holds.
        final String sealed = await encryptToB64(
          utf8BytesOf('clipboard from the group'),
          newKey,
        );
        expect(
          () => decryptFromB64(sealed, oldKey),
          throwsA(anything),
          reason: 'the removed device must not be able to decrypt our frames',
        );

        // And what it sends with the old key does not authenticate here.
        final String fromTheRemoved = await encryptToB64(
          utf8BytesOf('{"type":"clipboard","from":"device-b"}'),
          oldKey,
        );
        expect(
          () => decryptFromB64(fromTheRemoved, newKey),
          throwsA(anything),
          reason: 'a frame sealed before the rotation must fail the tag',
        );
      },
    );

    test(
      'a device that never held the salt cannot reproduce the new key',
      () async {
        final String salt = generateGroupSalt();
        final Uint8List remainingDevice = await deriveSessionKey(
          pairingSecret: _secretAC,
          myId: 'device-c',
          peerId: 'device-a',
          groupSalt: salt,
        );
        final Uint8List thisDevice = await deriveSessionKey(
          pairingSecret: _secretAC,
          myId: 'device-a',
          peerId: 'device-c',
          groupSalt: salt,
        );
        expect(
          remainingDevice,
          equals(thisDevice),
          reason: 'the devices still paired must agree',
        );

        final Uint8List removedDeviceView = await deriveSessionKey(
          pairingSecret: _secretAC,
          myId: 'device-c',
          peerId: 'device-a',
        );
        expect(
          removedDeviceView,
          isNot(equals(thisDevice)),
          reason: 'no salt, no key — the removed device is outside the group',
        );
      },
    );
  });

  group('revoking', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('nexus_revoke');
    });

    tearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('records the id and rotates the group salt', () async {
      final NexusStore store = NexusStore(explicitPath: '${tmp.path}/a.json');
      final MeshService a = _mesh(store, 'device-a');

      expect(store.groupSalt, isNull, reason: 'a fresh device has no salt');
      await a.revokePairing('device-b');

      expect(
        store.isRevoked('device-b'),
        isTrue,
        reason: 'a late frame from this id must be dropped on sight',
      );
      expect(
        store.groupSalt,
        isNotNull,
        reason: 'the salt every key is derived with must have moved',
      );
      expect(store.groupGeneration, 1);
      expect(a.isPaired('device-b'), isFalse);
    });

    test('a revoked id is not loaded back from a stored row', () async {
      final NexusStore store = NexusStore(explicitPath: '${tmp.path}/b.json');
      MeshService a = _mesh(store, 'device-a');
      await a.revokePairing('device-b');
      // A stale row — the state a crash between the two writes would leave.
      await _pairRow(
        store,
        id: 'device-b',
        secret: _secretAB,
        address: '127.0.0.1',
        port: 51999,
      );

      a = _mesh(store, 'device-a');
      await a.start();
      addTearDown(a.stop);
      expect(
        a.isPaired('device-b'),
        isFalse,
        reason: 'a revoked pairing must not reappear on the next launch',
      );
      expect(a.pairedDevices, isEmpty);
    });
  });

  group('a removed device is really out', () {
    late Directory tmp;
    late NexusStore storeA;
    late NexusStore storeB;
    late MeshService a;
    late MeshService b;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('nexus_revoke_live');
      storeA = NexusStore(explicitPath: '${tmp.path}/a.json')
        ..port = 53520
        ..pairingEnabled = true;
      storeB = NexusStore(explicitPath: '${tmp.path}/b.json')
        ..port = 53521
        ..pairingEnabled = true;
      await _pairRow(
        storeA,
        id: 'device-b',
        secret: _secretAB,
        address: '127.0.0.1',
        port: 53521,
      );
      await _pairRow(
        storeB,
        id: 'device-a',
        secret: _secretAB,
        address: '127.0.0.1',
        port: 53520,
      );
      a = _mesh(storeA, 'device-a');
      b = _mesh(storeB, 'device-b');
      await a.start();
      await b.start();
    });

    tearDown(() async {
      await a.stop();
      await b.stop();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test(
      'its old key still worked before the removal, and not after',
      () async {
        final Uint8List oldKey = await deriveSessionKey(
          pairingSecret: _secretAB,
          myId: 'device-b',
          peerId: 'device-a',
        );
        await _sendFrame(
          a.port,
          oldKey,
          await _ping(from: b, key: oldKey, id: 'ping-before'),
        );
        await _waitFor(() => a.isOnline('device-b'));
        expect(
          a.isOnline('device-b'),
          isTrue,
          reason: 'the pair was real before the removal',
        );

        await a.revokePairing('device-b');
        expect(storeA.isRevoked('device-b'), isTrue);
        expect(a.pairedDevices, isEmpty);

        // Let the online window lapse, then send the same well-formed frame
        // again. If anything still accepted it, the device would be online and
        // paired again.
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        await _sendFrame(
          a.port,
          oldKey,
          await _ping(from: b, key: oldKey, id: 'ping-after'),
        );
        await Future<void>.delayed(const Duration(milliseconds: 300));

        expect(
          a.isOnline('device-b'),
          isFalse,
          reason: 'a frame from a revoked id is dropped before it is believed',
        );
        expect(
          a.isPaired('device-b'),
          isFalse,
          reason: 'and it cannot re-add itself',
        );
      },
    );

    test('the devices still paired get the new salt; the removed one does not', () async {
      // A third device, so a removal leaves somebody behind to tell. It has no
      // mesh here: the peer is offline at the moment of the removal, which is
      // the case the rotation has to survive.
      a.debugNotePairedForTest('device-c');
      expect(a.isPaired('device-c'), isTrue);

      await a.revokePairing('device-c');

      await _waitFor(() => storeB.groupSalt == storeA.groupSalt);
      expect(
        storeB.groupGeneration,
        storeA.groupGeneration,
        reason: 'the remaining device adopted the rotation',
      );

      // Both remaining sides now derive the same key, and it is the rotated
      // one — a key the removed device cannot compute.
      final Uint8List aSide = await deriveSessionKey(
        pairingSecret: _secretAB,
        myId: 'device-a',
        peerId: 'device-b',
        groupSalt: storeA.groupSalt,
      );
      final Uint8List bSide = await deriveSessionKey(
        pairingSecret: _secretAB,
        myId: 'device-b',
        peerId: 'device-a',
        groupSalt: storeB.groupSalt,
      );
      expect(bSide, equals(aSide));
      expect(
        await b.controlKeyFor('device-a'),
        equals(
          await deriveControlKeyString(
            pairingSecret: _secretAB,
            myId: 'device-a',
            peerId: 'device-b',
            groupSalt: storeA.groupSalt,
          ),
        ),
        reason: 'the control key moved with the salt as well',
      );

      // What the removed device still holds, and what this device now seals
      // for it: the same pairing secret, one salt on each side.
      final Uint8List removedView = await deriveSessionKey(
        pairingSecret: _debugPeerSecret,
        myId: 'device-c',
        peerId: 'device-a',
      );
      final Uint8List withTheNewSalt = await deriveSessionKey(
        pairingSecret: _debugPeerSecret,
        myId: 'device-a',
        peerId: 'device-c',
        groupSalt: storeA.groupSalt,
      );
      final String sealed = await encryptToB64(
        utf8BytesOf('group traffic after the removal'),
        withTheNewSalt,
      );
      expect(
        () => decryptFromB64(sealed, removedView),
        throwsA(anything),
        reason: 'the removed device kept the old key, and it opens nothing',
      );
    });

    test('pairing the same device again lifts the revocation', () async {
      await a.revokePairing('device-b');
      expect(storeA.isRevoked('device-b'), isTrue);

      // The user shows a fresh code on A and B types it. That is consent, and
      // it is the only thing that clears the revocation.
      final PairingSession session = a.beginPairing();
      final PairResult result = await b.pairWith(
        address: '127.0.0.1',
        port: a.port,
        code: session.code,
      );
      expect(result.ok, isTrue, reason: result.error);
      expect(storeA.isRevoked('device-b'), isFalse);
      expect(a.isPaired('device-b'), isTrue);
    });
  });
}

/// utf8 as bytes, named once so the sealed payloads read as what they are.
List<int> utf8BytesOf(String text) => utf8.encode(text);
