part of 'mesh_service.dart';

class _PendingProactive {
  _PendingProactive(this.completer, this.peerId);
  final Completer<ProactiveHelpReply> completer;
  final String peerId;
  Timer? timer;
}

/// Proactive help: the setting and Help log live on the paired PC. The phone
/// reads them and asks the PC to change them over the same encrypted mesh
/// channel as every other paired request. A reply is accepted only from the
/// PC the request was sent to, for the request id that is still waiting.
mixin _MeshProactive on _MeshBase {
  final Map<String, _PendingProactive> _pendingProactive =
      <String, _PendingProactive>{};

  /// Most requests that may wait at once. A caller that keeps asking does not
  /// grow the pending table without limit.
  static const int kMaxPendingProactive = 8;

  static const Set<String> _desktopPlatforms = <String>{
    'linux',
    'windows',
    'macos',
  };

  /// Paired PCs, in pairing order. A phone paired to another phone has no PC
  /// to own these settings, so it stays unpaired for this screen.
  List<PairedDevice> get pairedPcs => <PairedDevice>[
    for (final PairedDevice peer in _paired.values)
      if (_desktopPlatforms.contains(peer.platform)) peer,
  ];

  /// The first paired PC, preferring one this session has heard from.
  PairedDevice? get pairedPc {
    final List<PairedDevice> pcs = pairedPcs;
    if (pcs.isEmpty) return null;
    for (final PairedDevice peer in pcs) {
      if (isOnline(peer.id)) return peer;
    }
    return pcs.first;
  }

  Future<ProactiveHelpReply> requestProactiveState({
    Duration timeout = const Duration(seconds: 2),
  }) => _proactiveRequest(timeout: timeout);

  Future<ProactiveHelpReply> setProactiveState({
    bool? enabled,
    int? quietStart,
    int? quietEnd,
    Duration timeout = const Duration(seconds: 3),
  }) => _proactiveRequest(
    enabled: enabled,
    quietStart: quietStart,
    quietEnd: quietEnd,
    timeout: timeout,
  );

  /// Asks the paired PC to delete its proactive help log. The log lives on the
  /// PC, so this is the only copy Privacy's Delete everything can clear.
  Future<ProactiveHelpReply> clearProactiveLog({
    Duration timeout = const Duration(seconds: 3),
  }) => _proactiveRequest(clearLog: true, timeout: timeout);

  /// Puts proactive help back to its safe defaults: off, quiet 23:00 to 08:00.
  Future<ProactiveHelpReply> resetProactiveDefaults({
    Duration timeout = const Duration(seconds: 3),
  }) => _proactiveRequest(
    enabled: false,
    quietStart: ProactiveSnapshot.defaultQuietStart,
    quietEnd: ProactiveSnapshot.defaultQuietEnd,
    timeout: timeout,
  );

  Future<ProactiveHelpReply> _proactiveRequest({
    bool? enabled,
    int? quietStart,
    int? quietEnd,
    bool? clearLog,
    required Duration timeout,
  }) async {
    final PairedDevice? peer = pairedPc;
    if (peer == null) {
      return const ProactiveHelpReply(error: 'unpaired');
    }
    if ((quietStart != null && (quietStart < 0 || quietStart > 23)) ||
        (quietEnd != null && (quietEnd < 0 || quietEnd > 23)) ||
        (quietStart != null && quietEnd != null && quietStart == quietEnd)) {
      return const ProactiveHelpReply(error: 'invalid');
    }
    if (_pendingProactive.length >= kMaxPendingProactive) {
      return const ProactiveHelpReply(error: 'busy');
    }
    final String req = 'proactive-${_newId()}';
    final Completer<ProactiveHelpReply> completer =
        Completer<ProactiveHelpReply>();
    final _PendingProactive pending = _PendingProactive(completer, peer.id);
    _pendingProactive[req] = pending;
    pending.timer = Timer(timeout, () {
      final _PendingProactive? waiting = _pendingProactive.remove(req);
      if (waiting != null && !waiting.completer.isCompleted) {
        waiting.completer.complete(const ProactiveHelpReply(error: 'timeout'));
      }
    });
    final NexusMessage message = NexusMessage(
      type: enabled != null ||
              quietStart != null ||
              quietEnd != null ||
              clearLog == true
          ? NexusMessage.proactiveSet
          : NexusMessage.proactiveGet,
      from: identity.id,
      to: peer.id,
      payload: <String, dynamic>{
        'req': req,
        if (enabled != null) 'enabled': enabled,
        if (quietStart != null) 'quietStart': quietStart,
        if (quietEnd != null) 'quietEnd': quietEnd,
        if (clearLog == true) 'clearLog': true,
      },
      id: _newId(),
      ts: DateTime.now().millisecondsSinceEpoch,
    );
    final bool delivered = await _sendEnc(peer, message);
    if (!delivered) {
      final _PendingProactive? waiting = _pendingProactive.remove(req);
      waiting?.timer?.cancel();
      if (waiting != null && !waiting.completer.isCompleted) {
        waiting.completer.complete(const ProactiveHelpReply(error: 'timeout'));
      }
      return completer.future;
    }
    return completer.future;
  }

  @override
  Future<void> _handleProactiveState(NexusMessage msg) async {
    final Object? req = msg.payload['req'];
    final _PendingProactive? waiting =
        req is String ? _pendingProactive[req] : null;
    // Unknown, already-finished, or wrong-sender replies change nothing.
    if (req is! String || waiting == null) return;
    if (msg.from != waiting.peerId) return;
    _pendingProactive.remove(req);
    waiting.timer?.cancel();
    final bool ok = msg.payload['ok'] == true;
    final ProactiveHelpReply reply = ProactiveHelpReply(
      state: ok ? ProactiveSnapshot.fromJson(msg.payload) : null,
      error: ok ? null : proactiveSafeText(msg.payload['error'], 120),
      ok: ok,
    );
    if (!waiting.completer.isCompleted) waiting.completer.complete(reply);
    notifyListeners();
  }
}
