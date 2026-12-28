// Files between two phones on the same Wi-Fi, without a server in the middle.
//
// Each device runs a small HTTP listener and dials the other's directly. A
// transfer is three steps that the rest of the app can describe in one
// sentence:
//
//   1. `GET /nexus/hello` asks "are you there?" and gets a fresh nonce back.
//   2. The sender signs `sender|nonce|filename|size` with the receiver's
//      pairing token (the secret on its QR, stored when it was scanned) and
//      POSTs the bytes with that signature.
//   3. The receiver verifies the signature against the token it knows it
//      owns, consumes the nonce, writes the file, and answers.
//
// The token itself never crosses the wire: the signature is an HMAC, the nonce
// is single-use and short-lived, and a request with no valid signature is
// refused before a byte of its body is read. A stranger on the same Wi-Fi can
// find the server — `hello` is deliberately public so devices can see each
// other — but cannot make it accept a file.
//
// This is the transport the "Send to…" sheet has been waiting for. It is
// deliberately not the mesh's TCP protocol: that protocol is a framed,
// encrypted session between MeshService instances, and these endpoints are
// plain HTTP so a request can be read, signed and answered in one round trip.
// What both sides do share is the pairing record, which is the only thing a
// transfer needs to be allowed.
//
// The launched app now runs a mesh as well, which is why this link listens on
// 51821 rather than the mesh's 51820 — see [kFileTransferPort].
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart'
    show ChangeNotifier, debugPrint, visibleForTesting;
import 'package:path_provider/path_provider.dart'
    show getApplicationDocumentsDirectory;

import '../core/crypto.dart' show constantTimeEquals;
import '../core/file_link.dart' show FileSendResult, FileTransport;
import '../core/link_tls.dart';
import '../core/pair_invite.dart' show PairIdentity;
import '../core/pair_token.dart' show PairToken;
import '../core/private_file.dart';
import '../core/paired_devices.dart' show PairedDevice, PairedDevices;
import '../core/store.dart' show ControlPath;

/// The port the listener answers on, and the one a pairing code advertises.
///
/// It used to be 51820 — the mesh's default port — because on a build with no
/// mesh the HTTP listener was the only thing that could answer there. Now the
/// mesh owns 51820 on the launched path, so the link lives one port up and a
/// scanning device learns it from the pairing code's own `port` field.
const int kFileTransferPort = 51821;

/// The port this link used before the mesh owned the launched path.
///
/// Still tried first when binding (see [FileTransferService.start]): a build
/// with no mesh listening on 51820 keeps answering where existing pairings
/// expect it, and a build whose mesh took 51820 lands on [kFileTransferPort].
/// It is also the port older pairing records carry, which is why dialling has
/// to ask rather than assume — see `FileTransferService._portToDial`.
const int kLegacyFileTransferPort = 51820;

/// Where liveness and the transfer nonce are asked for.
const String kNexusHelloPath = '/nexus/hello';

/// Where bytes are posted.
const String kNexusFilePath = '/nexus/file';

/// The two control nudges a paired device may send: a ping, and one trackpad
/// movement. Both are deliberately small, body-only requests — no file access,
/// no state that outlives the notification or the pointer movement.
const String kNexusPingPath = '/nexus/ping';
const String kNexusMousePath = '/nexus/mouse';

/// Where a spoken desktop command goes: one short line for the PC's desktop
/// action router, signed and gated by the same control permission as the
/// trackpad.
const String kNexusActionPath = '/nexus/action';

/// How long one spoken desktop command may take to reach the PC. Longer than
/// the 1.4 s liveness probe because the PC queues the work on its UI thread
/// before it answers.
const Duration kActionTimeout = Duration(seconds: 5);

/// How much a mouse body may be. A movement is two numbers; anything larger is
/// not one, and a server that read it would be reading an attack.
const int kMaxMouseBody = 4096;

/// Largest file this device will accept from a paired peer. Same ceiling as
/// the PC side; a bigger request is refused before a byte reaches disk.
const int kMaxUploadBytes = 512 * 1024 * 1024;

/// Headroom kept free besides the upload itself so a full disk cannot leave
/// the received store with a half-written or unreadable file.
const int kTransferHeadroomBytes = 16 * 1024 * 1024;

/// How many requests the listener handles at once. A flood past this gets
/// 503 instead of growing the process without bound.
const int kMaxActiveRequests = 32;

/// Same unauthenticated `/nexus/hello` bounds as the PC side: one address may
/// mint 30 nonces a minute, the source table stays at 1024, and the nonce table
/// stays at 256 by evicting the oldest.
const int kMaxHelloPerIp = 30;
const int kMaxHelloSources = 1024;
const Duration kHelloRateWindow = Duration(seconds: 60);
const int kMaxTransferNonces = 256;

/// Total wall-clock limit for one upload body, matching the PC deadline.
const Duration kUploadTotalTimeout = Duration(minutes: 15);

/// Header names, spelled once. A test asserts on these rather than on strings
/// repeated in the client and the server.
const String kHeaderDevice = 'x-nexus-device';
const String kHeaderName = 'x-nexus-name';
const String kHeaderNonce = 'x-nexus-nonce';
const String kHeaderSignature = 'x-nexus-signature';
const String kHeaderFilename = 'x-nexus-filename';
const String kHeaderSize = 'x-nexus-size';

/// When the sender minted the control request, in milliseconds since the
/// epoch — the same unit the mesh's own frames use. A request outside
/// [kControlClockWindow] of now is refused, so a captured one cannot be
/// replayed tomorrow.
const String kHeaderTimestamp = 'x-nexus-ts';

/// How far a control request's timestamp may be from this device's clock.
///
/// Two minutes is wide enough for two phones whose clocks disagree by a
/// minute and narrow enough that a captured ping is worthless by the time
/// anybody reads the log. The nonce cache closes the window inside it.
const Duration kControlClockWindow = Duration(seconds: 120);

/// How many spent control nonces are remembered before the oldest is dropped.
/// Expiry already bounds this; the cap keeps a token-holding peer from growing
/// it without limit.
const int kMaxControlNonces = 4096;

/// How long an offered nonce is worth. Long enough for a photo's body to start
/// on a slow phone, short enough that a captured request cannot be replayed
/// tomorrow.
const Duration kTransferNonceValidity = Duration(seconds: 45);

/// How long the liveness question may take. A device that has not answered in
/// this window is not one the sheet should keep a user waiting for.
const Duration kTransferProbeTimeout = Duration(milliseconds: 1400);

/// The canonical string the signature covers. One function, so the sender and
/// the receiver cannot sign different things.
String transferSignaturePayload({
  required String senderId,
  required String nonce,
  required String filename,
  required int size,
}) => 'nexus/transfer/v1|$senderId|$nonce|$filename|$size';

/// The canonical string a ping signs.
///
/// A ping has no body, so the kind is the whole payload — but it is still in
/// the string: a signature over `…|mouse|…` must never verify for a ping, or
/// a captured movement could be replayed as a nudge (or the reverse).
String pingSignaturePayload({
  required String senderId,
  required String nonce,
  required int ts,
}) => 'nexus/control/v1|$senderId|$nonce|$ts|ping';

/// The canonical string a trackpad movement signs, body included.
///
/// The coordinates are in the string because otherwise the body would be the
/// one part of a signed request an attacker could change: the nonce still
/// blocks an outright replay, but signing the movement costs one line and
/// removes the question.
String mouseSignaturePayload({
  required String senderId,
  required String nonce,
  required int ts,
  required double dx,
  required double dy,
  required bool click,
}) =>
    'nexus/control/v1|$senderId|$nonce|$ts|mouse|'
    '${wireNumber(dx)}|${wireNumber(dy)}|${click ? 1 : 0}';

/// The canonical string a spoken desktop command signs. The command line is
/// in the string, so the body cannot be changed without breaking the proof.
String actionSignaturePayload({
  required String senderId,
  required String nonce,
  required int ts,
  required String command,
}) => 'nexus/control/v1|$senderId|$nonce|$ts|action|$command';

/// The one spelling of a coordinate on the wire, for both the signer and the
/// verifier.
///
/// `double.toString()` is stable for the same double, but a JSON round trip
/// and a fixed format cannot disagree about rounding, and four decimals is far
/// finer than a gesture. One function so the two sides can never sign
/// different strings from the same movement.
String wireNumber(double value) => value.toStringAsFixed(4);

/// One file that arrived here.
class ReceivedFile {
  const ReceivedFile({
    required this.path,
    required this.name,
    required this.fromId,
    required this.fromName,
    required this.at,
  });

  /// Where it was saved, inside this app's own received folder.
  final String path;

  /// The name the sender's device gave it, tidied of any path.
  final String name;

  /// Who sent it, as the request said. The token proves they saw this device's
  /// QR; the name is their claim, shown so the bubble can say who it was.
  final String fromId;
  final String fromName;

  final DateTime at;

