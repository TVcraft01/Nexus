// The anywhere link: peer-to-peer reach between paired devices that share no
// network.
//
// The LAN path stays first and stays the fast one. This is the answer when it
// fails: two home routers, a phone on mobile data, a PC behind CGNAT. iroh
// gives every device a stable public key, punches a direct hole where it can,
// and falls back to a relay that only forwards bytes it cannot read when a
// direct link is impossible. Nothing of ours sits in the middle: no server, no
// account, and lib/core/relay_client.dart stays off.
//
// The mesh speaks one protocol on one kind of thing: length-prefixed encrypted
// frames on a `Socket`. So this file hands the mesh a `Socket` too. An iroh
// connection is a pair of byte streams, and the shim below turns one into a
// loopback socket pair with a pump: the mesh writes frames to its half exactly
// as it writes to a LAN socket, the peer's frames arrive on the same frame
// decoder, and no line of the frame path changes. Trust does not come from
// iroh: every frame is still sealed with the pairing key, so a wrong peer is
// unreadable rather than trusted.
//
// Two pieces, on purpose:
//   * [IrohEndpoint] is the seam — ticket, dial, accept, close. Tests replace
//     it with pipes that never touch the native library.
//   * [IrohLink] is policy: the switch, the status sentence, the accept loop,
//     and the shim.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show Sha256;
import 'package:flutter/foundation.dart'
    show ChangeNotifier, debugPrint, visibleForTesting;
import 'package:iroh_flutter/iroh_flutter.dart' as iroh;

import '../split/split_protocol.dart' show kSplitAlpn;

/// The one ALPN this app speaks on iroh. A peer that speaks something else is
/// refused by iroh itself, before a byte of ours is read.
const String kNexusIrohAlpn = 'nexus/mesh/1';

/// How long an accepted connection may stay silent before the link lets it go.
///
/// A QUIC stream is lazy: the peer's first `writeAll` is what announces it. So
/// an endpoint can complete a connection and then never send a stream, and the
/// one accept loop the link has would wait on it for ever. Every peer of ours
/// writes a frame at once; five seconds is many times what that takes.
const Duration kIrohFirstStreamTimeout = Duration(seconds: 5);

/// The fixed local UDP port the PC side uses for its iroh endpoint. It is
/// stored once in the PC store (`irohFixedPort`) and documented, so a firewall
/// allow rule for this one port stays valid and the ticket stays the same
/// across restarts. A small forwarder listens on this port and passes packets
/// to the endpoint's own socket, which iroh binds on a random port.
const int kIrohFixedPort = 51823;

/// What the anywhere link is doing, in the words the Settings row needs.
enum IrohStatus {
  /// The user turned it off. Nothing is bound and nothing is dialled.
  off,

  /// The endpoint is coming up.
  starting,

  /// Bound, with a ticket a peer can dial.
  ready,

  /// Tried and could not: no native library, no key, or the bind failed.
  unavailable,
}

/// The sentence the Settings row and the pairing sheet show. One place, so the
/// switch, the sheet and the log cannot disagree about what is happening.
String irohStatusSentence(IrohStatus status) {
  switch (status) {
    case IrohStatus.off:
      return 'Off. Paired devices can reach this one only on your local '
          'network.';
    case IrohStatus.starting:
      return 'Starting the peer-to-peer link…';
    case IrohStatus.ready:
      return 'On. Encrypted, direct on your local network. Relays and hosted '
          'discovery are off.';
    case IrohStatus.unavailable:
      return 'This device could not start the peer-to-peer link, so paired '
          'devices can reach it only on your local network.';
  }
}

/// One two-way byte pipe to a peer: one iroh bidirectional stream.
abstract class IrohPipe {
  Future<void> write(List<int> bytes);

  /// What the peer sends, chunk by chunk, until the stream ends.
  Stream<List<int>> get incoming;

  Future<void> close();
}

/// One accepted iroh connection: the agreed ALPN and its first stream.
class IrohInbound {
  const IrohInbound(this.alpn, this.pipe);

  final String alpn;
  final IrohPipe pipe;
}

