import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show Listenable, debugPrint, visibleForTesting;

import '../core/identity.dart';

/// What `NearbyDevices.bindTo` needs from a mesh: the peers its own discovery
/// has heard, and a change notification.
///
/// Declared here, next to [DiscoveredDevice], rather than importing
/// `MeshService` into the shell's discovery list: it keeps that list usable in
/// a build with no mesh, and it lets a test stand in for the mesh with a fake
/// instead of opening sockets.
abstract class MeshNearbySource implements Listenable {
  /// Devices heard recently, most recently seen first.
  List<DiscoveredDevice> get nearbyDevices;

  /// What the mesh's own discovery says is wrong with it, or null when it is
  /// healthy.
  ///
  /// A list bound to the mesh reads the mesh's socket, so the mesh's problem is
  /// this list's problem too: without this, a deaf socket on the mesh side still
  /// shows "listening" here, which is the one sentence a discovery status exists
  /// not to say when it is not true.
  String? get discoveryNotice;
}

/// A device seen on the local network via [DiscoveryService].
class DiscoveredDevice {
  final String id;
  final String name;
  final String platform;
  final String address; // IP the hello came from
  final int port; // the device's Nexus TCP port
  final DateTime lastSeen;

  /// The memory the device says it has, in bytes, or null when it did not
  /// say. Shared so a phone can add up the mesh's RAM and answer "is the PC
  /// strong enough to run the bigger model?" without asking it anything else.
  final int? ramBytes;

  const DiscoveredDevice({
    required this.id,
    required this.name,
    required this.platform,
    required this.address,
    required this.port,
    required this.lastSeen,
    this.ramBytes,
  });

  DiscoveredDevice withSeen(DateTime seen) => DiscoveredDevice(
      id: id,
      name: name,
      platform: platform,
      address: address,
      port: port,
      ramBytes: ramBytes,
      lastSeen: seen);
}

/// The UDP operations discovery needs, and nothing else.
///
/// A seam rather than a `RawDatagramSocket` so the repair path can be tested
/// with a socket that never hears its own probe: a real deaf socket cannot be
/// made on a healthy machine, and a phone that has one is not a unit test.
abstract class DiscoverySocket {
  int get port;
  InternetAddress get address;
  int send(List<int> data, InternetAddress target, int targetPort);
  void close();
  void joinMulticast(InternetAddress group, [NetworkInterface? iface]);
  void listen(
    void Function(List<int> data, InternetAddress from, int fromPort) onData,
  );
}

/// Opens a [DiscoverySocket]. Injected by a test; the app uses [_openUdp].
typedef DiscoverySocketFactory =
    Future<DiscoverySocket> Function(InternetAddress bindAddress, int port);

Future<DiscoverySocket> _openUdp(
  InternetAddress bindAddress,
  int port,
) async => _UdpDiscoverySocket(await RawDatagramSocket.bind(bindAddress, port));

class _UdpDiscoverySocket implements DiscoverySocket {
  _UdpDiscoverySocket(this._socket);

  final RawDatagramSocket _socket;

  @override
  int get port => _socket.port;

  @override
  InternetAddress get address => _socket.address;

  @override
  int send(List<int> data, InternetAddress target, int targetPort) =>
      _socket.send(data, target, targetPort);

  @override
  void close() => _socket.close();

  @override
  void joinMulticast(InternetAddress group, [NetworkInterface? iface]) =>
      _socket.joinMulticast(group, iface);

  @override
  void listen(
    void Function(List<int> data, InternetAddress from, int fromPort) onData,
  ) {
    // onError is swallowed: a best-effort discovery socket must never take
    // the app down (e.g. a broadcast send refused on some platforms).
    _socket.listen((RawSocketEvent event) {
      if (event != RawSocketEvent.read) return;
      final datagram = _socket.receive();
      if (datagram == null) return;
      onData(datagram.data, datagram.address, datagram.port);
    }, onError: (_) {});
  }
}