  /// Whether the thread should draw it as a picture rather than a file chip.
  bool get isImage => isImageName(name);

  @override
  String toString() => 'ReceivedFile($name from $fromName)';
}

/// What `hello` answers: who is there, and the nonce for one transfer.
class FileTransferHello {
  const FileTransferHello({
    required this.deviceId,
    required this.deviceName,
    required this.nonce,
  });

  final String deviceId;
  final String deviceName;
  final String nonce;
}

/// A ping that arrived from another device.
class NexusPing {
  const NexusPing({
    required this.deviceId,
    required this.deviceName,
    required this.at,
    this.verified = false,
  });

  final String deviceId;

  /// The name the sender claimed. It is shown, not trusted: a ping carries no
  /// data and changes nothing, so the worst a false name can do is mislabel a
  /// notification.
  final String deviceName;
  final DateTime at;

  /// Whether the sender proved it holds this device's transfer token.
  ///
  /// False is the one-way-pairing case: a device that this shell scanned holds
  /// only its *own* token, so it has nothing to sign with, and the request is
  /// accepted because the sender is a device this shell knows — with the name
  /// taken from that record rather than from the request. The badge the shell
  /// adds says so; there is no state here that needs trusting beyond a label.
  final bool verified;

  @override
  String toString() => 'NexusPing($deviceName${verified ? '' : ', unverified'})';
}

/// One movement from the phone's trackpad.
///
/// [dx] and [dy] are relative CSS pixels since the last frame; [click] marks a
/// tap rather than a move. The receiver logs and republishes this today — the
/// platform pointer bridge is deliberately not invented here.
class NexusMouseEvent {
  const NexusMouseEvent({
    required this.dx,
    required this.dy,
    this.click = false,
  });

  final double dx;
  final double dy;
  final bool click;

  @override
  String toString() => 'NexusMouseEvent($dx, $dy, click: $click)';
}

/// What sending a control request concluded, in the one sentence the card shows.
class NexusRequestResult {
  const NexusRequestResult({required this.ok, required this.message});

  final bool ok;
  final String message;
}

/// Whether [name] is a picture the thread can show.
bool isImageName(String name) {
  final String lower = name.toLowerCase();
  for (final String extension in const <String>[
    '.png',
    '.jpg',
    '.jpeg',
    '.webp',
    '.gif',
    '.bmp',
    '.heic',
    '.heif',
  ]) {
    if (lower.endsWith(extension)) return true;
  }
  return false;
}

/// What one control request earned: a proof, a known sender, or nothing.
class _ControlGate {
  const _ControlGate({
    required this.verified,
    required this.name,
    required this.path,
  }) : rejected = false;

  const _ControlGate.refused()
    : verified = false,
      name = '',
      path = null,
      rejected = true;

  /// True when the signature verified against one of the keys this pair may
  /// share.
  final bool verified;

  /// The name to show: this shell's own name for a known device, or the
  /// claimed one for a proved sender it has no record of.
  final String name;

  /// Which proof was accepted, for the meter — null when nothing was accepted.
  ///
  /// The gate already knew this: it tries the derived key and the token in
  /// turn. Answering with the path rather than a bool is what lets
  /// `NexusStore.noteControlPath` count three separate deletion criteria
  /// instead of one number that cannot name the path it measures.
  final ControlPath? path;

  /// True when the request must be answered with 401.
  final bool rejected;
}

/// The listener, the sender, and the list of what arrived.
class FileTransferService extends ChangeNotifier implements FileTransport {
  FileTransferService({
    int? port,
    Future<Directory?> Function()? directory,
    String? token,
    @visibleForTesting List<int>? bindLadder,
  }) : port = port ?? kFileTransferPort,
       _explicitPort = port != null,
       _debugBindLadder = bindLadder,
       _directory = directory ?? _defaultDirectory,
       _tokenOverride = token;

  /// Test seam, in the same shape as the rest of the app: a widget test states
  /// a service rather than opening a socket. The app never sets it.
  ///
  /// Named `debugOverride` rather than `override` because a static field with
  /// that name shadows the `@override` annotation inside this class.
  @visibleForTesting
  static FileTransferService Function()? debugOverride;

  static FileTransferService? _instance;

  /// The app-wide service.
  static FileTransferService get instance =>
      debugOverride?.call() ?? (_instance ??= FileTransferService());

  /// Forgets the app-wide service. Tests use it; the app never does.
  /// Test seams for the free-space check and the receiver clock. The app never
  /// sets them; tests use them to prove a full disk and a clock change without
  /// touching the machine's clock or filling its disk.
  @visibleForTesting
  static Future<int?> Function(String directoryPath)? debugFreeSpaceProbe;

  @visibleForTesting
  static DateTime Function()? debugNow;

  @visibleForTesting
  static void debugReset() {
    _instance = null;
    debugFreeSpaceProbe = null;
    debugNow = null;
  }

  /// The port asked for — and, when this is the app's own service, the port a
  /// peer that carries no port of its own is expected to answer on.
  ///
  /// [boundPort] is the one actually listening, which can differ: the app's
  /// service walks the ladder in [start], and a test may ask for port 0.
  final int port;

  /// True when a port was stated explicitly, which replaces the ladder with
  /// that one port. A test that binds its own ephemeral port must not be
  /// surprised by the app's ladder trying 51820 first.
  final bool _explicitPort;

  /// A ladder a test states, over the one this build would use.
  ///
  /// The shipped ladder names two fixed ports, and a test that occupies them to
  /// watch the walk would be competing with every other test isolate on the
  /// machine — the port lottery this suite has been bitten by before. A stated
  /// ladder exercises the walk on ports the test itself holds.
  final List<int>? _debugBindLadder;

  int get boundPort => _server?.port ?? _boundPort;
  int _boundPort = 0;

  /// The port each device answered [kNexusHelloPath] on, for this session.
  ///
  /// Dialling is the one place a stale pairing record costs a round trip
  /// instead of being visible, so the first answer is kept: a ping loop or a
  /// second transfer should not re-probe.
  final Map<String, int> _dialPorts = <String, int>{};

  final Future<Directory?> Function() _directory;
  final String? _tokenOverride;

  HttpServer? _server;
  bool _running = false;
  bool _starting = false;
  String? _problem;
  String? _token;
  int _activeRequests = 0;

  /// Nonces offered by [start]-time, with the moment they stop being valid.
  final Map<String, DateTime> _nonces = <String, DateTime>{};

  /// Per-IP `/nexus/hello` attempt times inside [kHelloRateWindow].
  final Map<String, List<DateTime>> _helloAttempts =
      <String, List<DateTime>>{};

  /// Control-request nonces already spent, keyed `sender|nonce` with the
  /// moment the clock window closes. See [_rememberControlNonce].
  final Map<String, DateTime> _controlNonces = <String, DateTime>{};

  /// Senders that have proved the transfer token at least once this process.
  ///
  /// Once a device has shown it can sign, it never gets the unsigned path
  /// again: otherwise an attacker who can strip a header would get the weaker
  /// branch for a peer that had already demonstrated the stronger one. The set
  /// is per process on purpose — a restart forgets, and the badge is what the
  /// user sees either way.
  final Set<String> _signingPeers = <String>{};

  /// How the control endpoints find the name this shell stores for a paired
  /// device — and therefore whether the sender is paired at all.
  ///
  /// Set once by `main()`, which is the only place that holds both the shell's
  /// list and the mesh. Null is a service built on its own (every test, and any
  /// caller before the bootstrap runs), which falls back to the shell list
  /// alone. Returning null means "not a device this shell knows", and an
  /// unsigned request from one is refused.
  String? Function(String id)? peerNameLookup;

  /// The per-pair key the mesh derives for [id], or null when the mesh has no
  /// pairing to derive one from. Set once by `main()`.
  ///
  /// This is what closes the 3a residual gap: after a mesh pairing, each side
  /// can compute the other's control key from the pairing secret, so both
  /// directions sign and neither has to be told a secret. Null (a service built
  /// on its own, or a peer paired only through the shell) keeps the older
  /// rule: the transfer token verifies, and an unsigned request is metered.
  Future<String?> Function(String id)? peerControlKeyLookup;

  /// The per-pair key that signs file uploads to/from [id], or null when the
  /// mesh has no pairing to derive one from. Domain-separated from the control
  /// key so one signature can never stand in for the other.
  Future<String?> Function(String id)? peerFileKeyLookup;

  /// Whether [id] may send or receive files under this device's current scope
  /// for it. Set once by `main()`; null keeps the legacy unit-test behaviour.
  bool Function(String id)? peerFilesAllowed;

  /// The version [id] claimed in its presence frames, for the metering line.
  /// Claimed, not proven — enough to label a log, not to decide anything.
  String? Function(String id)? peerVersionLookup;