/// The endpoint behind the link. A test replaces it with pipes that never
/// touch the native library; the app uses [IrohFlutterEndpoint].
abstract class IrohEndpoint {
  /// What a peer types or scans to reach this device. Stable for the life of
  /// the identity: it is derived from the device's own key, not generated.
  String get ticket;

  /// The first characters of the endpoint id, for a code a person can read
  /// aloud. Not secret: it is the public half of the identity.
  String get shortCode;

  Future<IrohPipe> dial(String ticket);

  /// Dials [ticket] on a named ALPN. The split lab uses its own ALPN on the
  /// same endpoint, so it never opens a second listening port.
  Future<IrohPipe> dialAlpn(String ticket, String alpn);

  /// The next peer that dialled us, or null once the endpoint is closed.
  Future<IrohInbound?> accept();

  Future<void> close();
}

/// Optional capability: an endpoint that can publish a ticket with its IPv4
/// direct addresses on one fixed port, and name the local IPv4 port of its own
/// socket for the forwarder. Fake endpoints in tests do not need it.
abstract class IrohFixedPortEndpoint {
  /// The local port of the endpoint's IPv4 socket, or null when unknown.
  int? get localIpv4Port;

  /// A ticket listing only the IPv4 direct addresses, all on [port].
  String ticketOnPort(int port);
}

/// The real endpoint: iroh's QUIC stack through the Flutter plugin.
///
/// Nothing here is logged. The secret key is bytes in memory, the ticket is
/// public, and a failure says what kind of failure it was without printing
/// either.
class IrohFlutterEndpoint implements IrohEndpoint, IrohFixedPortEndpoint {
  IrohFlutterEndpoint._(this._endpoint);

  final iroh.Endpoint _endpoint;
  bool _closed = false;

  /// Binds an endpoint for [secret] (32 bytes, derived from the device's own
  /// stored identity seed).
  static Future<IrohFlutterEndpoint> bind(List<int> secret) async {
    await iroh.Iroh.init();
    // Direct local only: no relays and no hosted DNS/pkarr discovery. The
    // ticket still carries the endpoint's direct addresses, so a paired peer
    // dials it on the LAN without asking any hosted service where it is.
    final endpoint = await iroh.Endpoint.bindWithAddressLookup(
      resolve: (iroh.EndpointId _) async => null,
      secretKey: iroh.SecretKey.fromBytes(secret),
      alpns: <List<int>>[utf8.encode(kNexusIrohAlpn), utf8.encode(kSplitAlpn)],
      relayMode: iroh.RelayMode.disabled,
    );
    return IrohFlutterEndpoint._(endpoint);
  }

  @override
  String get ticket => IrohTicket.encode(_endpoint.addr);

  @override
  String get shortCode {
    final String z32 = _endpoint.addr.id.toZ32();
    return IrohTicket.shortCodeFor(z32);
  }

  @override
  int? get localIpv4Port {
    for (final String socket in _endpoint.boundSockets) {
      if (socket.startsWith('[')) continue;
      final int colon = socket.lastIndexOf(':');
      if (colon <= 0) continue;
      final int? port = int.tryParse(socket.substring(colon + 1));
      if (port != null && port > 0) return port;
    }
    return null;
  }

  @override
  String ticketOnPort(int port) {
    final iroh.EndpointAddr addr = _endpoint.addr;
    final List<String> fixed = <String>[];
    for (final String entry in addr.ipAddrs) {
      if (entry.startsWith('[')) continue;
      final int colon = entry.lastIndexOf(':');
      if (colon <= 0) continue;
      final String host = entry.substring(0, colon);
      if (host.isEmpty || host.contains(':')) continue;
      fixed.add('$host:$port');
    }
    if (fixed.isEmpty) return ticket;
    return IrohTicket.encode(iroh.EndpointAddr(addr.id, ipAddrs: fixed));
  }

  @override
  Future<IrohPipe> dial(String ticket) => _dial(ticket, kNexusIrohAlpn);

  @override
  Future<IrohPipe> dialAlpn(String ticket, String alpn) => _dial(ticket, alpn);

  Future<IrohPipe> _dial(String ticket, String alpn) async {
    final connection = await _endpoint.connect(
      IrohTicket.decode(ticket),
      utf8.encode(alpn),
    );
    final (send, recv) = await connection.openBi();
    return _QuicPipe(send, recv);
  }