/// Finds other Nexus devices on the same network.
///
/// How it works: every device joins the Nexus multicast group and announces
/// itself every few seconds; it also unicasts a reply to any device it hears,
/// so discovery works even when multicast is filtered. Hearing an announcement
/// only makes a device *visible* — it is NOT proof it is reachable. Presence
/// is verified separately with a direct TCP ping (see [MeshService]), and the
/// TCP pass is the guaranteed path when this UDP socket cannot receive.
///
/// Multicast is used instead of broadcast because it needs no special socket
/// flag (Linux refuses broadcast sends without SO_BROADCAST, which dart:io
/// does not expose) and it is the standard approach on home Wi-Fi.
/// What discovery is actually doing, as opposed to what it hopes.
///
/// Discovery is best-effort by design, but "best-effort" must not mean
/// "silently broken": a bind that fell back to an ephemeral port, or a
/// socket whose announces never leave the device, means the app can never
/// *receive* an announcement (peers send to the port, not to us) — the user
/// sees an empty Nearby list and no explanation. This is the honest summary
/// the app and the logs report.
class DiscoveryStatus {
  /// The port the socket actually got; null when no socket was ever bound.
  final int? boundPort;

  /// Announces that made it onto the wire, and those that threw.
  final int announced;
  final int failedSends;

  /// Announcements heard from other devices.
  final int received;

  /// The last send error, verbatim, so a failure can be diagnosed from a log.
  final String? lastSendError;

  /// Whether this socket heard the test packet it sent itself, or null before
  /// the test has run. A socket can bind the right port, announce happily and
  /// still hear nothing — the phone that sent this class home bound 51822,
  /// logged it, announced every three seconds and answered ICMP port-unreachable
  /// from the network. Only a packet coming back proves the receive half works.
  final bool? selfCheck;

  /// True when the socket failed its own receive test and rebinding it did not
  /// heal it: UDP discovery cannot work on this device, and peers can only be
  /// found over TCP. This is the app-level flag the UI reports.
  final bool udpUnavailable;

  /// The port this service should have been on — [DiscoveryService.discoveryPort]
  /// unless a caller deliberately runs somewhere else.
  final int expectedPort;

  const DiscoveryStatus({
    required this.boundPort,
    required this.announced,
    required this.failedSends,
    required this.received,
    this.lastSendError,
    this.expectedPort = DiscoveryService.discoveryPort,
    this.selfCheck,
    this.udpUnavailable = false,
  });

  /// A socket on the expected port that has not failed to send, that has not
  /// failed its own receive test, and that is not known to be unable to
  /// receive at all: the only state in which another device's announcement can
  /// actually reach us.
  bool get canReceive =>
      boundPort == expectedPort &&
      failedSends == 0 &&
      selfCheck != false &&
      !udpUnavailable;

  /// Whether this device is at least announcing (true even while degraded).
  bool get announcing => announced > 0;

  /// One line a human can act on.
  String describe() {
    if (boundPort == null) {
      return 'Discovery is off — no network socket could be opened.';
    }
    if (boundPort != expectedPort) {
      return 'Discovery is running on port $boundPort instead of '
          '$expectedPort, so it cannot hear other devices. '
          'Close the other Nexus instance using that port and restart.';
    }
    if (failedSends > 0) {
      return 'Discovery could not announce on the network '
          '(${lastSendError ?? "unknown error"}) — check this device\'s Wi-Fi '
          'and firewall.';
    }
    if (udpUnavailable) {
      return 'This device cannot receive UDP discovery — its own test packet '
          'never came back on port $expectedPort, even after rebinding the '
          'socket. Devices are still found over TCP.';
    }
    if (selfCheck == false) {
      return 'Discovery is not receiving on this device — its own test packet '
          'never came back on port $expectedPort, so nothing else can arrive '
          'either. Restart Nexus; if it stays like this, another app is holding '
          'the port.';
    }
    if (received == 0) {
      return 'Discovery is listening; no other Nexus device has been heard '
          'yet.';
    }
    return 'Discovery heard $received announcement(s) and announced $announced.';
  }
}

class DiscoveryService {
  static const int discoveryPort = 51822;
  static final InternetAddress group = InternetAddress('239.255.0.250');
  static final InternetAddress broadcast = InternetAddress('255.255.255.255');

  /// How long to wait before trying the expected port again after a fallback.
  /// A port held by a dying sibling instance is a transient condition; without
  /// this retry the process stays deaf for its whole lifetime.
  static const Duration reboundInterval = Duration(seconds: 20);

