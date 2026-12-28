// Tests for the anywhere link (iroh): the switch, the ticket, the LAN-first
// order, and one real brain handoff between two meshes that share no LAN.
//
// The native library is replaced by pipes that meet in memory, so every test
// here runs the *mesh's* code — frames, keys, attribution, the shim — and only
// the QUIC transport is faked. Nothing in this file needs Rust or a network.

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/brain.dart';
import 'package:nexus/core/device_permissions.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/iroh_link.dart';
import 'package:nexus/mesh/mesh_service.dart';

/// One end of an in-memory connection.
class _Pipe implements IrohPipe {
  // Single subscription, not broadcast: a broadcast controller drops what it
  // was given when nobody is listening yet, and the first frame of a session
  // is written before the far side has attached its listener.
  final StreamController<List<int>> _in =
      StreamController<List<int>>(sync: true);
  _Pipe? _peer;
  bool _closed = false;

  @override
  Future<void> write(List<int> bytes) async {
    final _Pipe? peer = _peer;
    if (_closed || peer == null || peer._in.isClosed) return;
    peer._in.add(List<int>.of(bytes));
  }

  @override
  Stream<List<int>> get incoming => _in.stream;

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (!_in.isClosed) await _in.close();
  }

  static (IrohPipe, IrohPipe) pair() {
    final _Pipe a = _Pipe();
    final _Pipe b = _Pipe();
    a._peer = b;
    b._peer = a;
    return (a, b);
  }
}

/// The switchboard: endpoints meet here, by ticket, with no network at all.
class _FakeNetwork {
  final Map<String, _FakeEndpoint> byTicket = <String, _FakeEndpoint>{};
  int binds = 0;
  int dials = 0;