  @override
  Future<IrohInbound?> accept() async {
    if (_closed) return null;
    final connection = await _endpoint.accept();
    if (connection == null) return null;
    final String alpn = utf8.decode(connection.alpn);
    // A connection that sends no stream is let go here, not waited on: the
    // loop that called this is the only one the link has, and a silent peer
    // must not be able to hold it. The throw is caught by `_acceptLoop`, which
    // then goes back to accepting; the connection itself idles out on its own.
    final (send, recv) = await connection.acceptBi().timeout(
      kIrohFirstStreamTimeout,
      onTimeout: () {
        debugPrint('NEXUS iroh: a peer connected and sent no stream');
        throw TimeoutException(
          'no stream from an accepted peer',
          kIrohFirstStreamTimeout,
        );
      },
    );
    return IrohInbound(alpn, _QuicPipe(send, recv));
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _endpoint.close();
    } catch (_) {
      // Closing an endpoint that already went away is not a failure worth
      // reporting.
    }
  }
}

/// One QUIC stream pair as an [IrohPipe].
class _QuicPipe implements IrohPipe {
  _QuicPipe(this._send, this._recv);

  final iroh.SendStream _send;
  final iroh.RecvStream _recv;
  bool _closed = false;

  @override
  Future<void> write(List<int> bytes) async {
    if (_closed || bytes.isEmpty) return;
    await _send.writeAll(bytes);
  }

  @override
  Stream<List<int>> get incoming async* {
    while (!_closed) {
      final Uint8List? chunk = await _recv.read(64 * 1024);
      if (chunk == null || chunk.isEmpty) return;
      yield chunk;
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _send.finish();
    } catch (_) {
      // A stream that is already gone needs no finish.
    }
  }
}

/// The ticket: the bytes a peer needs to dial this endpoint, as one line of
/// text for a QR code, a message, or a paste box.
///
/// iroh addresses encode to postcard bytes, which are not text. base64url is
/// the shortest lossless text form, and `nexus://iroh?t=…` is what the QR
/// carries so a scan can never be mistaken for a LAN pairing code.
abstract final class IrohTicket {
  static const String scheme = 'nexus://iroh';

  static String encode(iroh.EndpointAddr addr) {
    final String body = base64Url.encode(addr.encode()).replaceAll('=', '');
    return '$scheme?t=$body';
  }

  /// Reads a ticket, or a bare endpoint id.
  ///
  /// A bare id is allowed because a peer may already have published its
  /// address: iroh's own lookup finds it. Anything else is rejected before it
  /// reaches the native half.
  static iroh.EndpointAddr decode(String raw) {
    final String text = raw.trim();
    if (text.isEmpty) throw const FormatException('empty ticket');
    final int at = text.indexOf('t=');
    final String body = text.startsWith(scheme) && at >= 0
        ? text.substring(at + 2)
        : text;
    final String normalised = body.replaceAll('-', '+').replaceAll('_', '/');
    try {
      final List<int> bytes = base64.decode(
        normalised.padRight((normalised.length + 3) ~/ 4 * 4, '='),
      );
      return iroh.EndpointAddr.decode(bytes);
    } on FormatException {
      // Not our ticket bytes: maybe an endpoint id was pasted instead.
      return iroh.EndpointAddr(iroh.PublicKey.fromZ32(text));
    }
  }

  /// The readable code for [z32]: the first 12 characters of a public id, in
  /// groups of four. Public by definition — it names a device, it does not let
  /// anyone in.
  static String shortCodeFor(String z32) {
    final String head = z32.length <= 12 ? z32 : z32.substring(0, 12);
    final StringBuffer out = StringBuffer();
    for (int i = 0; i < head.length; i++) {
      if (i > 0 && i % 4 == 0) out.write('-');
      out.write(head[i]);
    }
    return out.toString().toUpperCase();
  }
}

/// The iroh key for this device, derived from the same identity seed the
/// offline pairing already stores in the platform's secret store.
///
/// Derived, not generated, and not a second secret: the endpoint's identity
/// moves with the device's identity, so two builds (or a reinstall that keeps
/// the seed) present the same peer id, and there is nothing extra to store,
/// migrate or leak. The label makes the derivation one-way: the seed cannot be
/// read back out of the key, and this key cannot be used as the pairing seed.
Future<Uint8List> irohSecretForSeed(List<int> seed) async {
  final digest = await Sha256().hash(<int>[
    ...seed,
    ...utf8.encode('nexus.iroh.v1'),
  ]);
  return Uint8List.fromList(digest.bytes);
}

