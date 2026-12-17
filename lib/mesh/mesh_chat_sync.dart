part of 'mesh_service.dart';

/// Chat sync over the existing encrypted mesh: a snapshot of syncable chats is
/// sent when presence proves a peer, when a local edit lands, and when either
/// side grants the "Sync chats" permission. Local-only and incognito chats are
/// filtered out before anything reaches the wire, and both devices must have
/// granted the permission before either sends.
mixin _MeshChatSync on _MeshBase {
  /// The last `chatSync` flag each paired peer advertised in presence.
  final Map<String, bool> _peerChatSyncEnabled = <String, bool>{};

  /// The snapshot revision last accepted by each peer, so an unchanged chat
  /// log is not sent again on every heartbeat.
  final Map<String, int> _chatSyncSentRevision = <String, int>{};

  /// Whether this device and [peerId] may exchange chats right now: both
  /// sides have sync on, both granted the permission, and the peer advertised
  /// its switch in presence.
  bool canSyncChatsWith(String peerId) {
    if (!store.chatSyncEnabled) return false;
    if (!_paired.containsKey(peerId)) return false;
    if (!store.hasPermission(peerId, NexusPermission.syncChats)) return false;
    if (!store.peerGrants(peerId).contains(NexusPermission.syncChats)) {
      return false;
    }
    return _peerChatSyncEnabled[peerId] == true;
  }

  /// Sends the current chat snapshot to every paired device that allows it.
  Future<void> pushChatSync() async {
    if (!store.chatSyncEnabled) return;
    final snapshot = chatSyncSnapshot;
    if (snapshot == null) return;
    for (final PairedDevice peer in _paired.values.toList()) {
      if (!canSyncChatsWith(peer.id)) continue;
      await _sendChatSyncTo(peer, snapshot);
    }
  }

  Future<void> _sendChatSyncTo(
    PairedDevice peer,
    Map<String, dynamic> Function() snapshot,
  ) async {
    if (!canSyncChatsWith(peer.id)) return;
    final Map<String, dynamic> state = snapshot();
    final int rev = (state['rev'] as num?)?.toInt() ?? 0;
    if (_chatSyncSentRevision[peer.id] == rev) return;
    final bool sent = await _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.chatSync,
        from: identity.id,
        to: peer.id,
        payload: state,
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    if (sent) _chatSyncSentRevision[peer.id] = rev;
  }

  @override
  void _notePeerChatSync(String peerId, bool enabled) {
    if (!_paired.containsKey(peerId)) return;
    final bool? previous = _peerChatSyncEnabled[peerId];
    _peerChatSyncEnabled[peerId] = enabled;
    if (!enabled) {
      _chatSyncSentRevision.remove(peerId);
      return;
    }
    if (previous != true) _chatSyncSentRevision.remove(peerId);
    _maybeSyncChats(peerId);
  }

  @override
  void _maybeSyncChats(String peerId) {
    if (!canSyncChatsWith(peerId)) return;
    final snapshot = chatSyncSnapshot;
    if (snapshot == null) return;
    final PairedDevice? peer = _paired[peerId];
    if (peer == null) return;
    unawaited(_sendChatSyncTo(peer, snapshot));
  }

  @override
  void _clearChatSyncState(String peerId) {
    _chatSyncSentRevision.remove(peerId);
  }

  @override
  void _forgetChatSyncPeer(String peerId) {
    _chatSyncSentRevision.remove(peerId);
    _peerChatSyncEnabled.remove(peerId);
  }

  @override
  void _resetChatSyncState() {
    _chatSyncSentRevision.clear();
    _peerChatSyncEnabled.clear();
  }

  @override
  Future<void> _handleChatSync(NexusMessage msg) async {
    if (!store.chatSyncEnabled) return;
    if (!_paired.containsKey(msg.from)) return;
    if (!store.hasPermission(msg.from, NexusPermission.syncChats)) return;
    final callback = onChatSyncReceived;
    if (callback == null) return;
    try {
      await callback(msg.from, Map<String, dynamic>.from(msg.payload));
    } catch (error) {
      debugPrint('NEXUS chat sync: could not apply snapshot from ${msg.from} ($error)');
      return;
    }
    // The merge may have added nothing new to send, but if this device has an
    // unsent revision the peer still needs it (for example after two offline
    // devices meet again).
    _maybeSyncChats(msg.from);
  }
}