  /// Called once for every control request this device accepts, with the proof
  /// that was accepted.
  ///
  /// The deletion criteria are per path — "zero unsigned from a current
  /// build", "no pairing older than the mesh left" — and `debugPrint` is not
  /// readable on a released install, so `main()` counts them in the store. The
  /// log line above it is the same fact, for whoever has the console attached.
  void Function(ControlPath path, String peerId, String name, String version)?
      onControl;

  final StreamController<ReceivedFile> _incoming =
      StreamController<ReceivedFile>.broadcast();

  /// Pings that arrived here. The shell listens once, at the app root, so a
  /// ping is seen whichever tab happens to be open.
  final StreamController<NexusPing> _pings =
      StreamController<NexusPing>.broadcast();

  /// Trackpad movements that arrived here, for the desktop pointer bridge (and
  /// for the test that proves a movement crossed the wire intact).
  final StreamController<NexusMouseEvent> _mouse =
      StreamController<NexusMouseEvent>.broadcast();

  /// Kept alive between movements: a trackpad sends tens of requests a second,
  /// and a fresh TCP connection for each would be felt as lag on the glass.
  HttpClient? _mouseClient;
  String? _mousePin;
  LinkIdentity? _identity;

  /// The SHA-256 fingerprint (lowercase hex) of this device's TLS certificate.
  /// The pairing payload carries it so the peer can pin this listener.
  String get certFingerprint => _identity?.fingerprint ?? '';

  /// Files that arrived here, newest first — what a screen can list without
  /// remembering the stream.
  final List<ReceivedFile> _received = <ReceivedFile>[];

  /// Arrivals, for the thread to put a bubble up as they land.
  Stream<ReceivedFile> get incoming => _incoming.stream;

  /// Pings from paired devices. One subscription at the root of the app.
  Stream<NexusPing> get pings => _pings.stream;

  /// Trackpad movements from paired devices. Empty until a pointer bridge
  /// consumes it; the endpoint is real even while the bridge is a log line.
  Stream<NexusMouseEvent> get mouse => _mouse.stream;

  /// What has arrived this run, newest first.
  List<ReceivedFile> get received => List<ReceivedFile>.unmodifiable(_received);

  /// The token this device checks against. Empty until [start] has read it.
  String get token => _tokenOverride ?? _token ?? '';

  bool get running => _running;

  /// Why the listener could not open, or null. Like discovery's, this is a
  /// sentence for a screen, not an exception for a crash.
  String? get problem => _problem;

  /// Opens the listener. Safe to call twice, and safe to call when a previous
  /// attempt failed (the next call tries again).
  /// The ports to try, in the order that keeps both directions working.
  ///
  /// The legacy port comes first because a build with no mesh on 51820 is a
  /// build whose existing pairings dial 51820 — this service has to be there.
  /// On the launched path the mesh holds 51820, so the bind fails and the next
  /// rung ([port], 51821) wins; a host where both are busy still gets a socket
  /// rather than a dead link.
  List<int> get _bindLadder {
    final List<int>? stated = _debugBindLadder;
    if (stated != null && stated.isNotEmpty) return stated;
    return _explicitPort ? <int>[port] : <int>[kLegacyFileTransferPort, port, 0];
  }

  /// The ladder this service would walk, for a test that pins the order rather
  /// than occupying the ports.
  @visibleForTesting
  List<int> get debugBindLadder => _bindLadder;

  Future<void> start() async {
    if (_running || _starting) return;
    _starting = true;
    _problem = null;
    Object? lastError;
    try {
      _token = _tokenOverride ?? await PairToken.current();
      if (!LinkTls.debugUsePlainHttp) {
        _identity = await LinkIdentity.current();
      }
      for (final int candidate in _bindLadder) {
        try {
          final HttpServer server = await LinkTls.bindServer(
            _identity,
            InternetAddress.anyIPv4,
            candidate,
          );
          _server = server;
          _boundPort = server.port;
          break;
        } catch (error) {
          lastError = error;
        }
      }
      final HttpServer? server = _server;
      if (server == null) {
        _running = false;
        _problem =
            'File transfer could not open a port (tried '
            '${_bindLadder.join(', ')}) — $lastError';
        return;
      }
      // Idle sockets (including a stalled handshake/open request) do not
      // hold a worker forever.
      server.idleTimeout = const Duration(seconds: 10);
      await _cleanPartials();
      _running = true;
      server.listen(
        (HttpRequest request) => unawaited(_serve(request)),
        onError: (Object error) =>
            debugPrint('FILE LINK: listener error ${error.runtimeType}'),
        cancelOnError: false,
      );
      debugPrint('FILE LINK: listening on ${server.port}');
    } catch (error) {
      _running = false;
      _problem =
          'File transfer could not start on port $port — ${error.runtimeType}';
      debugPrint('FILE LINK: start failed (${error.runtimeType})');
    } finally {
      _starting = false;
      notifyListeners();
    }
  }

  /// Closes the listener. Tests call it; the app's process owns its server for
  /// as long as it lives.
  Future<void> stop() async {
    final HttpServer? server = _server;
    _server = null;
    final bool wasRunning = _running;
    _running = false;
    _nonces.clear();
    _helloAttempts.clear();
    // A port decided in this session is not a promise for the next one: a peer
    // that updates, or a network that changes under us, should be asked again.
    _dialPorts.clear();
    _mouseClient?.close(force: true);
    _mouseClient = null;
    _mousePin = null;
    try {
      await server?.close(force: true);
    } catch (_) {
      // A listener that is already gone is closed.
    }
    if (wasRunning) notifyListeners();
  }

  @override
  void dispose() {
    unawaited(stop());
    unawaited(_incoming.close());
    unawaited(_pings.close());
    unawaited(_mouse.close());
    super.dispose();
  }

  /// Whether [device] answers on its file port right now.
  ///
  /// Best-effort and bounded: the sheet asks this before offering a row as
  /// online, and the send itself asks again, because a device can go to sleep
  /// between the list and the tap.
  Future<bool> probe(PairedDevice device) async => await hello(device) != null;