/// The anywhere link, as the mesh and the UI use it.
class IrohLink extends ChangeNotifier {
  IrohLink(
    this._bindEndpoint, {
    this.enabled = true,
    this.attachTimeout = const Duration(seconds: 10),
    this.fixedPort = 0,
  });

  /// The native bind, behind a function so a test can hand over a fake
  /// endpoint without the Rust core.
  final Future<IrohEndpoint> Function(List<int> secret) _bindEndpoint;

  /// How long a dial may take before it counts as no route.
  final Duration attachTimeout;

  /// The fixed local UDP port to publish and forward on. 0 keeps the endpoint
  /// on its random port (Android, and tests that do not test the forwarder).
  final int fixedPort;

  IrohUdpRelay? _relay;
  bool _fixedPortActive = false;

  /// The fixed UDP port in use, or null when the endpoint kept a random port.
  int? get fixedLocalPort => _fixedPortActive ? fixedPort : null;

  IrohStatus _status = IrohStatus.off;
  IrohStatus get status => _status;

  /// The user's switch. Off means no endpoint, no dial and no accept: the
  /// whole path is absent, not merely idle.
  /// Whether the user's switch is on. Off means nothing is bound and nothing
  /// is dialled — the one guarantee the Settings row makes.
  bool enabled;

  /// The derived key, kept so the switch can come back on without reading the
  /// identity seed a second time. Never logged, never written anywhere.
  List<int>? _secret;

  IrohEndpoint? _endpoint;
  IrohEndpoint? get endpoint => _endpoint;

  /// Set by the mesh: called with a loopback socket for every peer that dials
  /// in, so the frames on it take the same path as a LAN connection.
  void Function(Socket socket)? onInbound;

  /// Set by the split lab: called with the raw pipe for a connection that
  /// asked for the split ALPN on this same endpoint. Null when the lab is off,
  /// in which case such a connection is closed at once.
  void Function(IrohPipe pipe)? onSplitInbound;

  /// The pipes and sockets this link owns, so a close is a close.
  final List<StreamSubscription<List<int>>> _pumps =
      <StreamSubscription<List<int>>>[];
  final List<Socket> _shims = <Socket>[];
  Future<void>? _starting;

  /// Runs the fixed-port forwarder when this link has one and the endpoint
  /// supports it. A busy port leaves the endpoint on its random port: the link
  /// still works, and the ticket simply carries the random port.
  Future<void> _maybeStartFixedPort(IrohEndpoint endpoint) async {
    if (fixedPort <= 0 || fixedPort > 65535) return;
    if (endpoint is! IrohFixedPortEndpoint) return;
    final IrohFixedPortEndpoint fixed = endpoint as IrohFixedPortEndpoint;
    final int? local = fixed.localIpv4Port;
    if (local == null || local <= 0) return;
    if (local == fixedPort) {
      _fixedPortActive = true;
      return;
    }
    final IrohUdpRelay relay = IrohUdpRelay(
      fixedPort: fixedPort,
      localPort: local,
    );
    if (await relay.start()) {
      _relay = relay;
      _fixedPortActive = true;
    } else {
      debugPrint(
        'NEXUS iroh: fixed UDP port $fixedPort is busy; keeping a random port',
      );
    }
  }

  /// Where a peer's frames come from, when the LAN has no route.
  String get ticket {
    final IrohEndpoint? endpoint = _endpoint;
    if (endpoint == null) return '';
    if (_fixedPortActive &&
        fixedPort > 0 &&
        endpoint is IrohFixedPortEndpoint) {
      return (endpoint as IrohFixedPortEndpoint).ticketOnPort(fixedPort);
    }
    return endpoint.ticket;
  }

  /// The readable half of the ticket, for the pairing sheet.
  String get shortCode => _endpoint?.shortCode ?? '';

  /// The plain sentence the Settings row and the pairing sheet show.
  String get sentence => irohStatusSentence(_status);

