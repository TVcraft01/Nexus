// Fix 1: a stranger can only make this device do pairing work a few times.
//
// The unit tests pin the policy; the socket tests pin that the policy is
// actually in front of the key derivations, and that a connection which never
// proves who it is does not get to keep talking.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/protocol.dart' show FrameDecoder, encodeJson;
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/mesh/pairing_limiter.dart';

import 'mesh_test.dart' show FakeClipboard;

Future<int> _freePort() async {
  final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = probe.port;
  await probe.close();
  return port;
}

/// A clock the test moves, so a cooldown is proven without sleeping for it.
class _FakeClock {
  DateTime now = DateTime(2026, 12, 3, 12);

  DateTime call() => now;

  void advance(Duration by) => now = now.add(by);
}

void main() {
  group('the limiter', () {
    late _FakeClock clock;
    late PairingAttemptLimiter limiter;

    setUp(() {
      clock = _FakeClock();
      limiter = PairingAttemptLimiter(
        perIpLimit: 3,
        perIpWindow: const Duration(seconds: 30),
        globalLimit: 10,
        globalWindow: const Duration(seconds: 30),
        cooldown: const Duration(seconds: 20),
        clock: clock.call,
      );
    });

    test('allows the allowance, then refuses and starts a cooldown', () {
      expect(limiter.admit('10.0.0.1'), isTrue);
      expect(limiter.admit('10.0.0.1'), isTrue);
      expect(limiter.admit('10.0.0.1'), isTrue);
      expect(limiter.admit('10.0.0.1'), isFalse);
      expect(limiter.remainingCooldown('10.0.0.1'), const Duration(seconds: 20));

      // Still refused while cooling down, and the cooldown does not extend on
      // every refused frame.
      expect(limiter.admit('10.0.0.1'), isFalse);
      expect(limiter.remainingCooldown('10.0.0.1'),
          lessThanOrEqualTo(const Duration(seconds: 20)));
      clock.advance(const Duration(seconds: 25));
      expect(limiter.remainingCooldown('10.0.0.1'), Duration.zero);
      // The cooldown is over, but the window it was spent in may not be.
      clock.advance(const Duration(seconds: 10));
      expect(limiter.admit('10.0.0.1'), isTrue);
    });

    test('one noisy address does not spend another one\\u2019s allowance', () {
      for (var i = 0; i < 3; i++) {
        expect(limiter.admit('10.0.0.1'), isTrue);
      }
      expect(limiter.admit('10.0.0.1'), isFalse);
      expect(limiter.admit('10.0.0.2'), isTrue);
    });

    test('the global cap stops a crowd of addresses', () {
      for (var i = 0; i < 10; i++) {
        expect(limiter.admit('10.0.1.$i'), isTrue, reason: '$i');
      }
      expect(limiter.admit('10.0.2.1'), isFalse);
      // The window is what expires, not the address.
      clock.advance(const Duration(seconds: 31));
      expect(limiter.admit('10.0.2.1'), isTrue);
    });

    test('an empty source is one bucket, not a free pass', () {
      for (var i = 0; i < 3; i++) {
        expect(limiter.admit(''), isTrue);
      }
      expect(limiter.admit(''), isFalse);
      expect(limiter.remainingCooldown(''), const Duration(seconds: 20));
    });
  });

  group('on a real socket', () {
    late Directory tmp;
    late NexusStore store;
    late MeshService mesh;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('nexus_pair_limit');
      store = NexusStore(explicitPath: '${tmp.path}/store.json')
        ..port = await _freePort()
        ..pairingEnabled = true;
      await store.save();
      mesh = MeshService(
        identity: DeviceInfo(
          id: 'limiter-device',
          name: 'Limiter',
          platform: 'linux',
        ),
        store: store,
        clipboard: FakeClipboard(),
        heartbeatInterval: const Duration(seconds: 30),
        connectTimeout: const Duration(seconds: 2),
      );
      await mesh.start();
    });

    tearDown(() async {
      await mesh.stop();
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    Future<void> sendAnonymousFrames(int count) async {
      for (var i = 0; i < count; i++) {
        final Socket socket = await Socket.connect(
          '127.0.0.1',
          store.port,
          timeout: const Duration(seconds: 2),
        );
        socket.add(
          FrameDecoder.encodeFrame(encodeJson(<String, Object>{
            'enc': 'bm90LWEtcmVhbC1mcmFtZQ==',
          })),
        );
        await socket.flush();
        await Future<void>.delayed(const Duration(milliseconds: 25));
        socket.destroy();
      }
    }

    test('a flood from one address is refused, and pairs nothing', () async {
      // Six are allowed; the rest must cost nothing but a map lookup.
      await sendAnonymousFrames(10);

      expect(mesh.debugPairingAttemptsRefused, greaterThan(0));
      expect(mesh.pairedDevices, isEmpty);
      expect(mesh.pendingQrRequests, isEmpty);
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('a socket that never proves a sender is closed', () async {
      final Socket socket = await Socket.connect(
        '127.0.0.1',
        store.port,
        timeout: const Duration(seconds: 2),
      );
      // More frames than the budget allows on one connection.
      for (var i = 0; i < 6; i++) {
        socket.add(
          FrameDecoder.encodeFrame(encodeJson(<String, Object>{
            'enc': 'YW5vdGhlci1iYWQtZnJhbWU=',
          })),
        );
        await socket.flush();
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      socket.destroy();

      expect(mesh.debugUnidentifiedSocketsDropped, greaterThan(0));
      expect(mesh.pairedDevices, isEmpty);
    }, timeout: const Timeout(Duration(seconds: 30)));
  });
}