  /// The `hello` answer, or null when the device does not answer within
  /// [kTransferProbeTimeout].
  Future<FileTransferHello?> hello(PairedDevice device) async {
    final String? address = _addressOf(device);
    if (address == null) return null;
    final int port = await _portToDial(device);
    final HttpClient client = LinkTls.pinnedClient(device.linkCertFingerprint);
    try {
      final HttpClientRequest request = await client
          .getUrl(
            Uri(
              scheme: LinkTls.scheme,
              host: address,
              port: port,
              path: kNexusHelloPath,
            ),
          )
          .timeout(kTransferProbeTimeout);
      final HttpClientResponse response = await request.close().timeout(
        kTransferProbeTimeout,
      );
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        return null;
      }
      final String body = await utf8.decodeStream(response);
      final Object? decoded = jsonDecode(body);
      if (decoded is! Map) return null;
      final String nonce = decoded['nonce']?.toString() ?? '';
      if (nonce.isEmpty) return null;
      return FileTransferHello(
        deviceId: decoded['id']?.toString() ?? '',
        deviceName: decoded['name']?.toString() ?? '',
        nonce: nonce,
      );
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Sends a ping to [device] — a POST to `/nexus/ping` carrying this device's
  /// id and name, signed when the pairing gave it something to sign with.
  ///
  /// [PairedDevice.code] is the receiver's transfer token as its QR carried it,
  /// so a device that scanned this one can prove the ping came from a holder of
  /// that token. A device this shell scanned holds only its *own* token and has
  /// nothing to sign with — the request goes unsigned, and the receiver accepts
  /// it only because it knows this device, with a badge that says so.
  Future<NexusRequestResult> ping(PairedDevice device) async {
    final String? address = _addressOf(device);
    if (address == null) {
      return NexusRequestResult(
        ok: false,
        message: '${device.name} hasn\'t shared an address yet.',
      );
    }
    final PairIdentity me = PairIdentity.current;
    final int port = await _portToDial(device);
    final HttpClient client = LinkTls.pinnedClient(device.linkCertFingerprint);
    try {
      final HttpClientRequest request = await client
          .postUrl(
            Uri(
              scheme: LinkTls.scheme,
              host: address,
              port: port,
              path: kNexusPingPath,
            ),
          )
          .timeout(kTransferProbeTimeout);
      final Map<String, String> headers = await _controlHeaders(
        key: await _controlKeyFor(device),
        senderId: me.id,
        senderName: me.name,
        canonical: (String nonce, int ts) => pingSignaturePayload(
          senderId: me.id,
          nonce: nonce,
          ts: ts,
        ),
      );
      request.headers
        ..set(kHeaderDevice, headers[kHeaderDevice]!)
        ..set(kHeaderName, headers[kHeaderName]!);
      request.contentLength = 0;
      for (final MapEntry<String, String> header in headers.entries) {
        if (header.key != kHeaderDevice && header.key != kHeaderName) {
          request.headers.set(header.key, header.value);
        }
      }
      final HttpClientResponse response = await request.close().timeout(
        kTransferProbeTimeout,
      );
      await response.drain<void>();
      if (response.statusCode == HttpStatus.ok) {
        return NexusRequestResult(
          ok: true,
          message: 'Ping sent to ${device.name}.',
        );
      }
      return NexusRequestResult(
        ok: false,
        message:
            '${device.name} refused the ping (HTTP ${response.statusCode}).',
      );
    } catch (error) {
      debugPrint('NEXUS ping: ${error.runtimeType}');
      return NexusRequestResult(
        ok: false,
        message:
            '${device.name} isn\'t reachable — check it is on this network '
            'and Nexus is open there.',
      );
    } finally {
      client.close(force: true);
    }
  }

  /// Sends one trackpad movement (or a tap) to [device]. Returns false when the
  /// peer cannot be reached or answers with an error.
  ///
  /// This is a best-effort stream of small requests, so failures are not thrown
  /// at the caller on every frame; the trackpad reports the first one and keeps
  /// trying, exactly as a remote would.
  Future<bool> sendMouse(
    PairedDevice device, {
    required double dx,
    required double dy,
    bool click = false,
  }) async {
    final String? address = _addressOf(device);
    if (address == null) return false;
    final PairIdentity me = PairIdentity.current;
    final int port = await _portToDial(device);
    if (_mouseClient == null || _mousePin != device.linkCertFingerprint) {
      _mouseClient?.close(force: true);
      _mousePin = device.linkCertFingerprint;
      _mouseClient = LinkTls.pinnedClient(device.linkCertFingerprint);
    }
    final HttpClient client = _mouseClient!;
    try {
      final HttpClientRequest request = await client
          .postUrl(
            Uri(
              scheme: LinkTls.scheme,
              host: address,
              port: port,
              path: kNexusMousePath,
            ),
          )
          .timeout(kTransferProbeTimeout);
      final Map<String, String> headers = await _controlHeaders(
        key: await _controlKeyFor(device),
        senderId: me.id,
        senderName: me.name,
        canonical: (String nonce, int ts) => mouseSignaturePayload(
          senderId: me.id,
          nonce: nonce,
          ts: ts,
          dx: dx,
          dy: dy,
          click: click,
        ),
      );
      request.headers
        ..contentType = ContentType.json
        ..set(kHeaderDevice, headers[kHeaderDevice]!)
        ..set(kHeaderName, headers[kHeaderName]!);
      for (final MapEntry<String, String> header in headers.entries) {
        if (header.key != kHeaderDevice && header.key != kHeaderName) {
          request.headers.set(header.key, header.value);
        }
      }
      request.write(
        jsonEncode(<String, Object>{
          'x': dx,
          'y': dy,
          if (click) 'click': true,
        }),
      );
      final HttpClientResponse response = await request.close().timeout(
        kTransferProbeTimeout,
      );
      await response.drain<void>();
      if (response.statusCode == HttpStatus.ok) return true;
    } catch (error) {
      debugPrint('NEXUS mouse: ${error.runtimeType}');
      // A kept-alive connection can be stale after the peer sleeps. Drop it so
      // the next movement opens a fresh one instead of failing forever.
      _mouseClient?.close(force: true);
      _mouseClient = null;
      _mousePin = null;
      return false;
    }
    return false;
  }

  /// Sends one spoken desktop command ("scroll down", "open calculator", …)
  /// to [device]. The PC decides what the words mean and runs its own safety:
  /// allow card for risky actions, no password fields, Nexus's own pointer.
  ///
  /// Returns the sentence the phone shows: sent, refused, or unreachable.
  Future<NexusRequestResult> sendAction(
    PairedDevice device,
    String command,
  ) async {
    final String? address = _addressOf(device);
    if (address == null) {
      return NexusRequestResult(
        ok: false,
        message: '${device.name} hasn\'t shared an address yet.',
      );
    }
    final PairIdentity me = PairIdentity.current;
    final int port = await _portToDial(device);
    final HttpClient client = LinkTls.pinnedClient(device.linkCertFingerprint);
    try {
      final HttpClientRequest request = await client
          .postUrl(
            Uri(
              scheme: LinkTls.scheme,
              host: address,
              port: port,
              path: kNexusActionPath,
            ),
          )
          .timeout(kActionTimeout);
      final Map<String, String> headers = await _controlHeaders(
        key: await _controlKeyFor(device),
        senderId: me.id,
        senderName: me.name,
        canonical: (String nonce, int ts) => actionSignaturePayload(
          senderId: me.id,
          nonce: nonce,
          ts: ts,
          command: command,
        ),
      );
      request.headers
        ..contentType = ContentType.json
        ..set(kHeaderDevice, headers[kHeaderDevice]!)
        ..set(kHeaderName, headers[kHeaderName]!);
      for (final MapEntry<String, String> header in headers.entries) {
        if (header.key != kHeaderDevice && header.key != kHeaderName) {
          request.headers.set(header.key, header.value);
        }
      }
      request.write(jsonEncode(<String, Object>{'command': command}));
      final HttpClientResponse response = await request.close().timeout(
        kActionTimeout,
      );
      final String body = await utf8.decodeStream(response).timeout(
        kActionTimeout,
      );
      if (response.statusCode == HttpStatus.ok) {
        return NexusRequestResult(ok: true, message: 'Sent to ${device.name}.');
      }
      String? peerMessage;
      try {
        final Object? decoded = jsonDecode(body);
        if (decoded is Map && decoded['message'] is String) {
          peerMessage = decoded['message'] as String;
        }
      } catch (_) {
        // A refusal without a sentence still has the status code below.
      }
      if (response.statusCode == HttpStatus.forbidden) {
        return NexusRequestResult(
          ok: false,
          message:
              peerMessage ??
              '${device.name} has not allowed this phone to control it yet.',
        );
      }
      return NexusRequestResult(
        ok: false,
        message:
            peerMessage ??
            '${device.name} refused the command (HTTP ${response.statusCode}).',
      );
    } catch (error) {
      debugPrint('NEXUS action: ${error.runtimeType}');
      return NexusRequestResult(
        ok: false,
        message:
            '${device.name} isn\'t reachable — check it is on this network '
            'and Nexus is open on the PC.',
      );
    } finally {
      client.close(force: true);
    }
  }

  /// Sends [path] to [device], reporting the fraction of the body written.
  @override
  Future<FileSendResult> send({
    required String path,
    required PairedDevice device,
    void Function(double progress)? onProgress,
  }) async {
    final String derivedFileKey = await _fileKeyForId(device.id) ?? '';
    final String key = derivedFileKey.isNotEmpty
        ? derivedFileKey
        : device.code.trim();
    if (key.isEmpty) {
      return FileSendResult(
        ok: false,
        message:
            'This pairing has no transfer token yet — scan '
            '${device.name}\'s QR code again to enable file transfer.',
      );
    }
    final String? address = _addressOf(device);
    if (address == null) {
      return FileSendResult(
        ok: false,
        message:
            '${device.name} hasn\'t said where it is — pair it again by '
            'scanning its QR code.',
      );
    }
    final File source = File(path);
    final FileSystemEntityType sourceType = FileSystemEntity.typeSync(
      path,
      followLinks: false,
    );
    if (sourceType == FileSystemEntityType.notFound) {
      return const FileSendResult(
        ok: false,
        message: 'That file is no longer on this device.',
      );
    }
    if (sourceType != FileSystemEntityType.file) {
      return const FileSendResult(
        ok: false,
        message: 'That file is not a regular file.',
      );
    }
    final int size = await source.length();
    final String name = _safeName(path.split(RegExp(r'[/\\]')).last);
    if (name.isEmpty) {
      return const FileSendResult(
        ok: false,
        message: 'That file name cannot be sent.',
      );
    }
    final FileTransferHello? helloAnswer = await hello(device);
    if (helloAnswer == null) {
      return FileSendResult(
        ok: false,
        message:
            '${device.name} isn\'t reachable — check it is on this network '
            'and Nexus is open there.',
      );
    }
    final PairIdentity me = PairIdentity.current;
    final String signature = await _sign(
      key: key,
      senderId: me.id,
      nonce: helloAnswer.nonce,
      filename: name,
      size: size,
    );
    // [hello] just resolved this — and cached it — so on a legacy record the
    // body goes to the port that answered rather than to a guess.
    final int port = await _portToDial(device);
    final HttpClient client = LinkTls.pinnedClient(device.linkCertFingerprint);
    try {
      final HttpClientRequest request = await client
          .postUrl(
            Uri(
              scheme: LinkTls.scheme,
              host: address,
              port: port,
              path: kNexusFilePath,
            ),
          )
          .timeout(kTransferProbeTimeout);
      request.headers
        ..set(kHeaderDevice, me.id)
        ..set(kHeaderName, me.name)
        ..set(kHeaderNonce, helloAnswer.nonce)
        ..set(kHeaderSignature, signature)
        ..set(kHeaderFilename, name)
        ..set(kHeaderSize, '$size');
      request.contentLength = size;
      final RandomAccessFile reader = await source.open();
      int sent = 0;
      double last = -1;
      try {
        while (true) {
          final List<int> chunk = await reader.read(64 * 1024);
          if (chunk.isEmpty) break;
          request.add(chunk);
          sent += chunk.length;
          final double progress = size <= 0 ? 1 : sent / size;
          if (progress - last >= 0.01 || progress >= 1) {
            last = progress;
            onProgress?.call(progress);
          }
          await request.flush().timeout(const Duration(seconds: 5));
        }
      } finally {
        await reader.close();
      }
      final HttpClientResponse response = await request.close();
      await response.drain<void>();
      if (response.statusCode == HttpStatus.ok) {
        onProgress?.call(1);
        return FileSendResult(
          ok: true,
          message: 'Sent $name to ${device.name} (${_size(sent)}).',
          path: path,
        );
      }
      if (response.statusCode == HttpStatus.unauthorized) {
        return FileSendResult(
          ok: false,
          message:
              '${device.name} refused the file — its pairing token no longer '
              'matches. Scan its QR code again to re-pair.',
        );
      }
      return FileSendResult(
        ok: false,
        message:
            '${device.name} refused the file (HTTP ${response.statusCode})',
      );
    } catch (error) {
      debugPrint('FILE LINK: send failed (${error.runtimeType})');
      return FileSendResult(
        ok: false,
        message:
            'The file stopped partway to ${device.name} — check the '
            'connection and try again.',
      );
    } finally {
      client.close(force: true);
    }
  }

  // --- the listener -----------------------------------------------------

  /// Removes `.part` files left by a crash during an earlier receive. Called
  /// at startup before any request is served, so nothing is still writing.
  Future<void> _cleanPartials() async {
    try {
      final Directory? folder = await _directory();
      if (folder == null) return;
      if (FileSystemEntity.typeSync(folder.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        return;
      }
      await for (final FileSystemEntity entity in folder.list(
        followLinks: false,
      )) {
        if (entity is! File) continue;
        if (!entity.path.endsWith('.part')) continue;
        if (FileSystemEntity.typeSync(entity.path, followLinks: false) !=
            FileSystemEntityType.file) {
          continue;
        }
        if (_isHardlinked(entity.path)) continue;
        await _deleteQuietly(entity);
      }
    } catch (_) {
      // A missing folder is not an error; the next save creates it.
    }
  }

  /// A folder that is really a directory, never a symlink or special file.
  /// A new folder is given the private owner-only mode; an existing folder is
  /// left with its current permissions so a revoked write cannot be undone.
  Future<Directory?> _checkedReceiveFolder() async {
    final Directory? folder = await _directory();
    if (folder == null) return null;
    FileSystemEntityType type = FileSystemEntity.typeSync(
      folder.path,
      followLinks: false,
    );
    if (type == FileSystemEntityType.notFound) {
      try {
        await folder.create(recursive: true);
      } catch (_) {
        return null;
      }
      makePrivatePath(folder.path, mode: '700');
      type = FileSystemEntity.typeSync(folder.path, followLinks: false);
    }
    if (type != FileSystemEntityType.directory) return null;
    return folder;
  }

  static bool _isHardlinked(String path) {
    if (!Platform.isLinux && !Platform.isMacOS && !Platform.isAndroid) {
      return false;
    }
    try {
      final ProcessResult result = Process.runSync('stat', <String>[
        '-c',
        '%h',
        path,
      ]);
      if (result.exitCode != 0) return true;
      final int? links = int.tryParse((result.stdout as String).trim());
      return links == null || links > 1;
    } catch (_) {
      return true;
    }
  }

  Future<int?> _freeSpaceBytes(String directory) async {
    final Future<int?> Function(String)? probe = debugFreeSpaceProbe;
    if (probe != null) {
      try {
        return await probe(directory);
      } catch (_) {
        return null;
      }
    }
    if (!Platform.isLinux && !Platform.isAndroid && !Platform.isMacOS) {
      return null;
    }
    try {
      final ProcessResult result = Process.runSync('df', <String>[
        '-Pk',
        directory,
      ]);
      if (result.exitCode != 0) return null;
      final List<String> lines = (result.stdout as String)
          .split('\n')
          .where((String l) => l.trim().isNotEmpty)
          .toList();
      if (lines.length < 2) return null;
      final List<String> parts = lines.last.trim().split(RegExp(r'\s+'));
      if (parts.length < 4) return null;
      final int? kb = int.tryParse(parts[3]);
      if (kb == null || kb < 0) return null;
      return kb * 1024;
    } catch (_) {
      return null;
    }
  }

  Future<bool> _hasSpaceFor(String directory, int bytes) async {
    final bool mustKnow =
        debugFreeSpaceProbe != null ||
        Platform.isLinux ||
        Platform.isAndroid ||
        Platform.isMacOS;
    if (!mustKnow) return true;
    final int? free = await _freeSpaceBytes(directory);
    if (free == null) return false;
    return free >= bytes + kTransferHeadroomBytes;
  }

  DateTime _now() => debugNow?.call() ?? DateTime.now();

  Future<void> _serve(HttpRequest request) async {
    if (_activeRequests >= kMaxActiveRequests) {
      try {
        await _json(request, HttpStatus.serviceUnavailable, <String, Object?>{
          'ok': false,
          'error': 'busy',
        });
      } catch (_) {}
      return;
    }
    _activeRequests++;
    try {
      // Reject absolute-form targets, chunked bodies and duplicate/control
      // headers before any route, matching the PC file-link server.
      if (request.uri.hasScheme || !request.uri.path.startsWith('/')) {
        await _json(request, HttpStatus.badRequest, <String, Object?>{
          'ok': false,
          'error': 'bad request target',
        });
        return;
      }
      String? badHeader;
      final bool needsLength = request.uri.path == kNexusHelloPath ||
          request.uri.path == kNexusFilePath;
      request.headers.forEach((String name, List<String> values) {
        if (values.length != 1) badHeader = name;
        final String v = values.isEmpty ? '' : values.join(',');
        if ((name == 'transfer-encoding' && needsLength) ||
            name == 'content-range' ||
            name == 'if-range') {
          badHeader = name;
        }
        if (v.length > 8192 ||
            v.codeUnits.any((int c) => c < 0x20 || c == 0x7f)) {
          badHeader = name;
        }
      });
      if (badHeader != null) {
        await _json(request, HttpStatus.badRequest, <String, Object?>{
          'ok': false,
          'error': 'bad header',
        });
        return;
      }
      if (request.method == 'GET' && request.uri.path == kNexusHelloPath) {
        await _answerHello(request);
        return;
      }
      if (request.method == 'POST' && request.uri.path == kNexusFilePath) {
        await _acceptFile(request);
        return;
      }
      if (request.method == 'POST' && request.uri.path == kNexusPingPath) {
        await _acceptPing(request);
        return;
      }
      if (request.method == 'POST' && request.uri.path == kNexusMousePath) {
        await _acceptMouse(request);
        return;
      }
      const Set<String> known = <String>{
        kNexusHelloPath,
        kNexusFilePath,
        kNexusPingPath,
        kNexusMousePath,
      };
      if (known.contains(request.uri.path)) {
        await _json(request, HttpStatus.methodNotAllowed, <String, Object?>{
          'ok': false,
          'error': 'method not allowed',
        });
        return;
      }
      await _json(request, HttpStatus.notFound, <String, Object?>{
        'ok': false,
        'error': 'not found',
      });
    } catch (error) {
      debugPrint('FILE LINK: request failed (${error.runtimeType})');
      try {
        await _json(request, HttpStatus.internalServerError, <String, Object?>{
          'ok': false,
          'error': 'server',
        });
      } catch (_) {
        // The connection may already be gone; the client will time out.
      }
    } finally {
      _activeRequests--;
    }
  }

  /// A ping is a nudge, not a transfer: gate it, then publish it.
  ///
  /// The gate is [_controlGate]: a signature that verifies against this
  /// device's token is proof; a request with no signature is accepted only from
  /// a device this shell has paired, and is marked unverified. A stranger on
  /// the network is refused with 401, which is what closes the surface
  /// `docs/notes/known-surfaces.md` recorded.
  Future<void> _acceptPing(HttpRequest request) async {
    final String senderId = request.headers.value(kHeaderDevice)?.trim() ?? '';
    final String rawSenderName =
        request.headers.value(kHeaderName)?.trim() ?? '';
    final String senderName = rawSenderName.length > 120
        ? rawSenderName.substring(0, 120)
        : rawSenderName;
    if (senderId.isEmpty || senderId.length > 128) {
      await _json(request, HttpStatus.badRequest, <String, Object?>{
        'ok': false,
        'error': 'missing device',
      });
      return;
    }
    // Drain an empty body so a keep-alive connection is reusable.
    await request.drain<void>();
    final _ControlGate gate = await _controlGate(
      request,
      senderId: senderId,
      claimedName: senderName,
      canonical: (String nonce, int ts) =>
          pingSignaturePayload(senderId: senderId, nonce: nonce, ts: ts),
    );
    if (gate.rejected) {
      await _json(request, HttpStatus.unauthorized, <String, Object?>{
        'ok': false,
        'error': 'control request not verified',
      });
      return;
    }
    final NexusPing ping = NexusPing(
      deviceId: senderId,
      deviceName: gate.name,
      at: DateTime.now(),
      verified: gate.verified,
    );
    _pings.add(ping);
    debugPrint(
      'NEXUS ping: a paired device'
      '${ping.verified ? '' : ' (unverified)'}',
    );
    // Every *accepted* request is counted, on whichever path it arrived: the
    // metered quantity is how often each proof is still doing real work, not
    // how often a stranger was turned away.
    if (gate.path != null) _noteControl(gate.path!, senderId, gate.name);
    await _json(request, HttpStatus.ok, <String, Object?>{'ok': true});
  }

  /// One trackpad movement. The endpoint is real; the pointer bridge that will
  /// consume [mouse] is not built yet, so this publishes the event and logs it
  /// rather than pretending to move a cursor.
  ///
  /// Refused unless the sender proved the token. A name is a label; a cursor is
  /// an effect on the machine, and the unsigned path exists only for a build
  /// that predates signing.
  Future<void> _acceptMouse(HttpRequest request) async {
    final String senderId = request.headers.value(kHeaderDevice)?.trim() ?? '';
    final String rawSenderName =
        request.headers.value(kHeaderName)?.trim() ?? '';
    final String senderName = rawSenderName.length > 120
        ? rawSenderName.substring(0, 120)
        : rawSenderName;
    if (senderId.isEmpty || senderId.length > 128) {
      await _json(request, HttpStatus.badRequest, <String, Object?>{
        'ok': false,
        'error': 'missing device',
      });
      return;
    }
    final List<int> body = <int>[];
    await for (final List<int> chunk in request) {
      if (body.length + chunk.length > kMaxMouseBody) {
        await _json(request, HttpStatus.badRequest, <String, Object?>{
          'ok': false,
          'error': 'body too large',
        });
        return;
      }
      body.addAll(chunk);
    }
    if (body.isEmpty) {
      await _json(request, HttpStatus.badRequest, <String, Object?>{
        'ok': false,
        'error': 'missing movement',
      });
      return;
    }
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(body));
    } catch (_) {
      decoded = null;
    }
    if (decoded is! Map) {
      await _json(request, HttpStatus.badRequest, <String, Object?>{
        'ok': false,
        'error': 'not json',
      });
      return;
    }
    final double? dx = (decoded['x'] as num?)?.toDouble();
    final double? dy = (decoded['y'] as num?)?.toDouble();
    if (dx == null || dy == null || !dx.isFinite || !dy.isFinite) {
      await _json(request, HttpStatus.badRequest, <String, Object?>{
        'ok': false,
        'error': 'x and y must be numbers',
      });
      return;
    }
    final bool click = decoded['click'] == true;
    final _ControlGate gate = await _controlGate(
      request,
      senderId: senderId,
      claimedName: senderName,
      canonical: (String nonce, int ts) => mouseSignaturePayload(
        senderId: senderId,
        nonce: nonce,
        ts: ts,
        dx: dx,
        dy: dy,
        click: click,
      ),
    );
    if (!gate.verified) {
      await _json(request, HttpStatus.unauthorized, <String, Object?>{
        'ok': false,
        'error': 'mouse needs a verified peer',
      });
      return;
    }
    final NexusMouseEvent event = NexusMouseEvent(
      dx: dx,
      dy: dy,
      click: click,
    );
    _mouse.add(event);
    debugPrint('NEXUS mouse: movement accepted');
    if (gate.path != null) _noteControl(gate.path!, senderId, gate.name);
    await _json(request, HttpStatus.ok, <String, Object?>{'ok': true});
  }