  /// Binds (or rebinds) the endpoint for [secret]. Never throws: a device that
  /// cannot start the link says so and keeps working on the LAN.
  Future<void> start(List<int>? secret) async {
    _secret = secret ?? _secret;
    if (!enabled) {
      _status = IrohStatus.off;
      notifyListeners();
      return;
    }
    if (_endpoint != null || _starting != null) return;
    if (secret == null || secret.isEmpty) {
      _status = IrohStatus.unavailable;
      notifyListeners();
      return;
    }
    _status = IrohStatus.starting;
    notifyListeners();
    _starting = () async {
      try {
        final IrohEndpoint endpoint = await _bindEndpoint(secret);
        if (!enabled) {
          await endpoint.close();
          _status = IrohStatus.off;
          return;
        }
        _endpoint = endpoint;
        await _maybeStartFixedPort(endpoint);
        _status = IrohStatus.ready;
        _acceptLoop(endpoint);
      } catch (error) {
        // The type only: a stack trace from FFI can carry paths, and the one
        // thing that must never reach a log is a key.
        debugPrint('NEXUS iroh: could not start (${error.runtimeType})');
        _status = IrohStatus.unavailable;
      } finally {
        _starting = null;
        notifyListeners();
      }
    }();
    await _starting;
  }

  /// The switch. Turning it off closes the endpoint and every shim it made, so
  /// no iroh code path can run afterwards.
  Future<void> setEnabled(bool value, {List<int>? secret}) async {
    if (enabled == value) return;
    enabled = value;
    if (!value) {
      await _closeEndpoint();
      _status = IrohStatus.off;
      notifyListeners();
      return;
    }
    await start(secret ?? _secret);
  }

  /// A loopback socket to [peer], or null when there is no route.
  ///
  /// Called by the mesh only after every LAN address has failed, which is what
  /// keeps the direct local path first.
  Future<Socket?> linkTo(String peerId, String peerTicket) async {
    if (!enabled || _status != IrohStatus.ready) return null;
    final IrohEndpoint? endpoint = _endpoint;
    if (endpoint == null || peerTicket.isEmpty) return null;
    try {
      final IrohPipe pipe = await endpoint
          .dial(peerTicket)
          .timeout(attachTimeout);
      return await _attach(pipe);
    } on TimeoutException {
      debugPrint('NEXUS iroh: no route in time');
      return null;
    } catch (error) {
      // The message, not a stack: "connection refused" is the useful half and
      // it carries no key.
      debugPrint('NEXUS iroh: dial failed (${error.runtimeType})');
      return null;
    }
  }

  /// Dial a paired peer on the split ALPN over this same endpoint. Returns
  /// null when the lab is off, the link is not ready, or there is no direct
  /// route in time. No relay and no hosted discovery is ever consulted.
  Future<IrohPipe?> dialSplit(String peerTicket) async {
    if (!enabled || _status != IrohStatus.ready) return null;
    final IrohEndpoint? endpoint = _endpoint;
    if (endpoint == null || peerTicket.isEmpty) return null;
    try {
      return await endpoint
          .dialAlpn(peerTicket, kSplitAlpn)
          .timeout(attachTimeout);
    } on TimeoutException {
      debugPrint('NEXUS iroh: no direct split route in time');
      return null;
    } catch (error) {
      debugPrint('NEXUS iroh: split dial failed (${error.runtimeType})');
      return null;
    }
  }

  /// Whether this link refuses relays and hosted discovery. Constant true:
  /// the endpoint is bound with RelayMode.disabled and a null address lookup.
  bool get relaysDisabled => true;

