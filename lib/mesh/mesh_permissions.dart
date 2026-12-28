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

  /// Whether [deviceId] may use [permission] on this device. A device with
  /// an explicit scope record is judged by its six tick boxes.
  bool hasPermission(String deviceId, NexusPermission permission) =>
      store.hasScopedPermission(deviceId, permission);

  /// The tick boxes in force for [deviceId] on this device. A legacy device
  /// with no scope record derives them from its old permissions.
  List<PairScope> deviceScopes(String deviceId) => store.scopesFor(deviceId);

  /// Whether [deviceId] is still paired and its scope has [scope] ticked.
  bool deviceHasScope(String deviceId, PairScope scope) {
    if (!_paired.containsKey(deviceId)) return false;
    return store.hasScope(deviceId, scope);
  }

  /// Serving-side guard helper: paired AND allowed by the tick boxes.
  bool deviceAllowsPermission(String deviceId, NexusPermission permission) {
    if (!_paired.containsKey(deviceId)) return false;
    return store.hasScopedPermission(deviceId, permission);
  }

  /// What [deviceId] last told us its tick boxes are. Display only; this
  /// device's own enforcement always reads its local scope.
  List<PairScope> peerScopes(String deviceId) =>
      store.peerScopesFor(deviceId);

  String scopeRefusalFor(NexusPermission permission, String deviceId) {
    final PairScope? scope = pairScopeForPermission(permission);
    if (scope != null && store.hasExplicitScope(deviceId)) {
      return '${_notAllowedYet(permission)} ${scope.refusalMessage}';
    }
    return _notAllowedYet(permission);
  }

  /// Changes what [deviceId] may do here. Only a fresh on-screen yes changes
  /// local scopes: without [freshYes] this returns false and changes nothing.
  /// A remote frame can never call this path.
  Future<bool> setDeviceScopes(
    String deviceId,
    Set<PairScope> scopes, {
    required bool freshYes,
  }) async {
    if (!freshYes) {
      store.logPairingEvent('scope-denied', 'id=$deviceId no fresh yes');
      unawaited(store.save());
      return false;
    }
    final PairedDevice? peer = _paired[deviceId];
    if (peer == null) {
      store.logPairingEvent('scope-denied', 'id=$deviceId not paired');
      unawaited(store.save());
      return false;
    }
    if (store.pairingIdFor(deviceId).isEmpty) {
      // Legacy paired without a pairing id: mint one before the first change.
      await store.initDeviceScope(deviceId, source: 'legacy-upgrade');
    }
    final List<PairScope> clean = PairScope.values
        .where(scopes.contains)
        .toList();
    await store.applyScopeChange(deviceId, clean, source: 'on-screen-yes');
    // Keep the old permission list in step so existing chat-sync and
    // permission-state paths see the same answer.
    store.setGrantedPermissions(
      deviceId,
      clean.map((s) => s.permission),
    );
    await store.save();
    // Tell the peer about the new tick boxes without holding the screen open
    // on a slow or unreachable network path; local enforcement already uses
    // the new scope at the next action.
    unawaited(_sendScopeStateTo(deviceId));
    unawaited(_sendPermissionStateTo(deviceId));
    _clearChatSyncState(deviceId);
    _maybeSyncChats(deviceId);
    notifyListeners();
    return true;
  }

  Future<void> _sendScopeStateTo(String deviceId) async {
    final PairedDevice? peer = _paired[deviceId];
    if (peer == null) return;
    await _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.scopeState,
        from: identity.id,
        to: deviceId,
        payload: <String, dynamic>{
          'subject': deviceId,
          'pairingId': store.pairingIdFor(deviceId),
          'revision': store.revisionFor(deviceId),
          'scopes': store.scopesFor(deviceId).map((s) => s.wire).toList(),
        },
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  /// Validates a scope frame strictly and applies it to the display-only peer
  /// scope. Never changes this device's local scope.
  @visibleForTesting
  Future<bool> validateAndApplyScopeFrame(
    String from,
    Map<String, dynamic> payload,
  ) async {
    Future<bool> reject(String reason) async {
      store.logPairingEvent('scope-rejected', 'from=$from $reason');
      await store.recordScopeRejection(
        from,
        reason,
        revision: payload['revision'] is num
            ? (payload['revision'] as num).toInt()
            : 0,
      );
      await store.save();
      return false;
    }

    if (!_paired.containsKey(from)) return reject('unpaired');
    const Set<String> required = <String>{
      'subject',
      'pairingId',
      'revision',
      'scopes',
    };
    for (final String key in required) {
      if (!payload.containsKey(key)) return reject('missing-$key');
    }
    for (final String key in payload.keys) {
      if (!required.contains(key)) return reject('unknown-field-$key');
    }
    final Object? subject = payload['subject'];
    if (subject is! String || subject != identity.id) {
      return reject('wrong-device');
    }
    final Object? pairingId = payload['pairingId'];
    final String expected = store.pairingIdFor(from);
    if (pairingId is! String ||
        pairingId.isEmpty ||
        expected.isEmpty ||
        pairingId != expected) {
      return reject('pairing-id-mismatch');
    }
    final Object? rawRev = payload['revision'];
    if (rawRev is! int || rawRev <= 0) return reject('bad-revision');
    final int last = store.peerScopeRevisionFor(from);
    if (rawRev <= last) return reject('replay-or-stale');
    final List<PairScope>? scopes = parsePairScopesStrict(payload['scopes']);
    if (scopes == null) return reject('invalid-scopes');
    await store.recordScopeFrame(
      from,
      event: 'scope.peer',
      scopes: scopes,
      revision: rawRev,
      detail: 'accepted',
    );
    await store.save();
    return true;
  }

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
      if (!_paired.containsKey(deviceId)) return;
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
    if (peer == null) {
      notifyListeners();
      return;
    }
    if (allow) {
      for (final NexusPermission permission in request.permissions) {
        store.grantPermission(request.from, permission);
      }
      // Scope only changes through setDeviceScopes with a fresh on-screen
      // yes; answering an old permission card never widens it.
      await store.save();
    }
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
    if (!_paired.containsKey(action.from)) {
      return action.refuse(
        'This device is no longer paired with that device.',
      );
    }
    final NexusPermission? required = action.requiredPermission;
    if (required != null && !deviceAllowsPermission(action.from, required)) {
      return action.refuse(
        scopeRefusalFor(required, action.from),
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
    await _sendScopeStateTo(deviceId);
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
    _maybeSyncPendingRenames(peerId);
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
        if (!store.hasScopedPermission(msg.from, permission)) permission,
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

  @override
  Future<void> _handleScopeState(NexusMessage msg) async {
    final Map<String, dynamic> payload = Map<String, dynamic>.from(msg.payload);
    final bool ok = await validateAndApplyScopeFrame(msg.from, payload);
    if (!ok) return;
    _clearChatSyncState(msg.from);
    _maybeSyncChats(msg.from);
    notifyListeners();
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