  /// The one decision both control endpoints make: may this request be shown,
  /// and was it proved?
  ///
  /// Three outcomes, in the order the security value runs:
  ///
  /// - **verified** — the signature verifies against one of the keys this pair
  ///   may share — the per-pair control key (both directions of a mesh
  ///   pairing), this device's own transfer token (the one-way case, where the
  ///   peer scanned this device), or both when the mesh knows a pairing and the
  ///   token is older than it — the timestamp is inside [kControlClockWindow],
  ///   and the nonce is fresh.
  /// - **unverified** — no signature, but the sender is a device this shell has
  ///   paired. That is the legacy case: a build that predates signing, or a
  ///   peer whose only secret travelled one way. It is metered, because the day
  ///   this stops happening is the day the path can be deleted. The name shown
  ///   is the one this shell stores for it, never the claimed one, so a forged
  ///   `x-nexus-name` has nowhere to surface.
  /// - **refused** — everything else. A deliberately signed request that does
  ///   not verify is never downgraded to the unverified path: a device that has
  ///   signed once is locked to signing for the life of the process.
  ///
  /// On a fresh install with no token of its own there is nothing to verify
  /// against, so every signed request is refused — and an unsigned one from a
  /// known device is accepted with the badge. That keeps a device usable before
  /// it has ever shown a QR.
  Future<_ControlGate> _controlGate(
    HttpRequest request, {
    required String senderId,
    required String claimedName,
    required String Function(String nonce, int ts) canonical,
  }) async {
    final String nonce = request.headers.value(kHeaderNonce)?.trim() ?? '';
    final String signature =
        request.headers.value(kHeaderSignature)?.trim() ?? '';
    final String rawTs = request.headers.value(kHeaderTimestamp)?.trim() ?? '';
    final String ownToken = token;
    // A mesh pairing gives both sides a per-pair key derived from a secret
    // neither side had to send. When there is one it is the *only* key this
    // peer may sign with: falling back to the device token would let a pairing
    // that has moved on keep accepting an old proof.
    final String? derivedKey = await _controlKeyForId(senderId);
    // Derived first, then the token: two proofs are both acceptable while
    // builds from before this pass are in the field, because the token is the
    // only thing such a receiver can check and the derived key is the only
    // thing the tokenless direction can produce. The pairs carry *which* key
    // verified, so the meter can say whether the token path is still doing
    // work on a shipped build rather than only that control is still working —
    // see `NexusStore.controlPathSeen` and `docs/notes/known-surfaces.md`.
    final List<(ControlPath, String)> accepted = <(ControlPath, String)>[
      if (derivedKey != null)
        (ControlPath.derived, derivedKey)
      else if (ownToken.isNotEmpty)
        (ControlPath.token, ownToken),
    ];
    final bool presentedSignature =
        nonce.isNotEmpty || signature.isNotEmpty || rawTs.isNotEmpty;

    if (presentedSignature) {
      final int? ts = int.tryParse(rawTs);
      // The clock check first: it is cheap, and it is the one refusal that does
      // not need the secret.
      if (nonce.isEmpty || signature.isEmpty || ts == null) {
        return const _ControlGate.refused();
      }
      final DateTime at = DateTime.fromMillisecondsSinceEpoch(ts);
      if (DateTime.now().difference(at).abs() > kControlClockWindow) {
        return const _ControlGate.refused();
      }
      if (accepted.isEmpty) {
        // Nothing to verify against: a signed request on a device that has no
        // token is a claim this build cannot check, so it is not accepted.
        return const _ControlGate.refused();
      }
      ControlPath? proved;
      for (final (ControlPath path, String key) in accepted) {
        if (constantTimeEquals(
          await _signRaw(key, canonical(nonce, ts)),
          signature,
        )) {
          proved = path;
          break;
        }
      }
      if (proved == null) {
        return const _ControlGate.refused();
      }
      // Only a verified request is allowed to spend a nonce, so garbage cannot
      // fill the cache.
      if (!_rememberControlNonce(senderId, nonce)) {
        return const _ControlGate.refused();
      }
      _signingPeers.add(senderId);
      final String? stored = _storedNameOf(senderId);
      return _ControlGate(
        verified: true,
        path: proved,
        name: stored ??
            (claimedName.isEmpty ? 'a paired device' : claimedName),
      );
    }

    // No signature at all. A peer that has proved the token before is not
    // allowed back onto this path — that is the downgrade.
    if (_signingPeers.contains(senderId)) {
      return const _ControlGate.refused();
    }
    final String? stored = _storedNameOf(senderId);
    if (stored == null) return const _ControlGate.refused();
    return _ControlGate(
      verified: false,
      path: ControlPath.unsigned,
      name: stored,
    );
  }

