// The real thing: the iroh native library loaded, two endpoints in one
// process dialled each other, and bytes went both ways.
//
// Every other iroh test in this repo replaces the endpoint with a seam, so none
// of them proves the Rust library loads. This one does not use a fake: it builds
// the same `IrohLink` the app builds, over `IrohFlutterEndpoint`, which is
// `iroh_flutter` talking to its compiled crate.
//
// It needs that native library on disk — cargokit's build, or `cargo build` in
// the plugin's `rust/` with the output found by `iroh_quic`'s loader (see
// `.github/workflows/iroh-native.yml`). Without it the test skips in one
// instant, so the normal suite still runs in seconds. In CI the workflow sets
// `NEXUS_REQUIRE_IROH=1`, and then a missing library FAILS instead of skipping:
// a green run there has to mean the library was really used.
//
// Nothing here prints a seed, a ticket or an identity. The lines are counts and
// milestones only.

@Tags(<String>['iroh-native'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:iroh_flutter/iroh_flutter.dart' as iroh;
import 'package:nexus/mesh/iroh_link.dart';

/// Set by the `iroh native link` workflow. Absent on a dev machine.
const bool _requireNative = bool.fromEnvironment('NEXUS_REQUIRE_IROH');

/// Reads a socket once, and hands out exact byte counts from the front of
/// what arrives. A second listener on the same socket is an error, so every
/// read in this test goes through one of these.
class _Collector {
  _Collector(Socket socket) {
    _sub = socket.listen(
      (List<int> bytes) {
        _buffer.addAll(bytes);
        _wake();
      },
      onError: _wake,
      onDone: _wake,
    );
  }

  late final StreamSubscription<Uint8List> _sub;
  final List<int> _buffer = <int>[];
  final List<Completer<void>> _waiters = <Completer<void>>[];

  /// Called with no argument by this test, and with the error by the socket's
  /// own callbacks; both wake whoever is waiting.
  void _wake([Object? _]) {
    for (final Completer<void> waiter in _waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _waiters.clear();
  }

  Future<Uint8List> take(int count, {Duration limit = const Duration(seconds: 60)}) async {
    final DateTime deadline = DateTime.now().add(limit);
    while (_buffer.length < count) {
      final int left = deadline.difference(DateTime.now()).inMilliseconds;
      if (left <= 0) {
        throw TimeoutException('only ${_buffer.length} of $count bytes arrived');
      }
      final Completer<void> waiter = Completer<void>();
      _waiters.add(waiter);
      await waiter.future.timeout(Duration(milliseconds: left));
    }
    final Uint8List out = Uint8List.fromList(_buffer.sublist(0, count));
    _buffer.removeRange(0, count);
    return out;
  }

  Future<void> cancel() => _sub.cancel();
}

Uint8List _payload(int length, int salt) => Uint8List.fromList(<int>[
  for (int i = 0; i < length; i++) (i * 7 + salt) & 0xff,
]);

void main() {
  test(
    'two real iroh endpoints connect and carry bytes both ways',
    () async {
      try {
        await iroh.Iroh.init();
      } on Object catch (error) {
        // The type only: a load failure message can name a path, and this test
        // must never print one.
        if (_requireNative) {
          fail(
            'the iroh native library did not load (${error.runtimeType}), and '
            'this run requires it',
          );
        }
        markTestSkipped(
          'no native iroh library on this machine (${error.runtimeType}); '
          'run the "iroh native link" workflow, or build the plugin crate',
        );
        return;
      }
      // ignore: avoid_print
      print('REAL iroh: native library loaded, iroh ${iroh.Iroh.irohVersion}');

      // Two different seeds: two different identities, as two devices would
      // have. Neither value is printed, here or anywhere else.
      final Uint8List seedA = _payload(32, 11);
      final Uint8List seedB = _payload(32, 200);

      final IrohLink listener = IrohLink(
        IrohFlutterEndpoint.bind,
        attachTimeout: const Duration(seconds: 90),
      );
      final IrohLink dialer = IrohLink(
        IrohFlutterEndpoint.bind,
        attachTimeout: const Duration(seconds: 90),
      );
      Socket? client;
      Socket? server;

      try {
        await listener.start(seedA);
        expect(listener.status, IrohStatus.ready, reason: listener.sentence);
        // ignore: avoid_print
        print('REAL iroh: endpoint A bound');
        await dialer.start(seedB);
        expect(dialer.status, IrohStatus.ready, reason: dialer.sentence);
        expect(dialer.ticket, isNot(listener.ticket));
        // ignore: avoid_print
        print('REAL iroh: endpoint B bound');

        final Completer<Socket> accepted = Completer<Socket>();
        listener.onInbound = (Socket socket) {
          if (!accepted.isCompleted) accepted.complete(socket);
        };

        final Socket? dialled = await dialer.linkTo(
          'endpoint-a',
          listener.ticket,
        );
        expect(dialled, isNotNull, reason: 'A could not dial B');
        final Socket socketToA = dialled!;
        client = socketToA;
        // ignore: avoid_print
        print('REAL iroh: B dialled A through the native library');

        final Uint8List toListener = _payload(4096, 1);
        final Uint8List toDialer = _payload(3072, 99);

        // QUIC announces a bidirectional stream on its first bytes: the peer's
        // acceptBi() cannot return before the opener writes. So B speaks first,
        // exactly as the mesh does — the first frame is what opens the stream.
        socketToA.add(toListener);
        await socketToA.flush();

        final Socket socketAtA = await accepted.future.timeout(
          const Duration(seconds: 90),
        );
        server = socketAtA;
        // ignore: avoid_print
        print('REAL iroh: A accepted the connection');

        final _Collector atListener = _Collector(socketAtA);
        final _Collector atDialer = _Collector(socketToA);
        final Uint8List gotByListener = await atListener.take(toListener.length);
        expect(gotByListener, toListener, reason: 'B to A was not byte for byte');

        socketAtA.add(toDialer);
        await socketAtA.flush();
        final Uint8List gotByDialer = await atDialer.take(toDialer.length);
        expect(gotByDialer, toDialer, reason: 'A to B was not byte for byte');

        // ignore: avoid_print
        print(
          'REAL iroh: ${gotByListener.length} bytes arrived at A and '
          '${gotByDialer.length} bytes arrived at B, both intact',
        );

        await atListener.cancel();
        await atDialer.cancel();
        socketToA.destroy();
        socketAtA.destroy();
        client = null;
        server = null;
      } finally {
        client?.destroy();
        server?.destroy();
        listener.dispose();
        dialer.dispose();
        // ignore: avoid_print
        print('REAL iroh: both endpoints closed');
      }
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );

  test(
    'a fixed-port endpoint publishes that port and receives dials through it',
    () async {
      try {
        await iroh.Iroh.init();
      } on Object catch (error) {
        if (_requireNative) {
          fail(
            'the iroh native library did not load (${error.runtimeType}), and '
            'this run requires it',
          );
        }
        markTestSkipped(
          'no native iroh library on this machine (${error.runtimeType})',
        );
        return;
      }
      final RawDatagramSocket probe = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final int fixedPort = probe.port;
      probe.close();

      final IrohLink listener = IrohLink(
        IrohFlutterEndpoint.bind,
        attachTimeout: const Duration(seconds: 90),
        fixedPort: fixedPort,
      );
      final IrohLink dialer = IrohLink(
        IrohFlutterEndpoint.bind,
        attachTimeout: const Duration(seconds: 90),
      );
      Socket? client;
      Socket? server;
      try {
        await listener.start(_payload(32, 11));
        expect(listener.status, IrohStatus.ready, reason: listener.sentence);
        expect(listener.fixedLocalPort, fixedPort);

        bool advertisesFixed = false;
        for (int i = 0; i < 100; i++) {
          final iroh.EndpointAddr addr = IrohTicket.decode(listener.ticket);
          advertisesFixed = addr.ipAddrs.any(
            (String entry) => entry.endsWith(':$fixedPort'),
          );
          if (advertisesFixed) break;
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(
          advertisesFixed,
          isTrue,
          reason: 'every direct address in the ticket uses the fixed port',
        );

        await dialer.start(_payload(32, 200));
        expect(dialer.status, IrohStatus.ready, reason: dialer.sentence);
        final Completer<Socket> accepted = Completer<Socket>();
        listener.onInbound = (Socket socket) {
          if (!accepted.isCompleted) accepted.complete(socket);
        };
        final Socket? dialled = await dialer.linkTo(
          'endpoint-a',
          listener.ticket,
        );
        expect(dialled, isNotNull, reason: 'dial through the fixed port failed');
        client = dialled;
        final Uint8List payload = _payload(1024, 5);
        client!.add(payload);
        await client.flush();
        final Socket atA = await accepted.future.timeout(
          const Duration(seconds: 30),
        );
        server = atA;
        final _Collector collector = _Collector(atA);
        expect(await collector.take(payload.length), payload);
        await collector.cancel();
      } finally {
        client?.destroy();
        server?.destroy();
        listener.dispose();
        dialer.dispose();
      }
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