  /// How many rebinds a socket that fails its own receive test gets before UDP
  /// discovery is declared unavailable. One rebind heals the phone that
  /// prompted this (its launch socket was deaf while a fresh one heard the
  /// probe), so the bound is small and the wait between tries grows.
  static const int repairAttempts = 3;

  /// The wait before repair attempt `n` is [repairBackoff] times `n`. A field
  /// so a test does not spend seconds proving a three-step loop.
  final Duration repairBackoff;

  final DeviceInfo identity;
  final FutureOr<void> Function(DiscoveredDevice device) onDiscovered;

  /// The port this instance announces on and expects to hear on. Defaults to
  /// [discoveryPort]; a caller that runs on another one (a test) can own it
  /// without fighting every other Nexus on the machine for the canonical one.
  final int port;

  /// Devices we have seen before. Every announce cycle we also send a hello
  /// directly to each one (unicast), so the mesh heals itself when the router
  /// stops forwarding multicast — the most common real-world discovery
  /// failure on home Wi-Fi.
  final List<({String address, int port})> knownAddresses = [];

  /// Android permits UDP broadcast sends (desktop Linux refuses them without
  /// SO_BROADCAST), so on Android we announce by broadcast too — another path
  /// that survives flaky multicast.
  final bool canBroadcast;

  /// Opens the UDP socket. Injected by a test that needs a socket which never
  /// hears its own probe; the app uses the platform one.
  final DiscoverySocketFactory socketFactory;

  /// How long the receive probe waits: [probeTries] steps of [probeWait].
  /// Parameters so a test does not spend a second on every attempt.
  final Duration probeWait;
  final int probeTries;

  /// How often the interface list is sampled for a Wi-Fi reconnect or an IP
  /// change, after which the receive test runs again. Zero disables the watch.
  final Duration networkWatchInterval;

  /// This device's non-loopback IPv4 addresses. Injectable so a test can
  /// stage a network change without replugging a cable: the watch compares
  /// two readings and a real machine's interfaces do not move on command.
  final Future<Set<String>> Function()? interfaceAddresses;

  DiscoverySocket? _socket;
  Timer? _broadcastTimer;
  Timer? _reboundTimer;
  Timer? _networkTimer;
  bool _started = false;

  /// The answer to "did my own test packet come back?", or null while it is
  /// still being waited for.
  bool? _selfCheck;

  /// Set when a repair attempt was needed and failed to heal the socket.
  bool _udpUnavailable = false;

  /// One repair at a time: the probe can fail again inside a repair, and a
  /// second loop would fight the first for the port.
  bool _repairing = false;

  /// How many rebinds have been made, and how many of those healed the socket.
  /// Counters rather than flags so a log line can say which path recovered.
  int _repairs = 0;
  int _repairSuccesses = 0;

  /// The non-loopback IPv4 addresses last seen, for the network-change watch.
  Set<String> _ifaceIps = const <String>{};

  /// The RAM every announcement carries, in bytes. Set once by the front end
  /// before [start]; null keeps the field out of the payload entirely, so an
  /// older peer reads exactly the frame it used to.
  static int? ramBytes;

  /// Honest counters behind [status].
  int _announced = 0;
  int _failedSends = 0;
  int _received = 0;

  /// How many source addresses may be remembered for reply rate limiting,
  /// and how many may be remembered for the "heard" log line. Both tables are
  /// hard-bounded so a storm of spoofed peers cannot grow memory forever.
  static const int maxReplyPeers = 256;
  static const int maxHeardLogPeers = 256;
  static const Duration replyInterval = Duration(seconds: 2);
  static const Duration replyKeep = Duration(seconds: 30);
  static const Duration heardLogInterval = Duration(seconds: 10);
  static const Duration heardLogKeep = Duration(seconds: 60);

  /// Longest peer id accepted from a datagram. Real ids are short; a huge id
  /// would only be an attempt to grow discovery memory.
  static const int maxDiscoveryIdLength = 128;

  /// Unicast replies already sent to a source address, so two devices cannot
  /// answer each other's answers in an endless loop, even when a peer changes
  /// its source port or sends spoofed ids.
  final Map<String, DateTime> _lastReplies = <String, DateTime>{};

  /// Last time a reply was sent for a peer id, so the same id cannot pull a
  /// reply from every spoofed source address. Mirrors the PC's recent-peer
  /// suppression.
  final Map<String, DateTime> _lastRepliesById = <String, DateTime>{};

