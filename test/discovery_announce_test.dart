// What one bad stored address must not cost the device.
//
// `knownAddresses` is fed from the saved neighbour list, so its contents are
// whatever an older version or a half-written store left there — not something
// this process can trust. One unparseable entry used to throw while the send
// targets were being built, before a single datagram left, and the announce
// timer swallowed it: the device kept "listening" and never announced again.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/mesh/discovery.dart';

final _identity = DeviceInfo(
  id: 'announce-test-device',
  name: 'Announce Test',
  platform: 'linux',
);

/// Every target anything sent to, in order. One list for the whole fake
/// network: the service sends from its own socket and receives on another
/// (see `DiscoveryService._sender`), so "who sent" is not what this test is
/// about — "was the neighbour dialled" is.
final List<InternetAddress> _sentTo = <InternetAddress>[];

/// The listener on each port of the fake network.
final Map<int, _RecordingSocket> _net = <int, _RecordingSocket>{};

/// A socket on the fake network: what it sends arrives at the listener on the
/// destination port, and its own loopback probe comes back the way a real
/// network delivers it.
class _RecordingSocket implements DiscoverySocket {
  _RecordingSocket(this.port) {
    _net[port] = this;
  }

  @override
  final int port;

  @override
  InternetAddress get address => InternetAddress.anyIPv4;

  void Function(List<int> data, InternetAddress from, int fromPort)? _onData;

  @override
  void listen(
    void Function(List<int> data, InternetAddress from, int fromPort) onData,
  ) {
    _onData = onData;
  }

  @override
  int send(List<int> data, InternetAddress target, int targetPort) {
    _sentTo.add(target);
    // Deliver to whoever is listening on the destination port — the receive
    // probe reaches the receive socket this way, exactly as a peer's packet
    // would, and the service stays healthy so this test measures announcing.
    _net[targetPort]?.deliver(data, targetPort);
    return data.length;
  }

  void deliver(List<int> data, int targetPort) =>
      _onData?.call(data, InternetAddress.loopbackIPv4, targetPort);

  @override
  void joinMulticast(InternetAddress group, [NetworkInterface? iface]) {}

  @override
  void close() {
    if (identical(_net[port], this)) _net.remove(port);
  }
}

Future<void> _waitFor(
  bool Function() check, {
  Duration limit = const Duration(seconds: 5),
}) async {
  final DateTime deadline = DateTime.now().add(limit);
  while (!check() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  test('an unparseable stored address does not silence announcing', () async {
    final DiscoveryService service = DiscoveryService(
      identity: _identity,
      onDiscovered: (_) {},
      port: 45997,
      socketFactory: (address, port) async => _RecordingSocket(port),
      probeWait: const Duration(milliseconds: 1),
      probeTries: 3,
      repairBackoff: Duration.zero,
      networkWatchInterval: Duration.zero,
    );
    addTearDown(service.stop);
    service.knownAddresses.addAll(<({String address, int port})>[
      (address: '192.168.1.100', port: 51820),
      (address: 'not-an-address', port: 51820),
      (address: '', port: 51820),
    ]);

    await service.start();
    await _waitFor(() => service.status.announced >= 1);

    expect(
      service.status.announced,
      greaterThanOrEqualTo(1),
      reason: 'the good addresses and multicast must still be announced to',
    );
    expect(service.status.failedSends, 0);
    expect(_sentTo, contains(DiscoveryService.group));
    expect(
      _sentTo,
      contains(InternetAddress('192.168.1.100')),
      reason: 'the parseable stored neighbour is still dialled',
    );
  });
}