  /// The per-pair control key [id] may sign with, or null when the mesh has no
  /// pairing for it.
  Future<String?> _controlKeyForId(String id) async {
    final Future<String?> Function(String id)? lookup = peerControlKeyLookup;
    if (lookup == null) return null;
    try {
      final String? key = await lookup(id);
      return (key == null || key.isEmpty) ? null : key;
    } catch (_) {
      return null;
    }
  }

  /// The per-pair file-link key [id] may sign uploads with, or null when the
  /// mesh has no pairing for it.
  Future<String?> _fileKeyForId(String id) async {
    final Future<String?> Function(String id)? lookup = peerFileKeyLookup;
    if (lookup == null) return null;
    try {
      final String? key = await lookup(id);
      return (key == null || key.isEmpty) ? null : key;
    } catch (_) {
      return null;
    }
  }

  /// The key [device] is signed with: the per-pair control key when the mesh
  /// has a pairing, else the transfer token its row carries for a legacy pair.
  Future<String> _controlKeyFor(PairedDevice device) async {
    final String derived = await _controlKeyForId(device.id) ?? '';
    if (derived.isNotEmpty) return derived;
    return device.code.trim();
  }

  /// One line per acceptance, plus the per-path counter `main()` wires.
  ///
  /// The name is the one this shell stores, never the claimed one; the version
  /// is the peer's last presence claim, or `unknown` when it has never said.
  /// The path is the proof that was accepted, so a week of these lines answers
  /// "is the token path still used?" without a debugger attached.
  void _noteControl(ControlPath path, String senderId, String name) {
    final String version = peerVersionLookup?.call(senderId)?.trim() ?? '';
    final String shown = version.isEmpty ? 'unknown' : version;
    debugPrint('control: accepted path=${path.name}');
    onControl?.call(path, senderId, name, shown);
  }