  void _acceptLoop(IrohEndpoint endpoint) {
    unawaited(() async {
      while (enabled && identical(_endpoint, endpoint)) {
        try {
          final IrohInbound? inbound = await endpoint.accept();
          if (inbound == null) return;
          if (inbound.alpn == kSplitAlpn) {
            final void Function(IrohPipe)? handler = onSplitInbound;
            if (handler == null) {
              await inbound.pipe.close();
            } else {
              handler(inbound.pipe);
            }
            continue;
          }
          if (inbound.alpn != kNexusIrohAlpn) {
            await inbound.pipe.close();
            continue;
          }
          final Socket socket = await _attach(inbound.pipe);
          onInbound?.call(socket);
        } catch (error) {
          debugPrint('NEXUS iroh: inbound failed (${error.runtimeType})');
          if (!enabled || !identical(_endpoint, endpoint)) return;
          // A refused or broken incoming connection must not end the loop, and
          // must not spin it either.
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
      }
    }());
  }

  /// Turns one pipe into the socket a `Socket`-shaped mesh can use.
  ///
  /// The mesh keeps the client half; bytes it writes arrive on the server half
  /// and are pumped into iroh, and bytes from the peer are written back into
  /// the client half for the mesh's frame decoder. Both directions carry
  /// already-encrypted frames.
  Future<Socket> _attach(IrohPipe pipe) async {
    final ServerSocket server = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final Socket client = await Socket.connect(server.address, server.port);
    final Socket serverSide = await server.first;
    await server.close();
    // A socket closed by the mesh (or a broken pipe) reports through `done`,
    // and an unhandled `done` error would surface as a crash in the zone that
    // happened to be running. The pumps below already decide what a close
    // means; these only stop the same event arriving twice.
    unawaited(client.done.catchError((Object _) => null));
    unawaited(serverSide.done.catchError((Object _) => null));
    _shims
      ..add(client)
      ..add(serverSide);
    late final StreamSubscription<List<int>> toPipe;
    bool pipeClosed = false;
    toPipe = serverSide.listen(
      (List<int> bytes) {
        // Backpressure: pause the local read until this write lands, so a
        // slow peer cannot make an unbounded queue of writes in memory.
        toPipe.pause();
        unawaited(
          pipe
              .write(bytes)
              .catchError((Object _) {
                unawaited(pipe.close());
              })
              .whenComplete(() {
                if (!pipeClosed) toPipe.resume();
              }),
        );
      },
      onError: (_) {
        pipeClosed = true;
        unawaited(pipe.close());
      },
      onDone: () {
        pipeClosed = true;
        unawaited(pipe.close());
      },
      cancelOnError: false,
    );
    _pumps.add(toPipe);
    // Peer bytes go in on the server half, not the client half: a socket's
    // `add` writes to the *other* end's read stream. Writing on `client` would
    // loop the frame out through the pump, and the mesh would never see it.
    late final StreamSubscription<List<int>> fromPipe;
    fromPipe = pipe.incoming.listen(
      (List<int> bytes) {
        try {
          serverSide.add(bytes);
        } catch (_) {
          // The mesh hung up: nothing is left to deliver to.
          unawaited(pipe.close());
          return;
        }
        // Pause this direction until the socket has flushed, so a peer that
        // sends faster than the mesh reads cannot grow memory without bound.
        fromPipe.pause();
        unawaited(
          serverSide
              .flush()
              .catchError((Object _) {
                serverSide.destroy();
              })
              .whenComplete(() {
                if (!_pumps.contains(fromPipe)) return;
                fromPipe.resume();
              }),
        );
      },
      onError: (_) => serverSide.destroy(),
      onDone: serverSide.destroy,
      cancelOnError: false,
    );
    _pumps.add(fromPipe);
    return client;
  }

  Future<void> _closeEndpoint() async {
    final IrohEndpoint? endpoint = _endpoint;
    _endpoint = null;
    final IrohUdpRelay? relay = _relay;
    _relay = null;
    _fixedPortActive = false;
    await relay?.close();
    for (final StreamSubscription<List<int>> pump in _pumps) {
      await pump.cancel();
    }
    _pumps.clear();
    for (final Socket socket in _shims) {
      socket.destroy();
    }
    _shims.clear();
    await endpoint?.close();
  }

  @override
  void dispose() {
    unawaited(_closeEndpoint());
    super.dispose();
  }
}

/// Forwards UDP for one iroh endpoint on a fixed local port.
///
/// The endpoint itself binds a random port. This listens on [fixedPort] and
/// gives each remote peer its own loopback socket to the endpoint, so the
/// endpoint sees a normal UDP peer and replies through the same path. The
/// ticket advertises [fixedPort] only, so the port a firewall must allow never
/// changes and the ticket stays stable across restarts.
class IrohUdpRelay {
  IrohUdpRelay({
    required this.fixedPort,
    required this.localPort,
    this.idleTimeout = const Duration(seconds: 180),
  });