  /// Last time a "heard" line was logged per source address, so a broadcast
  /// storm cannot flood the log.
  final Map<String, DateTime> _lastHeardLog = <String, DateTime>{};
  String? _lastSendError;
  bool _reportedSendFailure = false;

  DiscoveryService({
    required this.identity,
    required this.onDiscovered,
    this.canBroadcast = false,
    int? port,
    DiscoverySocketFactory? socketFactory,
    this.probeWait = const Duration(milliseconds: 40),
    this.probeTries = 25,
    this.repairBackoff = const Duration(milliseconds: 400),
    this.networkWatchInterval = const Duration(seconds: 15),
    this.interfaceAddresses,
  }) : port = port ?? discoveryPort,
       socketFactory = socketFactory ?? _openUdp;

  Future<void> start() async {
    if (_started) return;
    _started = true;

    // Android's Wi-Fi firmware filters multicast frames unless the app holds
    // a WifiManager.MulticastLock. That lock is now owned by the mesh's
    // foreground service (NexusSyncService), which MeshService.start() starts
    // alongside this one, so discovery no longer takes it here — and it no
    // longer goes deaf when the activity dies.

    await _bind();
    if (!_started) return;
    _broadcastTimer = Timer.periodic(const Duration(seconds: 3), (_) => unawaited(_announce()));
    if (networkWatchInterval > Duration.zero) {
      _ifaceIps = await _localIPv4s();
      _networkTimer = Timer.periodic(
        networkWatchInterval,
        (_) => unawaited(_watchNetwork()),
      );
    }
    unawaited(_announce());
  }

  /// Binds the discovery socket, preferring the canonical port. A fallback to
  /// an ephemeral port keeps *announcing* alive but cannot receive, so it is
  /// retried in the background rather than lived with silently.
  Future<void> _bind() async {
    try {
      _socket = await socketFactory(InternetAddress.anyIPv4, port);
    } catch (e) {
      // Port busy (usually a second Nexus instance on this machine, e.g. an
      // update restarting over the old process). Announce from an ephemeral
      // port and keep trying to get the real one back.
      _socket = await socketFactory(InternetAddress.anyIPv4, 0);
      debugPrint('NEXUS discovery: port $port was busy (${e.runtimeType}) — '
          'announcing from ${_socket!.port}, but this device cannot hear '
          'other devices until the port is free.');
      _reboundTimer ??= Timer.periodic(reboundInterval, (_) => unawaited(_rebind()));
    }

    final DiscoverySocket? bound = _socket;
    if (!_started || bound == null) {
      bound?.close();
      return;
    }
    await _joinGroups();
    // A stop while the bind or join was in flight must not resurrect a closed
    // socket or throw on a null one.
    if (!_started || _socket != bound) {
      bound.close();
      return;
    }
    bound.listen(_onDatagram);
    debugPrint('NEXUS discovery: listening on ${bound.address.address}:${bound.port}');
    unawaited(_probeReceive());
  }

  /// The id of the packet this service sends itself. Deliberately not the
  /// device's own id: that one is filtered as "me", and the whole point here is
  /// to hear something through the same receive path a peer's announce uses.
  String get _probeId => '${identity.id}#receive-probe';

  /// Sends one datagram to our own bound port and waits about a second for it.
  ///
  /// This is the only receive test that can be made from inside the process.
  /// Without it a socket that binds the right port and never receives a byte
  /// looks exactly like a healthy one — which is the failure this class is
  /// supposed to name rather than hide.
  ///
  /// A failed test triggers [_repairSocket] unless [repairIfDeaf] is false,
  /// which the repair loop itself passes so one failure does not start a
  /// second loop.
  Future<void> _probeReceive({bool repairIfDeaf = true}) async {
    final DiscoverySocket? socket = _socket;
    if (socket == null) return;
    _selfCheck = null;
    final List<int> payload = utf8.encode(jsonEncode({
      'v': 1,
      'id': _probeId,
      'name': identity.name,
      'platform': identity.platform,
      'port': _tcpPort,
    }));
    int sent;
    try {
      sent = socket.send(payload, InternetAddress.loopbackIPv4, socket.port);
    } catch (_) {
      sent = 0;
    }
    if (sent == 0) {
      // The test never left, so it says nothing about the receive half either
      // way: leave the answer unknown rather than call a healthy socket deaf.
      debugPrint(
        'NEXUS discovery: could not send its own test packet on port '
        '${socket.port} — receive state unknown.',
      );
      return;
    }
    for (int i = 0; i < probeTries && _selfCheck == null; i++) {
      await Future<void>.delayed(probeWait);
    }
    if (!_started || _socket != socket) return;
    if (_selfCheck == null) {
      _selfCheck = false;
      debugPrint(
        'NEXUS discovery: this socket never received its own test packet on '
        'port ${socket.port} (sent $sent bytes) — it cannot hear other devices.',
      );
      if (repairIfDeaf) unawaited(_repairSocket());
    }
  }

