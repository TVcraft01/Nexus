part of 'mesh_service.dart';

/// Per-device permissions over the mesh: the serving side's guard, the request
/// and answer frames, and the state a paired device sees.
///
/// The rule this mixin enforces is one sentence: nothing runs on a device for a
/// peer unless its owner granted the permission that action needs. The store
/// keeps the grants per device and starts empty for every pairing. A request
/// and its answer travel encrypted; a grant or a revoke is sent to the paired
/// device so it can see what it was granted, and the state is re-sent once per
/// session when presence proves the peer.
mixin _MeshPermissions on _MeshBase {
  /// Requests waiting for this device's owner to answer, in arrival order.
  final List<IncomingPermissionRequest> _incomingPermissionRequests =
      <IncomingPermissionRequest>[];

  /// Peers this session has already sent a permission state to. Presence pongs
  /// arrive every few seconds; state travels once per session plus on change.
  final Set<String> _permissionStateSent = <String>{};

  /// The permissions this device granted to [deviceId].
  Set<NexusPermission> grantedPermissions(String deviceId) =>
      store.grantedPermissions(deviceId);

  /// Whether [deviceId] may use [permission] on this device.
  bool hasPermission(String deviceId, NexusPermission permission) =>
      store.hasPermission(deviceId, permission);

  /// What [deviceId] says it has granted to this device.
  Set<NexusPermission> peerGrants(String deviceId) =>
      store.peerGrants(deviceId);

  /// Whether a permission request is waiting for the owner on this device.
  bool get hasIncomingPermissionRequest =>
      _incomingPermissionRequests.isNotEmpty;

  /// Claims the oldest waiting permission request, if any. One owner: taking it
  /// removes it from the queue, so a second surface cannot answer it twice.
  IncomingPermissionRequest? takeIncomingPermissionRequest() {
    if (_incomingPermissionRequests.isEmpty) return null;
    return _incomingPermissionRequests.removeAt(0);
  }

  /// Grants or revokes one permission for [deviceId] on this device, persists
  /// it, and tells the paired device what it may now do.
  Future<void> setPermission(
    String deviceId,
    NexusPermission permission,
    bool granted,
  ) async {
    if (granted) {
      store.grantPermission(deviceId, permission);
    } else {
      store.revokePermission(deviceId, permission);
    }
    await store.save();
    await _sendPermissionStateTo(deviceId);
    _clearChatSyncState(deviceId);
    _maybeSyncChats(deviceId);
    notifyListeners();
  }

  /// Grants [permission] to [deviceId] on this device.
  Future<void> grantPermission(String deviceId, NexusPermission permission) =>
      setPermission(deviceId, permission, true);

  /// Revokes [permission] from [deviceId] on this device.
  Future<void> revokePermission(String deviceId, NexusPermission permission) =>
      setPermission(deviceId, permission, false);

  /// Asks a paired device for [permission]. Answers whether the request left
  /// this device; the answer arrives later as a state change and is visible in
  /// [peerGrants]. The owner on the other device sees a request card.
  Future<bool> requestPermission(
    String deviceId,
    NexusPermission permission, {
    String reason = '',
  }) async {
    final PairedDevice? peer = _paired[deviceId];
    if (peer == null) return false;
    final String requestId =
        'perm-${DateTime.now().microsecondsSinceEpoch}';
    return _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.permissionRequest,
        from: identity.id,
        to: deviceId,
        payload: <String, dynamic>{
          'requestId': requestId,
          'permissions': <String>[permission.name],
          if (reason.isNotEmpty) 'reason': reason,
        },
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  /// Asks a paired device to report what it has granted to this device, so the
  /// Permissions screen shows the live answer rather than a stale one.
  Future<void> requestPermissionState(String deviceId) =>
      _sendPermissionStateTo(deviceId, request: true);

  /// Answers a request card on this device. Allow grants the requested
  /// permissions and tells the peer; Not now grants nothing and tells the peer
  /// so it can ask again later from its Permissions screen.
  Future<void> answerPermissionRequest(
    IncomingPermissionRequest request,
    bool allow,
  ) async {
    final PairedDevice? peer = _paired[request.from];
    if (allow) {
      for (final NexusPermission permission in request.permissions) {
        store.grantPermission(request.from, permission);
      }
      await store.save();
    }
    if (peer != null) {
      await _sendPermissionAnswer(
        peer,
        request.id,
        allow ? PermissionAnswer.allowed : PermissionAnswer.notNow,
      );
      if (allow) {
        await _sendPermissionStateTo(peer.id);
        _clearChatSyncState(peer.id);
        _maybeSyncChats(peer.id);
      }
    }
    notifyListeners();
  }

  /// Runs an action a peer asked for only when this device's owner granted the
  /// permission it needs. This is the serving-side guard: the UI's card is not
  /// the thing that decides — every call to run a peer's action goes through
  /// here, and an ungranted action is answered "not allowed yet" with the
  /// permission id so the sender can offer to ask for it.
  Future<AgentDispatchResult> resolveIncomingAgentAction(
    IncomingAgentAction action,
    Future<AgentDispatchResult> Function() body,
  ) async {
    final NexusPermission? required = action.requiredPermission;
    if (required != null && !store.hasPermission(action.from, required)) {
      return action.refuse(
        _notAllowedYet(required),
        permission: required.name,
      );
    }
    return action.resolveWith(body);
  }

  Future<void> _sendPermissionStateTo(
    String deviceId, {
    bool request = false,
  }) async {
    final PairedDevice? peer = _paired[deviceId];
    if (peer == null) return;
    final List<String> granted =
        store.grantedPermissions(deviceId).map((p) => p.name).toList()..sort();
    await _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.permissionState,
        from: identity.id,
        to: deviceId,
        payload: <String, dynamic>{
          'granted': granted,
          if (request) 'request': true,
        },
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  Future<void> _sendPermissionAnswer(
    PairedDevice peer,
    String requestId,
    PermissionAnswer answer,
  ) async {
    final List<String> all =
        store.grantedPermissions(peer.id).map((p) => p.name).toList()..sort();
    await _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.permissionAnswer,
        from: identity.id,
        to: peer.id,
        payload: <String, dynamic>{
          'requestId': requestId,
          'answer': answer.name,
          'granted': all,
        },
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  /// Called when a proven peer is heard for the first time in this session:
  /// sends this device's grants for that peer so its Permissions screen can
  /// show what it was granted.
  @override
  void _maybeSyncPermissionState(String peerId) {
    if (!_paired.containsKey(peerId)) return;
    if (!_permissionStateSent.add(peerId)) return;
    unawaited(_sendPermissionStateTo(peerId));
  }

  @override
  void _clearPermissionState(String peerId) {
    _permissionStateSent.remove(peerId);
    _incomingPermissionRequests.removeWhere((r) => r.from == peerId);
    _forgetChatSyncPeer(peerId);
  }

  /// Queues a request card when a guarded action, file request or brain ask
  /// arrived without its permission. Duplicates for the same peer and
  /// permission collapse into the card already waiting.
  @override
  Future<void> _queuePermissionRequest(
    String peerId,
    NexusPermission permission, {
    String reason = '',
  }) async {
    if (!_paired.containsKey(peerId)) return;
    final bool already = _incomingPermissionRequests.any(
      (r) =>
          r.from == peerId &&
          r.permissions.length == 1 &&
          r.permissions.first == permission,
    );
    if (already) return;
    _incomingPermissionRequests.add(
      IncomingPermissionRequest(
        id: 'guard-${permission.name}-${DateTime.now().microsecondsSinceEpoch}',
        from: peerId,
        permissions: <NexusPermission>[permission],
        reason: reason,
      ),
    );
    notifyListeners();
  }

  @override
  String _notAllowedYet(NexusPermission permission) => notAllowedYetMessage(
    ownerName: identity.name,
    platform: identity.platform,
    permission: permission,
  );

  @override
  Future<void> _handlePermissionRequest(NexusMessage msg) async {
    final PairedDevice? peer = _paired[msg.from];
    if (peer == null) return;
    final String requestId = msg.payload['requestId']?.toString() ?? '';
    final Object? raw = msg.payload['permissions'];
    final List<NexusPermission> requested = <NexusPermission>[];
    if (raw is List) {
      for (final Object? item in raw) {
        final NexusPermission? permission = permissionFromWire(item);
        if (permission != null && !requested.contains(permission)) {
          requested.add(permission);
        }
      }
    }
    if (requested.isEmpty) return;
    final List<NexusPermission> missing = <NexusPermission>[
      for (final NexusPermission permission in requested)
        if (!store.hasPermission(msg.from, permission)) permission,
    ];
    // Already allowed: answer at once so the asker's screen stops waiting.
    if (missing.isEmpty) {
      await _sendPermissionAnswer(peer, requestId, PermissionAnswer.allowed);
      await _sendPermissionStateTo(peer.id);
      return;
    }
    final String reason = msg.payload['reason']?.toString() ?? '';
    _incomingPermissionRequests.add(
      IncomingPermissionRequest(
        id: requestId.isEmpty
            ? 'perm-${DateTime.now().microsecondsSinceEpoch}'
            : requestId,
        from: msg.from,
        permissions: missing,
        reason: reason,
      ),
    );
    notifyListeners();
  }

  @override
  Future<void> _handlePermissionAnswer(NexusMessage msg) async {
    if (!_paired.containsKey(msg.from)) return;
    _storePeerGrants(msg);
    await store.save();
    _clearChatSyncState(msg.from);
    _maybeSyncChats(msg.from);
    notifyListeners();
  }

  @override
  Future<void> _handlePermissionState(NexusMessage msg) async {
    if (!_paired.containsKey(msg.from)) return;
    if (msg.payload['request'] == true) {
      await _sendPermissionStateTo(msg.from);
    }
    if (msg.payload.containsKey('granted')) {
      _storePeerGrants(msg);
      await store.save();
      _clearChatSyncState(msg.from);
      _maybeSyncChats(msg.from);
      notifyListeners();
    }
  }

  void _storePeerGrants(NexusMessage msg) {
    final Object? raw = msg.payload['granted'];
    final List<NexusPermission> granted = <NexusPermission>[];
    if (raw is List) {
      for (final Object? item in raw) {
        final NexusPermission? permission = permissionFromWire(item);
        if (permission != null && !granted.contains(permission)) {
          granted.add(permission);
        }
      }
    }
    store.setPeerGrants(msg.from, granted);
  }
}
