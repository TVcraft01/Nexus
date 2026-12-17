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
import 'package:flutter/foundation.dart' show ChangeNotifier, debugPrint;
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

/// The real endpoint: iroh's QUIC stack through the Flutter plugin.
///
/// Nothing here is logged. The secret key is bytes in memory, the ticket is
/// public, and a failure says what kind of failure it was without printing
/// either.
class IrohFlutterEndpoint implements IrohEndpoint {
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
      alpns: <List<int>>[
        utf8.encode(kNexusIrohAlpn),
        utf8.encode(kSplitAlpn),
      ],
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
    final (send, recv) = await connection
        .acceptBi()
        .timeout(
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
    final String normalised =
        body.replaceAll('-', '+').replaceAll('_', '/');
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
  });

  /// The native bind, behind a function so a test can hand over a fake
  /// endpoint without the Rust core.
  final Future<IrohEndpoint> Function(List<int> secret) _bindEndpoint;

  /// How long a dial may take before it counts as no route.
  final Duration attachTimeout;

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
  final List<StreamSubscription<List<int>>> _pumps = <StreamSubscription<List<int>>>[];
  final List<Socket> _shims = <Socket>[];
  Future<void>? _starting;

  /// Where a peer's frames come from, when the LAN has no route.
  String get ticket => _endpoint?.ticket ?? '';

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
      debugPrint('NEXUS iroh: no route to $peerId in time');
      return null;
    } catch (error) {
      // The message, not a stack: "connection refused" is the useful half and
      // it carries no key.
      debugPrint('NEXUS iroh: dial failed ($error)');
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
          final Socket socket = await _attach(inbound.pipe);
          onInbound?.call(socket);
        } catch (error) {
          debugPrint('NEXUS iroh: inbound failed ($error)');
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
    _pumps.add(
      serverSide.listen(
        (List<int> bytes) => unawaited(pipe.write(bytes)),
        onError: (_) => unawaited(pipe.close()),
        onDone: () => unawaited(pipe.close()),
        cancelOnError: false,
      ),
    );
    // Peer bytes go in on the server half, not the client half: a socket's
    // `add` writes to the *other* end's read stream. Writing on `client` would
    // loop the frame out through the pump, and the mesh would never see it.
    _pumps.add(
      pipe.incoming.listen(
        (List<int> bytes) {
          try {
            serverSide.add(bytes);
          } catch (_) {
            // The mesh hung up: nothing is left to deliver to.
            unawaited(pipe.close());
          }
        },
        onError: (_) => serverSide.destroy(),
        onDone: serverSide.destroy,
        cancelOnError: false,
      ),
    );
    return client;
  }

  Future<void> _closeEndpoint() async {
    final IrohEndpoint? endpoint = _endpoint;
    _endpoint = null;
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