  /// A socket that cannot hear its own probe is replaced, bounded and with
  /// backoff, because a rebind heals the failure this was written for.
  ///
  /// The phone that reported it bound 51822 at launch and never received a
  /// byte, while a socket bound a second later in the same process heard its
  /// probe. Replacing the socket is therefore the first thing to try, not a
  /// restart instruction for the user. Only when every attempt fails is UDP
  /// reported unavailable — the TCP pass is then the path that finds devices.
  Future<void> _repairSocket() async {
    if (_repairing || !_started) return;
    _repairing = true;
    try {
      for (var attempt = 1; attempt <= repairAttempts; attempt++) {
        if (!_started) return;
        await Future<void>.delayed(repairBackoff * attempt);
        if (!_started) return;
        _repairs++;
        final DiscoverySocket? previous = _socket;
        final DiscoverySocket? fresh;
        try {
          fresh = await socketFactory(InternetAddress.anyIPv4, port);
        } catch (e) {
          debugPrint('NEXUS discovery: rebind attempt $attempt could not open '
              'port $port (${e.runtimeType})');
          continue;
        }
        if (!_started) {
          fresh.close();
          return;
        }
        _socket = fresh;
        await _joinGroups();
        if (!_started || _socket != fresh) {
          fresh.close();
          return;
        }
        fresh.listen(_onDatagram);
        previous?.close();
        await _probeReceive(repairIfDeaf: false);
        if (_selfCheck == true) {
          _repairSuccesses++;
          _udpUnavailable = false;
          debugPrint(
            'NEXUS discovery: rebinding the socket (attempt $attempt) fixed '
            'the receive path — this device hears the network again.',
          );
          // The port is the same but the socket is new, so tell the network
          // now rather than waiting for the next timer tick.
          unawaited(_announce());
          return;
        }
        debugPrint('NEXUS discovery: rebind attempt $attempt is still deaf.');
      }
      _udpUnavailable = true;
      debugPrint(
        'NEXUS discovery: UDP discovery unavailable — $repairAttempts rebinds '
        'never received the test packet; devices are found over TCP instead.',
      );
    } finally {
      _repairing = false;
    }
  }

  /// Replaces a fallback socket with the canonical one once the port frees up.
  Future<void> _rebind() async {
    if (_socket?.port == port) {
      _reboundTimer?.cancel();
      _reboundTimer = null;
      return;
    }
    final DiscoverySocket? previous = _socket;
    final DiscoverySocket? fresh;
    try {
      fresh = await socketFactory(InternetAddress.anyIPv4, port);
    } catch (_) {
      return; // still busy — try again next tick
    }
    if (!_started) {
      fresh.close();
      return;
    }
    _socket = fresh;
    await _joinGroups();
    if (!_started || _socket != fresh) {
      fresh.close();
      return;
    }
    fresh.listen(_onDatagram);
    previous?.close();
    _reboundTimer?.cancel();
    _reboundTimer = null;
    // A rebind means the peer-visible port changed, so tell the network again
    // immediately instead of waiting for the next timer tick.
    unawaited(_announce());
    debugPrint('NEXUS discovery: rebound to ${fresh.address.address}:${fresh.port}');
    unawaited(_probeReceive());
  }

  /// The interface list this device had, non-loopback IPv4 only.
  Future<Set<String>> _localIPv4s() async {
    final Future<Set<String>> Function()? provider = interfaceAddresses;
    if (provider != null) return provider();
    try {
      final Set<String> out = <String>{};
      for (final NetworkInterface iface
          in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
        for (final InternetAddress address in iface.addresses) {
          if (!address.isLoopback) out.add(address.address);
        }
      }
      return out;
    } catch (_) {
      return const <String>{};
    }
  }

