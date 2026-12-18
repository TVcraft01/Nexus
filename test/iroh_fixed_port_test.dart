// The fixed port for the PC's iroh endpoint: the forwarder carries datagrams
// both ways on one port, and the link publishes that port in its ticket.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/mesh/iroh_link.dart';

class _FixedFakeEndpoint implements IrohEndpoint, IrohFixedPortEndpoint {
  _FixedFakeEndpoint({required this.localIpv4Port});

  @override
  final int? localIpv4Port;

  @override
  String get ticket => 'nexus://iroh?t=random';

  @override
  String get shortCode => 'AAAA-BBBB-CCCC';

  @override
  String ticketOnPort(int port) => 'nexus://iroh?t=fixed-$port';

  @override
  Future<IrohPipe> dial(String ticket) => throw UnimplementedError();

  @override
  Future<IrohPipe> dialAlpn(String ticket, String alpn) =>
      throw UnimplementedError();

  @override
  Future<IrohInbound?> accept() async => null;

  @override
  Future<void> close() async {}
}

Future<int> _freeUdpPort() async {
  final RawDatagramSocket probe = await RawDatagramSocket.bind(
    InternetAddress.loopbackIPv4,
    0,
  );
  final int port = probe.port;
  probe.close();
  return port;
}

/// Starts a relay on a free port. Another test process can take the port
/// between the probe closing and the relay binding, so retry a fresh port
/// instead of failing on that race.
Future<({IrohUdpRelay relay, int fixedPort})> _startRelay(int localPort) async {
  for (int i = 0; i < 50; i++) {
    final int fixedPort = await _freeUdpPort();
    final IrohUdpRelay relay = IrohUdpRelay(
      fixedPort: fixedPort,
      localPort: localPort,
    );
    if (await relay.start()) return (relay: relay, fixedPort: fixedPort);
    await relay.close();
  }
  throw StateError('could not bind a free UDP port for the relay');
}

void main() {
  test('the forwarder carries datagrams both ways on its fixed port', () async {
    final RawDatagramSocket endpoint = await RawDatagramSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    endpoint.listen((RawSocketEvent event) {
      if (event != RawSocketEvent.read) return;
      Datagram? datagram;
      while ((datagram = endpoint.receive()) != null) {
        endpoint.send(datagram!.data, datagram.address, datagram.port);
      }
    });

    final ({IrohUdpRelay relay, int fixedPort}) started =
        await _startRelay(endpoint.port);
    final int fixedPort = started.fixedPort;
    final IrohUdpRelay relay = started.relay;
    expect(relay.running, isTrue);

    final RawDatagramSocket second = await RawDatagramSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final RawDatagramSocket client = second;
    final Completer<List<int>> got = Completer<List<int>>();
    client.listen((RawSocketEvent event) {
      if (event != RawSocketEvent.read) return;
      final Datagram? datagram = client.receive();
      if (datagram != null && !got.isCompleted) {
        got.complete(datagram.data);
      }
    });
    client.send(<int>[1, 2, 3, 4], InternetAddress.loopbackIPv4, fixedPort);
    expect(
      await got.future.timeout(const Duration(seconds: 3)),
      <int>[1, 2, 3, 4],
    );

    // A second relay on the same port says it is busy instead of stealing it.
    final IrohUdpRelay busy = IrohUdpRelay(
      fixedPort: fixedPort,
      localPort: endpoint.port,
    );
    expect(await busy.start(), isFalse);
    await busy.close();

    await relay.close();
    expect(relay.running, isFalse);
    client.close();
    endpoint.close();
  });

  test('a link with a fixed port publishes the ticket for that port', () async {
    const int port = 51823;
    final _FixedFakeEndpoint endpoint = _FixedFakeEndpoint(
      localIpv4Port: port,
    );
    final IrohLink link = IrohLink(
      (List<int> _) async => endpoint,
      fixedPort: port,
    );
    addTearDown(link.dispose);

    await link.start(<int>[1, 2, 3]);
    expect(link.status, IrohStatus.ready);
    expect(link.fixedLocalPort, port);
    expect(link.ticket, 'nexus://iroh?t=fixed-$port');
  });

  test('a link without a fixed port keeps the endpoint ticket', () async {
    final _FixedFakeEndpoint endpoint = _FixedFakeEndpoint(localIpv4Port: 40000);
    final IrohLink link = IrohLink((List<int> _) async => endpoint);
    addTearDown(link.dispose);

    await link.start(<int>[1, 2, 3]);
    expect(link.fixedLocalPort, isNull);
    expect(link.ticket, endpoint.ticket);
  });
}
