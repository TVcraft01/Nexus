part of 'mesh_service.dart';

/// Chat sync over the existing encrypted mesh: a snapshot of syncable chats is
/// sent when presence proves a peer, when a local edit lands, and when either
/// side grants the "Sync chats" permission. Local-only and incognito chats are
/// filtered out before anything reaches the wire, and both devices must have
/// granted the permission before either sends.
mixin _MeshChatSync on _MeshBase {
  /// The last `chatSync` flag each paired peer advertised in presence.
  final Map<String, bool> _peerChatSyncEnabled = <String, bool>{};

  /// The snapshot revision last accepted by each peer for each named
  /// conversation, so an unchanged conversation is not sent again on every
  /// heartbeat.
  final Map<String, int> _chatSyncSentRevision = <String, int>{};

  String _chatSyncRevKey(String peerId, String sessionId) =>
      '$peerId|$sessionId';

  void _clearPeerChatSyncRevisions(String peerId) {
    final String prefix = '$peerId|';
    _chatSyncSentRevision.removeWhere((String key, _) => key.startsWith(prefix));
  }

  /// Whether this device and [peerId] may exchange chats right now: both
  /// sides have sync on, both granted the permission, and the peer advertised
  /// its switch in presence.
  bool canSyncChatsWith(String peerId) {
    if (!store.chatSyncEnabled) return false;
    if (!_paired.containsKey(peerId)) return false;
    if (!deviceAllowsPermission(peerId, NexusPermission.syncChats)) return false;
    if (!store.peerGrants(peerId).contains(NexusPermission.syncChats)) {
      return false;
    }
    return _peerChatSyncEnabled[peerId] == true;
  }

  /// Sends one named conversation to every paired device that allows it.
  ///
  /// With no explicit id this uses the conversation the app currently has
  /// open. A wide request never falls back to exporting every chat. Returns
  /// true when at least one eligible peer accepted the frame.
  Future<bool> pushChatSync({String? sessionId}) async {
    if (!store.chatSyncEnabled) return false;
    final String named =
        (sessionId ?? chatSyncActiveConversation?.call() ?? '').trim();
    if (named.isEmpty) return false;
    final snapshot = chatSyncSnapshot;
    if (snapshot == null) return false;
    bool anySent = false;
    for (final PairedDevice peer in _paired.values.toList()) {
      if (!canSyncChatsWith(peer.id)) continue;
      if (await _sendChatSyncTo(peer, snapshot, named)) anySent = true;
    }
    return anySent;
  }

  Future<bool> _sendChatSyncTo(
    PairedDevice peer,
    Map<String, dynamic> Function(String sessionId) snapshot,
    String sessionId, {
    bool freshRoute = false,
  }) async {
    if (!canSyncChatsWith(peer.id)) return false;
    final Map<String, dynamic> state = snapshot(sessionId);
    if (state['sessionId'] != sessionId) return false;
    final Object? sessions = state['sessions'];
    final Object? deleted = state['deleted'];
    final bool hasSessions = sessions is List && sessions.isNotEmpty;
    final bool hasDeleted = deleted is Map && deleted.isNotEmpty;
    if (!hasSessions && !hasDeleted) return false;
    try {
      if (jsonEncode(state).length > 460 * 1024) return false;
    } catch (_) {
      return false;
    }
    final int rev = (state['rev'] as num?)?.toInt() ?? 0;
    final String revKey = _chatSyncRevKey(peer.id, sessionId);
    if (_chatSyncSentRevision[revKey] == rev) return false;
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
      fresh: freshRoute,
    );
    if (sent) _chatSyncSentRevision[revKey] = rev;
    return sent;
  }

  @override
  void _notePeerChatSync(String peerId, bool enabled) {
    if (!_paired.containsKey(peerId)) return;
    final bool? previous = _peerChatSyncEnabled[peerId];
    _peerChatSyncEnabled[peerId] = enabled;
    if (!enabled) {
      _clearPeerChatSyncRevisions(peerId);
      return;
    }
    if (previous != true) _clearPeerChatSyncRevisions(peerId);
    _maybeSyncChats(peerId);
  }

  @override
  void _maybeSyncChats(String peerId) {
    if (!canSyncChatsWith(peerId)) return;
    final snapshot = chatSyncSnapshot;
    if (snapshot == null) return;
    final PairedDevice? peer = _paired[peerId];
    if (peer == null) return;
    final Set<String> named = <String>{};
    final String active = (chatSyncActiveConversation?.call() ?? '').trim();
    if (active.isNotEmpty) named.add(active);
    final pending = chatSyncPendingConversations?.call();
    if (pending != null) {
      for (final String id in pending) {
        final String trimmed = id.trim();
        if (trimmed.isNotEmpty) named.add(trimmed);
      }
    }
    for (final String sessionId in named) {
      unawaited(_sendChatSyncTo(peer, snapshot, sessionId, freshRoute: true));
    }
  }

  /// Test seam: sends an arbitrary chat-sync payload as this paired device.
  @visibleForTesting
  Future<bool> debugSendChatSyncFrame(
    String peerId,
    Map<String, dynamic> payload,
  ) async {
    final PairedDevice? peer = _paired[peerId];
    if (peer == null) return false;
    return _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.chatSync,
        from: identity.id,
        to: peerId,
        payload: payload,
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  @override
  void _clearChatSyncState(String peerId) {
    _clearPeerChatSyncRevisions(peerId);
  }

  @override
  void _forgetChatSyncPeer(String peerId) {
    _clearPeerChatSyncRevisions(peerId);
    _peerChatSyncEnabled.remove(peerId);
  }

  @override
  void _resetChatSyncState() {
    _chatSyncSentRevision.clear();
    _peerChatSyncEnabled.clear();
  }

  /// Compare two chat-sync snapshots without their local revision counters.
  /// Used to stop identical tombstones or snapshots from bouncing forever.
  bool _sameChatSyncContent(Map<String, dynamic> a, Map<String, dynamic> b) {
    try {
      final Object? aName = a['sessionId'];
      final Object? bName = b['sessionId'];
      if (aName != bName) return false;
      return jsonEncode(<String, Object?>{
            'sessionId': aName,
            'sessions': a['sessions'],
            'deleted': a['deleted'],
          }) ==
          jsonEncode(<String, Object?>{
            'sessionId': bName,
            'sessions': b['sessions'],
            'deleted': b['deleted'],
          });
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> _handleChatSync(NexusMessage msg) async {
    if (!store.chatSyncEnabled) return;
    if (!_paired.containsKey(msg.from)) return;
    if (!deviceAllowsPermission(msg.from, NexusPermission.syncChats)) { await store.recordScopeRejection(msg.from, 'chat scope off'); await store.save(); return; }
    final callback = onChatSyncReceived;
    if (callback == null) return;
    try {
      await callback(msg.from, Map<String, dynamic>.from(msg.payload));
    } catch (error) {
      debugPrint('NEXUS chat sync: could not apply snapshot from ${msg.from} (${error.runtimeType})');
      return;
    }
    // A peer that still carries a conversation this device has tombstoned
    // missed our delete (for example while offline). Resend only that named
    // tombstone; a peer reporting its own tombstone has no stale copy to fix.
    final Object? rawIncomingId = msg.payload['sessionId'];
    final String incomingId = rawIncomingId is String ? rawIncomingId : '';
    final snapshot = chatSyncSnapshot;
    if (incomingId.isNotEmpty && snapshot != null) {
      final Object? rawSessions = msg.payload['sessions'];
      final bool peerHasStale =
          rawSessions is List &&
          rawSessions.any(
            (Object? raw) => raw is Map && raw['id'] == incomingId,
          );
      if (peerHasStale) {
        final Map<String, dynamic> local = snapshot(incomingId);
        final Object? deleted = local['deleted'];
        final PairedDevice? peer = _paired[msg.from];
        if (deleted is Map &&
            deleted.containsKey(incomingId) &&
            peer != null &&
            canSyncChatsWith(peer.id)) {
          // The peer just proved a live inbound route; drop any cached
          // outbound socket for it so the resend takes that live path.
          final Socket? cachedOut = _outbound.remove(peer.id);
          cachedOut?.destroy();
          _chatSyncSentRevision.remove(_chatSyncRevKey(peer.id, incomingId));
          await _sendChatSyncTo(
            peer,
            snapshot,
            incomingId,
            freshRoute: true,
          );
        }
      }
    }
    // Only the named conversation may be echoed back. Never answer a wide,
    // empty or malformed frame with this device's active or pending
    // conversations. An identical snapshot/tombstone is not echoed, so two
    // devices cannot bounce the same state forever.
    if (incomingId.isNotEmpty && snapshot != null) {
      final Map<String, dynamic> local = snapshot(incomingId);
      if (local['sessionId'] == incomingId &&
          !_sameChatSyncContent(local, msg.payload)) {
        final PairedDevice? peer = _paired[msg.from];
        if (peer != null && canSyncChatsWith(peer.id)) {
          unawaited(_sendChatSyncTo(peer, snapshot, incomingId));
        }
      }
    }
  }
}