  /// A Wi-Fi reconnect or a new IP voids what the last receive test measured:
  /// the socket is still bound, but the interface it lived on is not the one
  /// the device is using now. Test again, and repair if the test fails.
  Future<void> _watchNetwork() async {
    if (!_started) return;
    final Set<String> now = await _localIPv4s();
    final Set<String> before = _ifaceIps;
    if (now.isEmpty) return;
    _ifaceIps = now;
    if (before.isEmpty || (before.length == now.length && before.containsAll(now))) {
      return;
    }
    debugPrint(
      'NEXUS discovery: network changed (${before.join(", ")} → '
      '${now.join(", ")}); re-testing the receive path.',
    );
    _selfCheck = null;
    _udpUnavailable = false;
    await _joinGroups();
    await _probeReceive();
  }

  Future<void> _joinGroups() async {
    final socket = _socket;
    if (socket == null) return;
    try {
      socket.joinMulticast(group);
    } catch (_) {}
    try {
      for (final iface in await NetworkInterface.list()) {
        final hasIpv4 = iface.addresses.any((a) => a.type == InternetAddressType.IPv4);
        if (!hasIpv4) continue;
        try {
          socket.joinMulticast(group, iface);
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> _announce() async {
    final payload = utf8.encode(jsonEncode({
      'v': 1,
      'id': identity.id,
      'name': identity.name,
      'platform': identity.platform,
      'port': _tcpPort,
      if (ramBytes != null) 'ram': ramBytes,
    }));
    final socket = _socket;
    if (socket == null) return;

    // A stored neighbour is parsed, not trusted. One unparseable entry (a
    // half-written store, an address from a newer version) used to throw while
    // this set was being built — before a single send — which silenced every
    // announcement the device made from then on. Skipping the bad entry costs
    // one target; throwing costs the device its whole discovery.
    final List<InternetAddress> knownTargets = <InternetAddress>[];
    for (final known in knownAddresses) {
      final InternetAddress? parsed = InternetAddress.tryParse(known.address);
      if (parsed != null) knownTargets.add(parsed);
    }
    final targets = <InternetAddress>{
      group,
      InternetAddress('127.0.0.1'), // two instances on one machine can find each other
      ...knownTargets,
      if (canBroadcast) broadcast,
    };
    var sent = 0;
    String? failure;
    for (final target in targets) {
      try {
        socket.send(payload, target, port);
        sent++;
      } catch (e) {
        // A filtered network or a dead interface — try the next target.
        failure = e.toString();
      }
    }
    if (sent > 0) {
      _announced++;
    } else {
      // Nothing left the device. Saying "announced" here would be a lie the
      // user pays for with an empty Nearby list and no explanation.
      _failedSends++;
      _lastSendError = failure;
      if (!_reportedSendFailure) {
        _reportedSendFailure = true;
        debugPrint('NEXUS discovery: could not announce on any target '
            '(${_lastSendError ?? 'unknown error'}) — this device is invisible '
            'to other Nexus devices.');
      }
    }
    if (sent > 0) {
      debugPrint('NEXUS discovery: announced id=${identity.id} port=$_tcpPort '
          '($sent/${targets.length} targets: multicast + ${knownAddresses.length} known + loopback'
          '${canBroadcast ? ' + broadcast' : ''})');
    }
  }

  /// The honest state of this service — see [DiscoveryStatus].
  DiscoveryStatus get status => DiscoveryStatus(
        boundPort: _socket?.port,
        announced: _announced,
        failedSends: _failedSends,
        received: _received,
        lastSendError: _lastSendError,
        expectedPort: port,
        selfCheck: _selfCheck,
        udpUnavailable: _udpUnavailable,
      );

  /// How many rebinds were made, and how many of them healed the socket. Read
  /// by tests and by the one log line that says which path recovered.
  int get repairs => _repairs;
  int get repairSuccesses => _repairSuccesses;

  @visibleForTesting
  int get debugReplyTableSize => _lastReplies.length;

  @visibleForTesting
  int get debugHeardLogTableSize => _lastHeardLog.length;

  Future<void> _onDatagram(
    List<int> data,
    InternetAddress from,
    int fromPort,
  ) async {
    if (!_started) return;
    final socket = _socket;
    if (socket == null) return;
    try {
      final json = jsonDecode(utf8.decode(data));
      if (json is! Map<String, dynamic>) return;
      final id = json['id'];
      if (id is! String || id.isEmpty) return;
      if (id == _probeId) {
        // The receive test answered: this socket can hear. Not a device.
        _selfCheck = true;
        return;
      }
      if (id == identity.id) return;
      if (id.length > maxDiscoveryIdLength || !isValidDeviceId(id)) return;
      final Object? rawPort = json['port'];
      final int? port = rawPort is num ? rawPort.toInt() : null;
      if (port == null || port <= 0 || port > 65535) return;
      final Object? rawName = json['name'];
      final Object? rawPlatform = json['platform'];
      final Object? rawRam = json['ram'];
      final device = DiscoveredDevice(
        id: id,
        name: sanitizeDeviceName(
          rawName is String ? rawName : 'Unknown device',
        ),
        platform: sanitizePlatformToken(
          rawPlatform is String ? rawPlatform : 'other',
        ),
        address: from.address,
        port: port,
        ramBytes: rawRam is num ? rawRam.toInt() : null,
        lastSeen: DateTime.now(),
      );
      await onDiscovered(device);
      // A stop or socket repair while the callback ran invalidates this
      // packet: do not log, count, or repopulate the reply table for a
      // stopped service.
      if (!_started || _socket != socket) return;
      _received++;
      final DateTime now = DateTime.now();
      // One "heard" line per source every ten seconds: normal discovery still
      // logs, a broadcast storm cannot flood the log.
      _lastHeardLog.removeWhere(
        (String _, DateTime at) => now.difference(at) > heardLogKeep,
      );
      final DateTime? lastLog = _lastHeardLog[from.address];
      if ((lastLog == null || now.difference(lastLog) >= heardLogInterval) &&
          (lastLog != null || _lastHeardLog.length < maxHeardLogPeers)) {
        _lastHeardLog[from.address] = now;
        debugPrint(
          'NEXUS discovery: heard ${device.name} (${device.id}) at '
          '${device.address}:${device.port}',
        );
      }

      // Reply by unicast so the sender learns about us even on networks
      // where multicast is filtered. At most once every two seconds per
      // source address: a peer that also replies to announcements, changes
      // its source port, or sends spoofed ids cannot turn discovery into a
      // reply loop or a reply flood. The table is hard-bounded.
      _lastReplies.removeWhere(
        (String _, DateTime at) => now.difference(at) > replyKeep,
      );
      _lastRepliesById.removeWhere(
        (String _, DateTime at) => now.difference(at) > replyKeep,
      );
      final DateTime? last = _lastReplies[from.address];
      final DateTime? lastForId = _lastRepliesById[id];
      final bool idFresh = lastForId != null &&
          now.difference(lastForId) < replyInterval;
      if (!idFresh &&
          (last == null || now.difference(last) >= replyInterval) &&
          (last != null || _lastReplies.length < maxReplyPeers) &&
          (lastForId != null || _lastRepliesById.length < maxReplyPeers)) {
        _lastReplies[from.address] = now;
        _lastRepliesById[id] = now;
        final reply = utf8.encode(jsonEncode({
          'v': 1,
          'id': identity.id,
          'name': identity.name,
          'platform': identity.platform,
          'port': _tcpPort,
          if (ramBytes != null) 'ram': ramBytes,
        }));
        socket.send(reply, from, fromPort);
      }
    } catch (_) {
      // Garbage on the wire (or another app using this port) — ignore.
    }
  }

  int _tcpPort = 51820;

  /// The device's Nexus TCP port (set once by the mesh service).
  set tcpPort(int value) => _tcpPort = value;

  Future<void> stop() async {
    _started = false;
    _lastReplies.clear();
    _lastHeardLog.clear();
    _broadcastTimer?.cancel();
    _broadcastTimer = null;
    _reboundTimer?.cancel();
    _reboundTimer = null;
    _networkTimer?.cancel();
    _networkTimer = null;
    _socket?.close();
    _socket = null;
    _selfCheck = null;
    _udpUnavailable = false;
    // The multicast lock is released by the foreground service when the mesh
    // stops, not here (see start()).
  }
}