  final int fixedPort;
  final int localPort;
  final Duration idleTimeout;

  RawDatagramSocket? _external;
  final Map<String, _RelayFlow> _flows = <String, _RelayFlow>{};
  final Set<String> _opening = <String>{};
  bool _closed = false;

  /// Test seam: replace the per-source upstream bind. Production leaves this
  /// null and binds an ephemeral loopback socket.
  @visibleForTesting
  Future<RawDatagramSocket> Function()? debugBindUpstream;

  bool get running => _external != null;

  @visibleForTesting
  int get debugFlowCount => _flows.length;

  @visibleForTesting
  int get debugInFlightCount => _flows.length + _opening.length;

  /// Test seam: feed one datagram through the same admission path as a real
  /// relay packet, so a concurrent burst can be exercised deterministically.
  @visibleForTesting
  Future<void> debugForward(Datagram datagram) => _forwardToEndpoint(datagram);

  /// Binds [fixedPort]. Returns false when that port is already in use.
  Future<bool> start() async {
    if (_external != null) return true;
    final RawDatagramSocket socket;
    try {
      socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        fixedPort,
        reuseAddress: false,
      );
    } on SocketException {
      return false;
    }
    if (_closed) {
      socket.close();
      return false;
    }
    _external = socket;
    socket.listen((RawSocketEvent event) {
      if (event != RawSocketEvent.read) return;
      Datagram? datagram;
      while ((datagram = socket.receive()) != null) {
        unawaited(_forwardToEndpoint(datagram!));
      }
    });
    return true;
  }

  Future<void> _forwardToEndpoint(Datagram datagram) async {
    if (_closed) return;
    final String key = '${datagram.address.address}:${datagram.port}';
    _RelayFlow? flow = _flows[key];
    if (flow == null) {
      // Reserve the slot before awaiting bind: a burst from many fake sources
      // must not all pass the cap check and then create sockets past it. One
      // pending bind per peer key also stops duplicate sockets for one source.
      if (_opening.contains(key)) return;
      if (_flows.length + _opening.length >= 256) {
        _prune();
        if (_flows.length + _opening.length >= 256) return;
      }
      _opening.add(key);
      final RawDatagramSocket upstream;
      try {
        upstream =
            await (debugBindUpstream?.call() ??
                RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0));
      } catch (_) {
        _opening.remove(key);
        return;
      }
      _opening.remove(key);
      if (_closed) {
        upstream.close();
        return;
      }
      flow = _RelayFlow(datagram.address, datagram.port, upstream);
      _flows[key] = flow;
      final _RelayFlow created = flow;
      upstream.listen((RawSocketEvent event) {
        if (event != RawSocketEvent.read) return;
        Datagram? reply;
        while ((reply = upstream.receive()) != null) {
          created.last = DateTime.now();
          try {
            _external?.send(reply!.data, created.peerAddress, created.peerPort);
          } catch (_) {
            // The fixed port closed while a reply was arriving.
          }
        }
      });
    }
    flow.last = DateTime.now();
    try {
      flow.upstream.send(
        datagram.data,
        InternetAddress.loopbackIPv4,
        localPort,
      );
    } catch (_) {
      // Upstream closed during shutdown.
    }
    _prune();
  }

  void _prune() {
    final DateTime cutoff = DateTime.now().subtract(idleTimeout);
    final List<String> dead = <String>[];
    _flows.forEach((String key, _RelayFlow flow) {
      if (flow.last.isBefore(cutoff)) dead.add(key);
    });
    for (final String key in dead) {
      _flows.remove(key)?.upstream.close();
    }
  }

  Future<void> close() async {
    _closed = true;
    for (final _RelayFlow flow in _flows.values) {
      flow.upstream.close();
    }
    _flows.clear();
    _opening.clear();
    final RawDatagramSocket? socket = _external;
    _external = null;
    socket?.close();
  }
}

class _RelayFlow {
  _RelayFlow(this.peerAddress, this.peerPort, this.upstream);

  final InternetAddress peerAddress;
  final int peerPort;
  final RawDatagramSocket upstream;
  DateTime last = DateTime.now();
}