  Future<IrohEndpoint> bind(List<int> secret) async {
    binds++;
    final String id = secret
        .take(7)
        .map((int b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final _FakeEndpoint endpoint = _FakeEndpoint(this, id);
    byTicket[endpoint.ticket] = endpoint;
    return endpoint;
  }
}

class _FakeEndpoint implements IrohEndpoint {
  _FakeEndpoint(this._net, this._id);

  final _FakeNetwork _net;
  final String _id;
  final List<IrohInbound> _ready = <IrohInbound>[];
  final List<Completer<IrohInbound?>> _waiters = <Completer<IrohInbound?>>[];
  bool closed = false;

  /// How many upcoming accepts fail with a [TimeoutException], the way the real
  /// endpoint does when a peer connects and sends no stream.
  int stallNext = 0;

  @override
  String get ticket => 'ticket:$_id';

  @override
  String get shortCode => IrohTicket.shortCodeFor(_id);

  @override
  Future<IrohPipe> dial(String ticket) => dialAlpn(ticket, kNexusIrohAlpn);

  @override
  Future<IrohPipe> dialAlpn(String ticket, String alpn) async {
    _net.dials++;
    final _FakeEndpoint? target = _net.byTicket[ticket];
    if (target == null || target.closed) {
      throw const SocketException('no such endpoint');
    }
    final (IrohPipe mine, IrohPipe theirs) = _Pipe.pair();
    target._deliver(IrohInbound(alpn, theirs));
    return mine;
  }

  void _deliver(IrohInbound inbound) {
    if (_waiters.isNotEmpty) {
      _waiters.removeAt(0).complete(inbound);
    } else {
      _ready.add(inbound);
    }
  }

  @override
  Future<IrohInbound?> accept() {
    if (stallNext > 0) {
      stallNext--;
      return Future<IrohInbound?>.error(
        TimeoutException('no stream from an accepted peer'),
      );
    }
    if (_ready.isNotEmpty) return Future<IrohInbound?>.value(_ready.removeAt(0));
    if (closed) return Future<IrohInbound?>.value(null);
    final Completer<IrohInbound?> waiter = Completer<IrohInbound?>();
    _waiters.add(waiter);
    return waiter.future;
  }

  @override
  Future<void> close() async {
    closed = true;
    for (final Completer<IrohInbound?> waiter in _waiters) {
      if (!waiter.isCompleted) waiter.complete(null);
    }
    _waiters.clear();
  }
}

class _FixedBrain extends LocalBrain {
  _FixedBrain(this.answer);

  final String answer;
  int asks = 0;

  @override
  Future<String?> availableModel({bool refresh = false}) async => 'test-brain';

  @override
  Future<BrainReply> reply({
    required String system,
    required List<ChatTurn> history,
    double temperature = 0.7,
    int maxTokens = 300,
  }) async {
    asks++;
    return (text: answer, reachable: true);
  }
}

/// A loopback port nobody is listening on: the LAN has no route to it.
Future<int> _deadPort() async {
  final ServerSocket probe = await ServerSocket.bind(
    InternetAddress.loopbackIPv4,
    0,
  );
  final int port = probe.port;
  await probe.close();
  return port;
}

Future<void> _until(bool Function() test, {int tries = 100}) async {
  for (int i = 0; i < tries; i++) {
    if (test()) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

void main() {
  late Directory tmp;
  int storeSeq = 0;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('nexus_iroh');
    storeSeq = 0;
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  NexusStore newStore(int port) {
    final NexusStore store = NexusStore(
      explicitPath: '${tmp.path}/s${storeSeq++}.json',
    )..port = port;
    return store;
  }

  group('the ticket', () {
    test('is stable across restarts, from the same identity seed', () async {
      final List<int> seed = List<int>.generate(32, (int i) => i + 1);
      final _FakeNetwork net = _FakeNetwork();

      final IrohLink first = IrohLink(net.bind);
      await first.start(await irohSecretForSeed(seed));
      final String ticket = first.ticket;
      final String code = first.shortCode;
      first.dispose();
      await Future<void>.delayed(Duration.zero);

      final IrohLink second = IrohLink(net.bind);
      await second.start(await irohSecretForSeed(seed));

      expect(ticket, isNotEmpty);
      expect(second.ticket, ticket, reason: 'a restart keeps the identity');
      expect(second.shortCode, code);
      second.dispose();
    });

    test('is different for a different seed', () async {
      final _FakeNetwork net = _FakeNetwork();
      final IrohLink a = IrohLink(net.bind);
      final IrohLink b = IrohLink(net.bind);
      await a.start(await irohSecretForSeed(List<int>.filled(32, 1)));
      await b.start(await irohSecretForSeed(List<int>.filled(32, 2)));
      expect(a.ticket, isNot(b.ticket));
      a.dispose();
      b.dispose();
    });
  });

  group('the switch', () {
    test('off means no endpoint, no ticket and no dial', () async {
      final _FakeNetwork net = _FakeNetwork();
      final IrohLink link = IrohLink(net.bind, enabled: false);
      await link.start(await irohSecretForSeed(List<int>.filled(32, 3)));

      expect(link.status, IrohStatus.off);
      expect(net.binds, 0, reason: 'no iroh code path may run');
      expect(link.ticket, isEmpty);
      expect(await link.linkTo('peer', 'ticket:whatever'), isNull);

      link.dispose();
    });

    test('turning it off closes the endpoint and refuses to dial', () async {
      final _FakeNetwork net = _FakeNetwork();
      final IrohLink link = IrohLink(net.bind);
      await link.start(await irohSecretForSeed(List<int>.filled(32, 4)));
      expect(link.status, IrohStatus.ready);
      final IrohEndpoint endpoint = link.endpoint!;

      await link.setEnabled(false);
      expect(link.status, IrohStatus.off);
      expect((endpoint as _FakeEndpoint).closed, isTrue);
      expect(await link.linkTo('peer', endpoint.ticket), isNull);
      expect(net.dials, 0);

      // And it can come back on without another seed read.
      await link.setEnabled(true);
      expect(link.status, IrohStatus.ready);
      expect(net.binds, 2);
      link.dispose();
    });
  });

  test('bytes cross a dialled link in both directions', () async {
    final _FakeNetwork net = _FakeNetwork();
    final IrohLink a = IrohLink(net.bind);
    final IrohLink b = IrohLink(net.bind);
    await a.start(await irohSecretForSeed(List<int>.filled(32, 7)));
    await b.start(await irohSecretForSeed(List<int>.filled(32, 8)));

    final Completer<Socket> accepted = Completer<Socket>();
    a.onInbound = (Socket socket) {
      if (!accepted.isCompleted) accepted.complete(socket);
    };
    final Socket client = (await b.linkTo('pc', a.ticket))!;
    final Socket server = await accepted.future.timeout(const Duration(seconds: 3));
    final Completer<List<int>> got = Completer<List<int>>();
    server.listen((List<int> bytes) {
      if (!got.isCompleted) got.complete(bytes);
    });

    client.add(<int>[1, 2, 3, 4, 5]);
    await client.flush();
    expect(await got.future.timeout(const Duration(seconds: 3)), <int>[1, 2, 3, 4, 5]);

    final Completer<List<int>> back = Completer<List<int>>();
    client.listen((List<int> bytes) {
      if (!back.isCompleted) back.complete(bytes);
    });
    server.add(<int>[9, 8, 7]);
    await server.flush();
    expect(await back.future.timeout(const Duration(seconds: 3)), <int>[9, 8, 7]);

    a.dispose();
    b.dispose();
  });

  test('a connection that sends no stream does not stall the loop', () async {
    // The real endpoint gives a silent peer five seconds and then throws. The
    // accept loop has to survive that throw: it is the only loop the link has,
    // so a swallowed error there would end every future connection.
    final _FakeNetwork net = _FakeNetwork();
    final IrohLink a = IrohLink(net.bind);
    final IrohLink b = IrohLink(net.bind);
    await a.start(await irohSecretForSeed(List<int>.filled(32, 9)));
    (a.endpoint! as _FakeEndpoint).stallNext = 1;
    await b.start(await irohSecretForSeed(List<int>.filled(32, 10)));

    final Completer<Socket> accepted = Completer<Socket>();
    a.onInbound = (Socket socket) {
      if (!accepted.isCompleted) accepted.complete(socket);
    };

    final Socket client = (await b.linkTo('a', a.ticket))!;
    client.add(<int>[7, 8, 9]);
    await client.flush();

    final Socket server = await accepted.future.timeout(
      const Duration(seconds: 5),
    );
    final List<int> got = <int>[];
    server.listen(got.addAll);
    await _until(() => got.length >= 3);
    expect(got, <int>[7, 8, 9]);

    a.dispose();
    b.dispose();
  });

  group('two paired devices', () {
    late NexusStore storeA;
    late NexusStore storeB;
    late MeshService meshA;
    late MeshService meshB;
    late IrohLink linkA;
    late IrohLink linkB;
    late _FakeNetwork net;
    late _FixedBrain brain;

    setUp(() async {
      net = _FakeNetwork();
      linkA = IrohLink(net.bind);
      linkB = IrohLink(net.bind);
      await linkA.start(await irohSecretForSeed(List<int>.filled(32, 5)));
      await linkB.start(await irohSecretForSeed(List<int>.filled(32, 6)));
      brain = _FixedBrain('answered over the anywhere link');
    });

    tearDown(() async {
      await meshA.stop();
      await meshB.stop();
      linkA.dispose();
      linkB.dispose();
    });

    /// Two meshes that already hold each other's pairing, with the LAN route
    /// [portA] states. Nothing here pairs over the network: the pairing record
    /// is the fact these tests start from.
    Future<void> buildMeshes({
      required int portA,
      required int portB,
      required int routeToA,
      required int routeToB,
      required bool useIroh,
      bool liveRouteToA = false,
    }) async {
      storeA = newStore(portA);
      storeB = newStore(portB);
      storeA.upsertPaired(<String, dynamic>{
        'id': 'device-b',
        'name': 'Phone',
        'platform': 'android',
        'address': '127.0.0.1',
        'addresses': <String>['127.0.0.1'],
        'port': routeToB,
        'pairingSecret': 'shared-secret',
        if (useIroh) 'irohTicket': linkB.ticket,
      });
      storeB.upsertPaired(<String, dynamic>{
        'id': 'device-a',
        'name': 'PC',
        'platform': 'linux',
        'address': '127.0.0.1',
        'addresses': <String>['127.0.0.1'],
        'port': routeToA,
        'pairingSecret': 'shared-secret',
        if (useIroh) 'irohTicket': linkA.ticket,
      });
      storeA.grantPermission('device-b', NexusPermission.shareAiModel);
      await storeA.save();
      await storeB.save();

      meshA = MeshService(
        identity: DeviceInfo(id: 'device-a', name: 'PC', platform: 'linux'),
        store: storeA,
        connectTimeout: const Duration(milliseconds: 300),
        heartbeatInterval: const Duration(seconds: 10),
      );
      meshB = MeshService(
        identity: DeviceInfo(
          id: 'device-b',
          name: 'Phone',
          platform: 'android',
        ),
        store: storeB,
        connectTimeout: const Duration(milliseconds: 300),
        heartbeatInterval: const Duration(seconds: 10),
      );
      meshA.brain = brain;
      meshA.attachIroh(linkA);
      meshB.attachIroh(linkB);
      await meshA.start();
      if (liveRouteToA) {
        // Point B at the port A actually bound. On a machine where 51820 is
        // free A binds 51820 instead of [portA]; on a machine where it is busy
        // A falls back to [portA]. This keeps the LAN test deterministic.
        final Map<String, dynamic> row = Map<String, dynamic>.of(
          storeB.pairedDevices.firstWhere((Map<String, dynamic> r) => r['id'] == 'device-a'),
        );
        row['port'] = meshA.port;
        storeB.upsertPaired(row);
        await storeB.save();
      }
      await meshB.start();
    }

    test('the LAN path answers first, and iroh is never dialled', () async {
      await buildMeshes(
        portA: await _deadPort(),
        portB: await _deadPort(),
        // B's row for A is updated to A's real listener after startup, so
        // port 51820 being free or busy cannot change the result.
        routeToA: await _deadPort(),
        routeToB: await _deadPort(),
        useIroh: true,
        liveRouteToA: true,
      );

      final BrainReply? reply = await meshB.requestBrainAnswer(
        'device-a',
        system: 'test',
        history: <ChatTurn>[(role: 'user', content: 'hello')],
        timeout: const Duration(seconds: 5),
      );

      expect(reply?.text, brain.answer);
      expect(
        net.dials,
        0,
        reason: 'a working LAN route must not fall through to iroh',
      );
    });

    test('with no LAN route, the question and answer cross iroh', () async {
      await buildMeshes(
        portA: await _deadPort(),
        portB: await _deadPort(),
        // Neither row has a live LAN route: only the anywhere link is left.
        routeToA: await _deadPort(),
        routeToB: await _deadPort(),
        useIroh: true,
      );

      final BrainReply? reply = await meshB.requestBrainAnswer(
        'device-a',
        system: 'test',
        history: <ChatTurn>[(role: 'user', content: 'hello')],
        timeout: const Duration(seconds: 10),
      );

      // ignore: avoid_print
      print('DEBUG dials=${net.dials} asks=${brain.asks} reply=${reply?.text}');
      expect(reply?.text, brain.answer);
      expect(brain.asks, 1);
      expect(net.dials, greaterThanOrEqualTo(1));
      await _until(() => meshA.isOnline('device-b'));
    });

    test('with the switch off there is no anywhere path at all', () async {
      await buildMeshes(
        portA: await _deadPort(),
        portB: await _deadPort(),
        routeToA: await _deadPort(),
        routeToB: await _deadPort(),
        useIroh: true,
      );
      // The user turns it off: the endpoint closes, and the same question now
      // has no route anywhere.
      await linkB.setEnabled(false);

      final BrainReply? reply = await meshB.requestBrainAnswer(
        'device-a',
        system: 'test',
        history: <ChatTurn>[(role: 'user', content: 'hello')],
        timeout: const Duration(seconds: 2),
      );

      expect(reply, isNull, reason: 'the question could not be delivered');
      expect(brain.asks, 0);
      expect(net.dials, 0, reason: 'no iroh code path may run when it is off');
    });
  });
}
