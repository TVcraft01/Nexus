import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/mesh/connection_supervisor.dart';
import 'package:nexus/mesh/mesh_transport.dart';

class _FakeClock {
  DateTime now = DateTime.utc(2026, 1, 1, 12);
  DateTime call() => now;
  void advance(Duration d) => now = now.add(d);
}

class _FakeTransport implements MeshTransport {
  _FakeTransport(this.clock);
  final _FakeClock clock;
  DateTime? seen;
  int beats = 0;

  @override
  List<TransportPeer> peers() => const <TransportPeer>[
    TransportPeer(id: 'pc', name: 'PC'),
  ];

  @override
  DateTime? lastHeardAt(String peerId) => seen;

  @override
  Future<void> beat() async {
    beats++;
  }

  void freshFrame() => seen = clock.now;
}

void main() {
  test('network loss marks every link offline at once; only a fresh frame brings it back', () async {
    final _FakeClock clock = _FakeClock();
    final _FakeTransport transport = _FakeTransport(clock);
    final ConnectionSupervisor supervisor = ConnectionSupervisor(
      transport: transport,
      clock: clock.call,
      tickInterval: const Duration(days: 1),
    );
    addTearDown(supervisor.stop);

    transport.freshFrame();
    await supervisor.start();
    expect(supervisor.links.single.up, isTrue);
    expect(supervisor.links.single.up, isTrue);

    int notifications = 0;
    supervisor.addListener(() => notifications++);

    clock.advance(const Duration(seconds: 1));
    await supervisor.onNetworkChanged(available: false);
    expect(supervisor.links.single.up, isFalse,
        reason: 'the callback flips the status immediately, not after 9s');
    expect(notifications, greaterThan(0));

    // The old heartbeat timestamp is still inside the timeout, but it was from
    // the dead network and must not prove the link is back.
    clock.advance(const Duration(seconds: 1));
    await supervisor.tick();
    expect(supervisor.links.single.up, isFalse);
    final int beatsAfterLoss = transport.beats;
    expect(beatsAfterLoss, greaterThan(0), reason: 'it redials at once');

    clock.advance(const Duration(seconds: 1));
    await supervisor.onNetworkChanged(available: true);
    await supervisor.tick();
    expect(supervisor.links.single.up, isFalse,
        reason: 'network available alone is not a handshake');

    // A real frame after the loss is the proof that brings it back.
    clock.advance(const Duration(seconds: 1));
    transport.freshFrame();
    await supervisor.tick();
    expect(supervisor.links.single.up, isTrue);
  });
}