  /// The name this shell stores for [id], or null when it is not a device this
  /// shell has paired.
  ///
  /// The lookup is the pairing check as well as the name: on this path the name
  /// is the only thing the answer decides, so one function keeps them from
  /// disagreeing.
  String? _storedNameOf(String id) {
    final String? Function(String id)? lookup = peerNameLookup;
    if (lookup != null) return lookup(id);
    for (final PairedDevice device in PairedDevices.instance.devices) {
      if (device.id == id) return device.name;
    }
    return null;
  }

  /// Records [nonce] as spent for [senderId], or answers false when it was
  /// already seen inside the window.
  bool _rememberControlNonce(String senderId, String nonce) {
    final DateTime now = DateTime.now();
    _controlNonces.removeWhere(
      (String _, DateTime expiry) => !expiry.isAfter(now),
    );
    final String key = '$senderId|$nonce';
    if (_controlNonces.containsKey(key)) return false;
    if (_controlNonces.length >= kMaxControlNonces) {
      // Evict the entry closest to expiring: dropping it only widens the window
      // for a request older than everything we remember, which the clock check
      // already bounds.
      String oldest = '';
      DateTime? oldestAt;
      for (final MapEntry<String, DateTime> entry in _controlNonces.entries) {
        if (oldestAt == null || entry.value.isBefore(oldestAt)) {
          oldestAt = entry.value;
          oldest = entry.key;
        }
      }
      _controlNonces.remove(oldest);
    }
    _controlNonces[key] = now.add(kControlClockWindow);
    return true;
  }

  bool _helloAllowed(String ip) {
    final DateTime now = DateTime.now();
    final DateTime cutoff = now.subtract(kHelloRateWindow);
    _helloAttempts.removeWhere((String _, List<DateTime> times) {
      times.removeWhere((DateTime at) => at.isBefore(cutoff));
      return times.isEmpty;
    });
    if (!_helloAttempts.containsKey(ip) &&
        _helloAttempts.length >= kMaxHelloSources) {
      return false;
    }
    final List<DateTime> times = _helloAttempts.putIfAbsent(
      ip,
      () => <DateTime>[],
    );
    if (times.length >= kMaxHelloPerIp) return false;
    times.add(now);
    return true;
  }

  Future<void> _answerHello(HttpRequest request) async {
    final String ip = request.connectionInfo?.remoteAddress.address ?? '';
    if (!_helloAllowed(ip)) {
      await _json(request, HttpStatus.tooManyRequests, <String, Object?>{
        'ok': false,
        'error': 'too many hello requests',
      });
      return;
    }
    _pruneNonces();
    final String nonce = _nonce();
    _nonces[nonce] = DateTime.now().add(kTransferNonceValidity);
    final PairIdentity me = PairIdentity.current;
    await _json(request, HttpStatus.ok, <String, Object?>{
      'ok': true,
      'app': 'nexus',
      'version': 1,
      'id': me.id,
      'name': me.name,
      'nonce': nonce,
    });
  }

  Future<void> _acceptFile(HttpRequest request) async {
    final HttpHeaders headers = request.headers;
    final String senderId = headers.value(kHeaderDevice)?.trim() ?? '';
    final String rawSenderName = headers.value(kHeaderName)?.trim() ?? '';
    final String senderName = rawSenderName.length > 120
        ? rawSenderName.substring(0, 120)
        : rawSenderName;
    final String nonce = headers.value(kHeaderNonce)?.trim() ?? '';
    final String signature = headers.value(kHeaderSignature)?.trim() ?? '';
    final String rawName = headers.value(kHeaderFilename)?.trim() ?? '';
    final int? size = int.tryParse(headers.value(kHeaderSize)?.trim() ?? '');
    final String expectedToken = _tokenOverride ?? _token ?? '';
    if (senderId.isEmpty || senderId.length > 128) {
      await _json(request, HttpStatus.badRequest, <String, Object?>{
        'ok': false,
        'error': 'missing device',
      });
      return;
    }
    if (_storedNameOf(senderId) == null) {
      await _json(request, HttpStatus.forbidden, <String, Object?>{
        'ok': false,
        'error': 'file is only for a paired device',
      });
      return;
    }
    final bool Function(String id)? allowedCheck = peerFilesAllowed;
    if (allowedCheck != null && !allowedCheck(senderId)) {
      await _json(request, HttpStatus.forbidden, <String, Object?>{
        'ok': false,
        'error': 'not allowed yet',
        'permission': 'readFiles',
        'message':
            'Not allowed yet — this device did not tick "send and receive files" (files) for this device. Open Devices, pair again or tap Yes to change its scope.',
      });
      return;
    }
    final String derivedKey = await _fileKeyForId(senderId) ?? '';
    final String expected = derivedKey.isNotEmpty ? derivedKey : expectedToken;

    // Sanitize once, before the signature check, so a name with `..`, an
    // absolute path or a separator is refused instead of reaching a path join.
    final String name = _safeName(rawName);
    bool authorised = false;
    if (senderId.isNotEmpty &&
        nonce.isNotEmpty &&
        signature.isNotEmpty &&
        rawName.isNotEmpty &&
        name.isNotEmpty &&
        size != null &&
        size >= 0 &&
        expected.isNotEmpty) {
      final DateTime? expiry = _nonces[nonce];
      if (expiry != null && expiry.isAfter(DateTime.now())) {
        final String wanted = await _sign(
          key: expected,
          senderId: senderId,
          nonce: nonce,
          filename: name,
          size: size,
        );
        if (constantTimeEquals(wanted, signature)) {
          // Consume the nonce only after the signature verifies, so a forged
          // request cannot burn a nonce for the real sender.
          _nonces.remove(nonce);
          authorised = true;
        }
      }
    }
    if (!authorised) {
      await _json(request, HttpStatus.unauthorized, <String, Object?>{
        'ok': false,
        'error': 'pairing token not verified',
      });
      return;
    }

    final int length = size!;
    if (length > kMaxUploadBytes ||
        (request.contentLength >= 0 &&
            request.contentLength > kMaxUploadBytes)) {
      await _json(request, HttpStatus.requestEntityTooLarge, <String, Object?>{
        'ok': false,
        'error': 'file too large',
      });
      return;
    }
    if (request.contentLength >= 0 && request.contentLength != length) {
      await _json(request, HttpStatus.badRequest, <String, Object?>{
        'ok': false,
        'error': 'size does not match',
      });
      return;
    }
    final Directory? folder = await _checkedReceiveFolder();
    if (folder == null) {
      await _json(request, HttpStatus.internalServerError, <String, Object?>{
        'ok': false,
        'error': 'nowhere to save',
      });
      return;
    }
    if (!await _hasSpaceFor(folder.path, length)) {
      await _json(request, HttpStatus.insufficientStorage, <String, Object?>{
        'ok': false,
        'error': 'not enough free space',
      });
      return;
    }

    final String suffix = Random.secure()
        .nextInt(1 << 32)
        .toRadixString(16)
        .padLeft(8, '0');
    File? temp;
    File? claim;
    File? target;
    bool promoted = false;
    int written = 0;
    final DateTime receivedAt = _now();
    try {
      temp = File(
        '${folder.path}${Platform.pathSeparator}.nexus-upload-$suffix.part',
      );
      // Create the random `.part` exclusively so a pre-existing file, symlink
      // or FIFO at that path is never followed or blocked on.
      await temp.create(exclusive: true);
      if (FileSystemEntity.typeSync(temp.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw FileSystemException('temp path is not a regular file');
      }
      final Stopwatch clock = Stopwatch()..start();
      final IOSink sink = temp.openWrite();
      try {
        await for (final List<int> chunk in request) {
          if (clock.elapsed > kUploadTotalTimeout) {
            throw TimeoutException('upload deadline exceeded');
          }
          written += chunk.length;
          if (written > length) break;
          sink.add(chunk);
        }
      } finally {
        await sink.flush();
        await sink.close();
      }
      if (written != length) {
        await _deleteQuietly(temp);
        temp = null;
        await _json(request, HttpStatus.badRequest, <String, Object?>{
          'ok': false,
          'error': 'truncated',
        });
        return;
      }
      if (FileSystemEntity.typeSync(temp.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await temp.length() != length) {
        throw FileSystemException('written file is not whole');
      }
      // Pick a fresh, unused name and claim it exclusively. An existing file,
      // symlink, hardlink, FIFO or device at the first name is kept and the
      // new upload gets the next conflict name instead.
      final String stamp = _stamp(receivedAt);
      for (int attempt = 0; attempt < 128; attempt++) {
        final String candidateName =
            attempt == 0 ? '$stamp-$name' : '$stamp-$name ($attempt)';
        final File candidate = File(
          '${folder.path}${Platform.pathSeparator}$candidateName',
        );
        if (FileSystemEntity.typeSync(candidate.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          continue;
        }
        try {
          claim = await candidate.create(exclusive: true);
          target = candidate;
          break;
        } on FileSystemException {
          continue;
        }
      }
      if (target == null || claim == null) {
        throw FileSystemException('no free file name');
      }
      await temp.rename(target.path);
      promoted = true;
      temp = null;
      claim = null;
      makePrivatePath(target.path);
    } catch (error) {
      if (!promoted) {
        if (temp != null) await _deleteQuietly(temp);
        if (claim != null) await _deleteQuietly(claim);
      }
      debugPrint('FILE LINK: could not save (${error.runtimeType})');
      await _json(request, HttpStatus.internalServerError, <String, Object?>{
        'ok': false,
        'error': 'could not save',
      });
      return;
    }

    final ReceivedFile received = ReceivedFile(
      path: target!.path,
      name: name,
      fromId: senderId,
      fromName: senderName.isEmpty ? 'a paired device' : senderName,
      at: receivedAt,
    );
    _received.insert(0, received);
    notifyListeners();
    _incoming.add(received);
    debugPrint('FILE LINK: received a file from a paired device ($written bytes)');
    await _json(request, HttpStatus.ok, <String, Object?>{
      'ok': true,
      'saved': name,
    });
  }

  Future<void> _json(
    HttpRequest request,
    int status,
    Map<String, Object?> body,
  ) async {
    final HttpResponse response = request.response;
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(body));
    await response.close();
  }

  Future<String> _sign({
    required String key,
    required String senderId,
    required String nonce,
    required String filename,
    required int size,
  }) => _signRaw(
    key,
    transferSignaturePayload(
      senderId: senderId,
      nonce: nonce,
      filename: filename,
      size: size,
    ),
  );

  /// HMAC-SHA256 of [canonical] under [key], base64 — the one primitive every
  /// signature in this service is made and checked with.
  Future<String> _signRaw(String key, String canonical) async {
    final Mac mac = await Hmac.sha256().calculateMac(
      utf8.encode(canonical),
      secretKey: SecretKey(utf8.encode(key)),
    );
    return base64Encode(mac.bytes);
  }

  /// The headers a control request carries.
  ///
  /// Signed when [key] is a token this device holds for the receiver — which is
  /// what a pairing code carries, and only in the scanning direction. An empty
  /// key means the peer never gave us one, so the request goes unsigned and the
  /// receiver decides whether it knows us well enough to show it.
  Future<Map<String, String>> _controlHeaders({
    required String key,
    required String senderId,
    required String senderName,
    required String Function(String nonce, int ts) canonical,
  }) async {
    final Map<String, String> headers = <String, String>{
      kHeaderDevice: senderId,
      kHeaderName: senderName,
    };
    if (key.isEmpty) return headers;
    final String nonce = _nonce();
    final int ts = DateTime.now().millisecondsSinceEpoch;
    headers[kHeaderNonce] = nonce;
    headers[kHeaderTimestamp] = '$ts';
    headers[kHeaderSignature] = await _signRaw(key, canonical(nonce, ts));
    return headers;
  }

  String _nonce() {
    final Random rng = Random.secure();
    final List<int> bytes = List<int>.generate(18, (_) => rng.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  void _pruneNonces() {
    final DateTime now = DateTime.now();
    _nonces.removeWhere((String _, DateTime expiry) => expiry.isBefore(now));
    while (_nonces.length >= kMaxTransferNonces) {
      String? oldestKey;
      DateTime? oldestExpiry;
      _nonces.forEach((String key, DateTime expiry) {
        if (oldestExpiry == null || expiry.isBefore(oldestExpiry!)) {
          oldestExpiry = expiry;
          oldestKey = key;
        }
      });
      if (oldestKey == null) break;
      _nonces.remove(oldestKey);
    }
  }

  String? _addressOf(PairedDevice device) {
    for (final String address in device.addresses) {
      if (address.trim().isNotEmpty) return address.trim();
    }
    return null;
  }

  /// The port [device]'s file link answers on, decided by asking it.
  ///
  /// A pairing record says what the *other* device was listening on when the
  /// code was shown. Records written before the mesh owned 51820 say 51820,
  /// and that number now means two different things depending on the peer: an
  /// older build answers the file link there, a newer one has its mesh on it
  /// and its link on [kFileTransferPort]. A mapping would be wrong half the
  /// time, so the link is asked directly — `hello` is the cheapest honest
  /// test, because the mesh's framed TCP listener cannot answer it. The answer
  /// is kept for the session so a ping loop pays for it once.
  Future<int> _portToDial(PairedDevice device) async {
    final String? address = _addressOf(device);
    final int stored = device.port > 0 ? device.port : port;
    if (address == null || stored == port) return stored;
    final String key = '${device.id}@$address';
    final int? known = _dialPorts[key];
    if (known != null) return known;
    for (final int candidate in <int>[stored, port]) {
      if (await _answersHello(
        address,
        candidate,
        device.linkCertFingerprint,
      )) {
        _dialPorts[key] = candidate;
        return candidate;
      }
    }
    // Nothing answered the question; the stored port is the best guess left,
    // and the caller's own error message is the honest one to show.
    return stored;
  }

  /// Whether [candidate] on [address] answers the file link's `hello`.
  Future<bool> _answersHello(
    String address,
    int candidate,
    String pin,
  ) async {
    final HttpClient client = LinkTls.pinnedClient(pin);
    try {
      final HttpClientRequest request = await client
          .getUrl(
            Uri(
              scheme: LinkTls.scheme,
              host: address,
              port: candidate,
              path: kNexusHelloPath,
            ),
          )
          .timeout(kTransferProbeTimeout);
      final HttpClientResponse response = await request.close().timeout(
        kTransferProbeTimeout,
      );
      await response.drain<void>();
      return response.statusCode == HttpStatus.ok;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  static String _safeName(String raw) {
    final String trimmed = raw.trim();
    if (trimmed.isEmpty ||
        trimmed == '.' ||
        trimmed == '..' ||
        trimmed.contains('/') ||
        trimmed.contains('\\')) {
      return '';
    }
    String name = trimmed.replaceAll(RegExp(r'[\x00-\x1f<>:"|?*]'), '_');
    if (name.startsWith('.')) name = '_$name';
    name = name.replaceAll(RegExp(r'[. ]+$'), '');
    if (name.isEmpty || name == '_' || name == '_..' || name == '_.') {
      return '';
    }
    if (name.length > 120) {
      name = name.substring(name.length - 120);
    }
    return name;
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      // Only remove the exact regular file this service created. Never follow
      // a symlink, recurse into a folder or block on a FIFO/device.
      if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return;
      }
      await file.delete();
    } catch (_) {
      // A leftover `.part` is not worse than a lost transfer.
    }
  }

  static String _stamp(DateTime now) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '${now.year}${two(now.month)}${two(now.day)}-'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}';
  }

  static String _size(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  /// `<documents>/received`, created on first use.
  static Future<Directory?> _defaultDirectory() async {
    try {
      final Directory documents = await getApplicationDocumentsDirectory();
      final Directory dir = Directory(
        '${documents.path}${Platform.pathSeparator}received',
      );
      final bool existed = await dir.exists();
      await dir.create(recursive: true);
      if (!existed) makePrivatePath(dir.path, mode: '700');
      return dir;
    } catch (error) {
      debugPrint('FILE LINK: no received folder (${error.runtimeType})');
      return null;
    }
  }
}
