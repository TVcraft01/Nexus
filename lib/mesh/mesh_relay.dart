part of 'mesh_service.dart';

/// Relay: how a message crosses from one device to another — the frame
/// dispatcher, the agent/brain request plumbing that carries a question to
/// a peer and its answer back, and the multi-hop path to a serial node on
/// someone else's cable.
///
/// Split out of `mesh_service.dart` without touching the code. The state
/// that belongs to a request in flight lives here with it; the sockets,
/// keys and peers it rides on stay shared on [_MeshBase].
mixin _MeshRelay on _MeshBase {
  final Map<String, String> _serialRequesters =
      {}; // serialId -> last peer to ask

  /// An action request that arrived from another device over the mesh:
  /// `{'from': peerId, 'request': AgentRequest}`. The peer already asked its
  /// user; THIS device re-gates before executing (its approval value is never
  /// trusted) and answers with [sendAgentResult].
  ///
  /// Read by the assistant view, which is the only surface that consumed it
  /// before this pass. The launched shell claims the request through
  /// [takeIncomingAgentAction] instead, which clears this field — one request,
  /// one owner.
  Map<String, dynamic>? lastIncomingAgentRequest;

  /// The request [lastIncomingAgentRequest] names, as the type that cannot be
  /// handled without answering it. Null when nothing is waiting, when the
  /// assistant view already dismissed it, or once it has been claimed.
  final List<IncomingAgentAction> _incomingActions = <IncomingAgentAction>[];

  /// Recently queued peer action request ids, so a retry of the same request
  /// cannot run twice. Bounded and pruned by age.
  final Map<String, int> _recentPeerActionIds = <String, int>{};

  /// In-flight replies keyed by request id. Completed by `agent.result` or a
  /// timeout, so a sender can await the remote's answer.
  final Map<String, Completer<AgentDispatchResult?>> _pendingAgentResults = {};
  final Map<String, String> _pendingAgentPeers = {};

  final Map<String, Completer<BrainReply?>> _pendingBrainResults = {};
  final Map<String, String> _pendingBrainPeers = {};

  // One model call at a time per peer, at most two across all peers: a
  // paired phone must not be able to queue an unbounded backlog of work.
  final Map<String, int> _brainInFlight = {};
  int _brainInFlightTotal = 0;

  /// A model call may not hold its one-in-flight slot forever. The caller's
  /// own timeout is usually shorter; this frees the slot even if the caller
  /// vanished or the local model stalled.
  @visibleForTesting
  Duration brainAskTimeout = const Duration(seconds: 90);

  /// A node on our cable reported something — relay it to whichever peer
  /// asked (multi-hop), or note it locally.
  @override
  void _relaySerialUp(String deviceId, Map<String, dynamic> data) {
    final requester = _serialRequesters[deviceId];
    if (requester != null && _paired.containsKey(requester)) {
      unawaited(
        _sendEnc(
          _paired[requester]!,
          NexusMessage(
            type: NexusMessage.serialUp,
            from: deviceId,
            to: requester,
            payload: {
              'data': data,
              'name': _serial?.byId(deviceId)?.name ?? deviceId,
            },
            id: _newId(),
            ts: DateTime.now().millisecondsSinceEpoch,
          ),
        ),
      );
    }
    lastSerialUp = {
      'from': deviceId,
      'name': _serial?.byId(deviceId)?.name ?? deviceId,
      'data': data,
    };
    notifyListeners();
  }

  /// Asks a paired device's brain a question and waits for its reply — the
  /// mesh half of [DistributedBrain]. Completes with null when the request
  /// could not be delivered or the peer never answered within [timeout].
  /// The completer is registered BEFORE sending, so an instant reply can
  /// never be missed — exactly like [sendAgentRequest].
  Future<BrainReply?> requestBrainAnswer(
    String deviceId, {
    required String system,
    required List<ChatTurn> history,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final peer = _paired[deviceId];
    if (peer == null) return null;
    final requestId = 'brain-${DateTime.now().microsecondsSinceEpoch}';
    final completer = Completer<BrainReply?>();
    _pendingBrainResults[requestId] = completer;
    _pendingBrainPeers[requestId] = deviceId;
    Timer(timeout, () {
      final pending = _pendingBrainResults.remove(requestId);
      _pendingBrainPeers.remove(requestId);
      if (pending != null && !pending.isCompleted) pending.complete(null);
    });
    final delivered = await _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.brainAsk,
        from: identity.id,
        to: deviceId,
        payload: {
          'requestId': requestId,
          'system': system,
          'history': [
            for (final turn in history)
              {'role': turn.role, 'content': turn.content},
          ],
        },
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    debugPrint(
      'NEXUS brain: ask ${peer.id} delivered=$delivered request=$requestId',
    );
    if (!delivered) {
      final pending = _pendingBrainResults.remove(requestId);
      _pendingBrainPeers.remove(requestId);
      if (pending != null && !pending.isCompleted) pending.complete(null);
      return null;
    }
    return completer.future;
  }

  /// Sends a brain's reply back to the device that delegated the question.
  Future<bool> sendBrainAnswer(
    String deviceId,
    String requestId,
    BrainReply reply,
  ) async {
    final peer = _paired[deviceId];
    if (peer == null) return false;
    return await _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.brainAnswer,
        from: identity.id,
        to: deviceId,
        payload: {
          'requestId': requestId,
          if (reply.text != null && reply.text!.isNotEmpty) 'text': reply.text,
          'reachable': reply.reachable,
        },
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  /// Sends an approved action to a paired device ("call mom" routed to the
  /// phone). Completes with the remote device's typed reply, or null when the
  /// request could not be delivered or the peer never answered within ten
  /// seconds. The completer is registered BEFORE sending so an instant reply
  /// can never be missed.
  Future<AgentDispatchResult?> sendAgentRequest(
    String deviceId,
    AgentRequest request,
  ) async {
    final peer = _paired[deviceId];
    if (peer == null) return null;
    final completer = Completer<AgentDispatchResult?>();
    _pendingAgentResults[request.requestId] = completer;
    _pendingAgentPeers[request.requestId] = deviceId;
    Timer(const Duration(seconds: 15), () {
      final pending = _pendingAgentResults.remove(request.requestId);
      _pendingAgentPeers.remove(request.requestId);
      if (pending != null && !pending.isCompleted) pending.complete(null);
    });
    final delivered = await _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.agentAction,
        from: identity.id,
        to: deviceId,
        payload: {'request': request.toJson()},
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    if (!delivered) {
      final pending = _pendingAgentResults.remove(request.requestId);
      _pendingAgentPeers.remove(request.requestId);
      if (pending != null && !pending.isCompleted) pending.complete(null);
      return null;
    }
    return completer.future;
  }

  /// Whether an `agent.action` frame from [id] has proved itself.
  ///
  /// Three conditions, and all three are needed before a pre-approval may be
  /// spent — see [IncomingAgentAction.trusted] and the shell's decision:
  ///
  /// 1. **the frame arrived encrypted** — the channel key came from a pairing
  ///    secret, so the bytes are the peer's;
  /// 2. **the peer is paired** — there is a record to hang a promise on;
  /// 3. **this session derived the key** — a pairing that exists but has never
  ///    carried a frame is a row, not a peer. A restart forgets this, and a
  ///    request that arrives before the first exchange is asked about rather
  ///    than run, which is the safe direction for the doubt.
  ///
  /// Named and separate because 'auto' is the only thing in the app that acts
  /// without a person watching, and "we think this is probably them" is not a
  /// standard to spend that on.
  bool agentFrameProven(String id, {required bool encrypted}) =>
      encrypted &&
      (_paired[id]?.pairingSecret.isNotEmpty ?? false) &&
      _sessionKeys.containsKey(id);

  /// A permission or proactive frame is acted on only from a paired device
  /// with a real pairing secret and only when addressed to this device.
  bool _isAcceptedSensitiveFrame(NexusMessage msg) =>
      (_paired[msg.from]?.pairingSecret.isNotEmpty ?? false) &&
      msg.to == identity.id;

  /// Claims the peer-initiated action that is waiting, if any.
  ///
  /// One owner: taking it clears [lastIncomingAgentRequest] as well, so a
  /// second surface cannot pick up a request the first one is already
  /// answering. Null on every call after the first.
  /// Records a peer request id once. False means it was already seen.
  bool _claimPeerActionId(String peerId, String requestId) {
    final int now = DateTime.now().millisecondsSinceEpoch;
    const int ttlMs = 10 * 60 * 1000;
    _recentPeerActionIds.removeWhere((String _, int at) => now - at > ttlMs);
    final String key = '$peerId\u0000$requestId';
    if (_recentPeerActionIds.containsKey(key)) return false;
    if (_recentPeerActionIds.length >= 256) {
      String oldestKey = _recentPeerActionIds.keys.first;
      int oldest = _recentPeerActionIds[oldestKey]!;
      for (final MapEntry<String, int> entry in _recentPeerActionIds.entries) {
        if (entry.value < oldest) {
          oldest = entry.value;
          oldestKey = entry.key;
        }
      }
      _recentPeerActionIds.remove(oldestKey);
    }
    _recentPeerActionIds[key] = now;
    return true;
  }

  IncomingAgentAction? takeIncomingAgentAction() {
    if (_incomingActions.isEmpty) return null;
    final IncomingAgentAction pending = _incomingActions.removeAt(0);
    if (_incomingActions.isEmpty) {
      lastIncomingAgentRequest = null;
    } else {
      final IncomingAgentAction next = _incomingActions.first;
      lastIncomingAgentRequest = {'from': next.from, 'request': next.request};
    }
    return pending;
  }

  /// Sends the outcome of an action request back to the requesting device.
  /// Only the status, message and (for plain answers) the text travel — the
  /// remote does not need our device snapshots or plans.
  Future<bool> sendAgentResult(
    String deviceId,
    String requestId,
    AgentDispatchResult result,
  ) async {
    final peer = _paired[deviceId];
    if (peer == null) return false;
    final text = result.dispatch is AgentMessage
        ? (result.dispatch! as AgentMessage).text
        : null;
    return await _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.agentResult,
        from: identity.id,
        to: deviceId,
        payload: {
          'requestId': requestId,
          'status': result.status.name,
          'message': result.message,
          if (result.permission != null) 'permission': result.permission,
          if (text != null && text.isNotEmpty) 'text': text,
        },
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  /// True only when the displayed peer request is still exactly this sender
  /// and request id. A stale prompt uses this before it can act: if a newer
  /// request replaced it, the old prompt must not approve the new one.
  bool isCurrentIncomingAgentRequest(String from, String requestId) {
    final raw = lastIncomingAgentRequest;
    if (raw == null) return false;
    if (raw['from'] != from) return false;
    final request = raw['request'];
    return request is AgentRequest &&
        request.requestId == requestId &&
        request.requestId.trim().isNotEmpty;
  }

  /// The assistant answered the incoming request (approved or denied) — clear
  /// it so the card disappears and the next request can show. When [from] and
  /// [requestId] are given, only the exact current request is dismissed; a
  /// stale answer leaves a newer prompt untouched.
  bool dismissIncomingAgentRequest({String? from, String? requestId}) {
    if (from != null || requestId != null) {
      if (from == null || requestId == null) return false;
      if (!isCurrentIncomingAgentRequest(from, requestId)) return false;
    }
    // Drop the matching claimed action, then surface the next queued request
    // instead of merging two prompts into one card.
    if (_incomingActions.isNotEmpty) {
      final raw = lastIncomingAgentRequest;
      final current = raw?['request'];
      if (raw == null || current is! AgentRequest || current.requestId == requestId || requestId == null) {
        _incomingActions.removeAt(0);
      } else {
        _incomingActions.removeWhere((a) =>
            a.request.requestId == current.requestId && a.from == raw['from']);
      }
    }
    if (_incomingActions.isEmpty) {
      lastIncomingAgentRequest = null;
    } else {
      final next = _incomingActions.first;
      lastIncomingAgentRequest = {'from': next.from, 'request': next.request};
    }
    notifyListeners();
    return true;
  }

  /// Sends a small command payload to a serial node — over our own cable, or
  /// through whichever paired device hosts it (multi-hop relay).
  Future<bool> sendSerialMessage(String id, Map<String, dynamic> data) async {
    final local = _serial?.byId(id);
    if (local != null) {
      return await _serial!.sendMessage(id, data);
    }
    final hostId = _serialHosts[id];
    final host = hostId == null ? null : _paired[hostId];
    if (host == null) return false;
    _serialRequesters[id] = identity.id;
    return await _sendEnc(
      host,
      NexusMessage(
        type: NexusMessage.serialMsg,
        from: identity.id,
        to: id,
        payload: {'data': data},
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  /// The serial devices on our cable, as announced to peers in ping/pong.
  /// Only live nodes: an unplugged node must not be offered for relay.
  @override
  List<Map<String, dynamic>> _serialAnnouncement() {
    return (_serial?.liveDevices ?? const [])
        .map((d) => {'id': d.id, 'name': d.name, 'caps': d.caps})
        .toList();
  }

  /// Remembers which serial nodes a peer has on its cable. Anything not
  /// announced anymore is forgotten.
  void _noteSerialHosts(String peerId, Object? raw) {
    final list = raw is List ? raw.whereType<Map>().toList() : const [];
    final seen = <String>{};
    for (final item in list) {
      final id = item['id']?.toString();
      if (id == null || id.isEmpty) continue;
      seen.add(id);
      _serialHosts[id] = peerId;
      _serialNames[id] = item['name']?.toString() ?? id;
      _serialCaps[id] =
          (item['caps'] as List?)?.whereType<String>().toList() ??
          const ['ping', 'msg'];
    }
    final stale = _serialHosts.entries
        .where((e) => e.value == peerId && !seen.contains(e.key))
        .map((e) => e.key)
        .toList();
    for (final id in stale) {
      _serialHosts.remove(id);
      _serialNames.remove(id);
      _serialCaps.remove(id);
    }
  }

  @override
  Future<void> _handleMessage(
    NexusMessage msg,
    Socket socket, {
    required bool encrypted,
    String? provenId,
    String? sourceAddress,
  }) async {
    // The identity a frame may speak as is the one the channel proved, never
    // the one it claims. Decrypting with a peer's key proves which peer sent
    // the bytes, so a frame whose `from` is a different device is either a
    // bug or an attempt to act as that device — and every trusted thing below
    // (presence, routes, learned phrases, facts, device-addressed answers)
    // hangs off `msg.from`. Dropped before the replay guard so a forged id
    // cannot burn a frame id a real peer still needs.
    //
    // One frame is not speaking as anyone: `serial.up` relays a payload from a
    // node on the *sender's* cable, so its `from` names that node and the
    // sender vouches for it over its own authenticated connection. It is
    // exempt only when addressed to us, and it carries no authority — it fills
    // a field for the UI to show.
    final relayedOriginator =
        msg.type == NexusMessage.serialUp && msg.to == identity.id;
    if (provenId != null && msg.from != provenId && !relayedOriginator) {
      debugPrint(
        'NEXUS mesh: dropped ${msg.type} claiming ${msg.from} on a connection '
        'authenticated as $provenId',
      );
      return;
    }

    // Every frame is processed exactly once and must be fresh, plaintext or
    // encrypted. A replay is the same bytes with the same id, so this is where
    // a captured presence claim, clipboard push or agent instruction stops
    // being a second event. A stale or undated frame is refused the same way
    // on the PC and the phone.
    if (msg.id.isEmpty || msg.ts <= 0) return;
    if ((DateTime.now().millisecondsSinceEpoch - msg.ts).abs() > 120000) {
      return;
    }
    if (!_remember(msg.id)) {
      debugPrint('NEXUS mesh: dropped replayed ${msg.type} from ${msg.from}');
      return;
    }

    switch (msg.type) {
      case NexusMessage.ping:
        if (msg.from.isEmpty || !isValidDeviceId(msg.from)) return;
        // A ping tells us who is talking, but being *told* is not knowing.
        // Presence and routes are state we act on, so they only move for a
        // peer that proves it holds the session key. An unproven claim is
        // still heard — that is how a new device becomes discoverable — it
        // just cannot reach trusted state.
        final proven = await _presenceProven(msg, encrypted: encrypted);
        if (proven && _paired.containsKey(msg.from)) {
          _inboundPeer[socket] = msg.from;
        }
        final payload = msg.payload;
        if (_paired.containsKey(msg.from)) {
          _notePeerVersion(msg.from, payload['appVersion']);
          _noteSerialHosts(msg.from, payload['serial']);
          _notePeerCapabilities(
            msg.from,
            payload[NexusMessage.caps],
            proven: proven,
          );
          if (proven) _notePeerBrain(msg.from, payload['brain'] == true);
          if (proven) _notePeerChatSync(msg.from, payload['chatSync'] == true);
          if (proven) _maybeSyncPermissionState(msg.from);
          if (proven) _maybeSyncChats(msg.from);
        }
        final name = payload['name'] as String? ?? 'Unknown device';
        final port = (payload['port'] as num?)?.toInt();
        final ips = (payload['ips'] as List?)?.whereType<String>().toList();
        _noteSeen(msg.from, verified: proven);
        debugPrint(
          'NEXUS mesh: ping <- ${msg.from} from ${sourceAddress ?? 'unknown'}'
          '${proven ? '' : ' (unproven)'}',
        );
        if (port != null && port > 0 && port <= 65535) {
          await _learnAddress(
            msg.from,
            sourceAddress ?? '',
            port,
            name,
            payload['platform'] as String? ?? 'other',
            ips: ips,
            trusted: proven,
          );
        }
        if (proven && _paired.containsKey(msg.from)) {
          await _notePeerIrohTicket(msg.from, payload['iroh']);
        }
        final pong = await _signedPresence(
          NexusMessage(
            type: NexusMessage.pong,
            from: identity.id,
            to: msg.from,
            payload: {
              'name': identity.name,
              'platform': identity.platform,
              'appVersion': appVersion,
              'port': store.port,
              'ips': await _myIps(),
              'iroh': irohLink?.ticket ?? '',
              'serial': _serialAnnouncement(),
              NexusMessage.caps: await _capabilityAnnouncement(),
              'brain': brain != null,
              'chatSync': store.chatSyncEnabled,
              if (_tailscale != null)
                'tailscale': {
                  'online': _tailscale!.online,
                  if (_tailscale!.ipv4 != null) 'ipv4': _tailscale!.ipv4,
                },
            },
            id: _newId(),
            ts: DateTime.now().millisecondsSinceEpoch,
          ),
        );
        await _sendPlain(socket, pong);

      case NexusMessage.pong:
        if (msg.from.isEmpty || !isValidDeviceId(msg.from)) return;
        // Same rule as the ping: a proven pong is what makes a peer online,
        // and only a proven pong may move where we reach it.
        final proven = await _presenceProven(msg, encrypted: encrypted);
        _noteSeen(msg.from, verified: proven);
        debugPrint(
          'NEXUS mesh: pong <- ${msg.from}${proven ? '' : ' (unproven)'}',
        );
        final payload = msg.payload;
        if (_paired.containsKey(msg.from)) {
          _notePeerVersion(msg.from, payload['appVersion']);
          _noteSerialHosts(msg.from, payload['serial']);
          _notePeerCapabilities(
            msg.from,
            payload[NexusMessage.caps],
            proven: proven,
          );
          if (proven) _notePeerBrain(msg.from, payload['brain'] == true);
          if (proven) _notePeerChatSync(msg.from, payload['chatSync'] == true);
          if (proven) _maybeSyncPermissionState(msg.from);
          if (proven) _maybeSyncChats(msg.from);
        }
        final name = payload['name'] as String?;
        final port = (payload['port'] as num?)?.toInt();
        final ips = (payload['ips'] as List?)?.whereType<String>().toList();
        if (port != null &&
            name != null &&
            port > 0 &&
            port <= 65535) {
          await _learnAddress(
            msg.from,
            sourceAddress ?? '',
            port,
            name,
            payload['platform'] as String? ?? 'other',
            ips: ips,
            trusted: proven,
          );
        }
        if (proven && _paired.containsKey(msg.from)) {
          await _notePeerIrohTicket(msg.from, payload['iroh']);
        }

      case NexusMessage.pairRequest:
        // Deliberately not handled here. A pairing request is legitimate only
        // when it decrypts under the code the user is showing — that is the
        // proof, and it is what [_tryPairingFrame] establishes before calling
        // [_handlePairRequest]. Handling the plaintext form would let a
        // stranger add itself to the paired list and spend the code the user
        // is looking at, so this door stays shut.
        break;

      case NexusMessage.pairAccept:
        // Handled inside pairWith's own flow; reaching here means an
        // unexpected duplicate — ignore.
        break;

      case NexusMessage.pairReject:
        break;

      case NexusMessage.clipboard:
        if (!encrypted) return; // clipboard text must never ride in plaintext
        await _handleIncomingClip(msg);

      case NexusMessage.clipboardAck:
        if (!encrypted) return;
        final req = msg.payload['req'];
        final ack = req is String ? _pendingClipboardAcks.remove(req) : null;
        if (ack != null && !ack.isCompleted) ack.complete(true);

      case NexusMessage.clipboardNotify:
        // No longer used — kept for backward compatibility with older peers.
        break;

      case NexusMessage.clipboardPull:
        // No longer used — kept for backward compatibility with older peers.
        break;

      case NexusMessage.fileList:
        if (!encrypted) return; // file paths are private — never in plaintext
        await _handleFileListRequest(msg);

      case NexusMessage.fileGet:
        if (!encrypted) return;
        await _handleFileGetRequest(msg);

      case NexusMessage.fileListResult:
        if (!encrypted) return;
        await _handleFileListResult(msg);

      case NexusMessage.fileChunk:
        if (!encrypted) return;
        await _handleFileChunk(msg);

      case NexusMessage.filePush:
        if (!encrypted) return;
        await _handleFilePush(msg);

      case NexusMessage.filePushAck:
        if (!encrypted) return;
        await _handleFilePushAck(msg);

      case NexusMessage.fileDelete:
        if (!encrypted) return;
        await _handleFileDelete(msg);

      case NexusMessage.fileDeleteAck:
        if (!encrypted) return;
        await _handleFileDeleteAck(msg);

      case NexusMessage.fileOperation:
        if (!encrypted) return;
        await _handleFileOperation(msg);

      case NexusMessage.fileOperationAck:
        if (!encrypted) return;
        await _handleFileOperationAck(msg);

      case NexusMessage.fileError:
        if (!encrypted) return;
        await _handleFileError(msg);

      case NexusMessage.serialMsg:
        // Multi-hop: a peer wants us to forward a payload to a node on our
        // cable. The node replies with `up`, relayed back to this peer.
        if (!encrypted) return;
        final target = msg.to;
        final data = msg.payload['data'];
        if (target == null || data is! Map<String, dynamic>) break;
        if (_serial?.byId(target) == null) break;
        _serialRequesters[target] = msg.from;
        await _serial!.sendMessage(target, data);

      case NexusMessage.serialUp:
        // A node on a peer's cable answered — remember the payload so the UI
        // can show it.
        if (!encrypted) return;
        final data = msg.payload['data'];
        if (data is Map<String, dynamic>) {
          lastSerialUp = {
            'from': msg.from,
            'name': msg.payload['name'] ?? msg.from,
            'data': data,
          };
          notifyListeners();
        }

      case NexusMessage.agentAction:
        // A paired device routed an approved action here. The request's own
        // approval value is ignored — this device re-gates before executing
        // and answers with agent.result. The gate is three facts decided here
        // and now: whether the frame proved itself ([agentFrameProven]), the
        // per-device permission the action needs, and what the user has said
        // this device accepts ([NexusStore.agentPolicy]). An action whose
        // permission is not granted is still shown as a request card — the
        // friendly permission card — and nothing runs until its owner taps
        // Allow.
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        final raw = msg.payload['request'];
        if (raw is! Map<String, dynamic>) break;
        try {
          final request = AgentRequest.fromJson(raw);
          if (request.requestId.trim().isEmpty) break;
          if (!_claimPeerActionId(msg.from, request.requestId)) {
            debugPrint(
              'NEXUS mesh: duplicate peer action ${request.action} from '
              '${msg.from} ignored',
            );
            await sendAgentResult(
              msg.from,
              request.requestId,
              const AgentDispatchResult(
                status: AgentResultStatus.denied,
                message: 'This request was already handled.',
              ),
            );
            break;
          }
          final NexusPermission required = permissionForAction(request.action);
          final IncomingAgentAction incoming = IncomingAgentAction(
            (String requestId, AgentDispatchResult result) =>
                sendAgentResult(msg.from, requestId, result),
            from: msg.from,
            request: request,
            trusted: agentFrameProven(msg.from, encrypted: encrypted),
            policy: store.agentPolicy(request.action),
            requiredPermission: required,
            permissionGranted: deviceAllowsPermission(msg.from, required),
          );
          if (_incomingActions.length >= 16) {
            debugPrint(
              'NEXUS mesh: peer action queue full, refused ${request.action}'
              ' from ${msg.from}',
            );
            break;
          }
          _incomingActions.add(incoming);
          if (_incomingActions.length == 1) {
            lastIncomingAgentRequest = {'from': msg.from, 'request': request};
          }
          // One line the hardware can show: a request that reaches this device
          // but never becomes a card is otherwise invisible, because every
          // refusal downstream answers the sender instead of logging here.
          debugPrint(
            'NEXUS mesh: peer action ${request.action} from ${msg.from} '
            '(${incoming.policy.name}, '
            '${incoming.trusted ? 'proven' : 'unproven'}, '
            '${required.name} '
            '${incoming.permissionGranted ? 'granted' : 'not granted'})',
          );
          notifyListeners();
        } catch (error) {
          // Malformed request — drop it; never execute garbage.
          debugPrint(
            'NEXUS mesh: unreadable peer action from ${msg.from} (${error.runtimeType})',
          );
        }

      case NexusMessage.permissionRequest:
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        await _handlePermissionRequest(msg);

      case NexusMessage.permissionAnswer:
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        await _handlePermissionAnswer(msg);

      case NexusMessage.permissionState:
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        await _handlePermissionState(msg);
      case NexusMessage.scopeState:
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        await _handleScopeState(msg);
      case NexusMessage.deviceRename:
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        await _handleDeviceRename(msg);

      case NexusMessage.chatSync:
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        await _handleChatSync(msg);

      case NexusMessage.proactiveState:
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        await _handleProactiveState(msg);

      case NexusMessage.agentResult:
        // The remote device answered our action — complete the pending
        // future so the sender's UI can show the outcome.
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        final requestId = msg.payload['requestId']?.toString();
        if (requestId == null) break;
        final status = AgentResultStatus.values.firstWhere(
          (s) => s.name == msg.payload['status'],
          orElse: () => AgentResultStatus.unavailable,
        );
        final text = msg.payload['text']?.toString();
        final result = AgentDispatchResult(
          status: status,
          message: msg.payload['message']?.toString() ?? '',
          dispatch: text != null && text.isNotEmpty ? AgentMessage(text) : null,
          permission: msg.payload['permission']?.toString(),
        );
        if (_pendingAgentPeers[requestId] != msg.from) break;
        final pending = _pendingAgentResults.remove(requestId);
        _pendingAgentPeers.remove(requestId);
        if (pending != null && !pending.isCompleted) pending.complete(result);
        notifyListeners();

      case NexusMessage.brainAsk:
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        // A peer delegated a conversation question to this device's brain.
        // Sharing this device's AI model is its own permission: without it the
        // asker gets the not-allowed sentence and this device's owner sees a
        // request card they can Allow or decline. A device without a brain (or
        // without the permission) refuses honestly and quickly, so the asker
        // never waits out the timeout.
        if (!encrypted) return;
        final brainRequestId = msg.payload['requestId']?.toString().trim();
        if (brainRequestId == null ||
            brainRequestId.isEmpty ||
            brainRequestId.length > 128) {
          break;
        }
        final Object? rawSystem = msg.payload['system'];
        if (rawSystem is! String ||
            rawSystem.isEmpty ||
            rawSystem.length > 8192) {
          await sendBrainAnswer(msg.from, brainRequestId, (
            text: null,
            reachable: false,
          ));
          break;
        }
        final String system = rawSystem;
        final bool allowed =
            deviceAllowsPermission(msg.from, NexusPermission.shareAiModel) ||
            deviceAllowsPermission(msg.from, NexusPermission.answerHere);
        debugPrint(
          'NEXUS brain: ask from ${msg.from} allowed=$allowed '
          'request=$brainRequestId',
        );
        if (!allowed) {
          await _queuePermissionRequest(
            msg.from,
            NexusPermission.shareAiModel,
            reason: 'to ask this device\'s AI model a question',
          );
          await sendBrainAnswer(msg.from, brainRequestId, (
            text: scopeRefusalFor(
              NexusPermission.shareAiModel,
              msg.from,
            ),
            reachable: true,
          ));
          break;
        }
        final responder = brain;
        if (responder == null) {
          await sendBrainAnswer(msg.from, brainRequestId, (
            text: null,
            reachable: false,
          ));
          break;
        }
        final Object? rawHistory = msg.payload['history'];
        final List<ChatTurn> history = <ChatTurn>[];
        int historyChars = 0;
        bool historyOk = rawHistory == null || rawHistory is List;
        if (rawHistory is List) {
          if (rawHistory.length > 32) historyOk = false;
          for (final Object? raw in rawHistory) {
            if (!historyOk) break;
            if (raw is! Map) {
              historyOk = false;
              break;
            }
            final Object? role = raw['role'];
            final Object? content = raw['content'];
            if (role is! String ||
                (role != 'user' && role != 'assistant') ||
                content is! String ||
                content.length > 8192) {
              historyOk = false;
              break;
            }
            historyChars += content.length;
            if (historyChars > 32768) {
              historyOk = false;
              break;
            }
            history.add((role: role, content: content));
          }
        }
        if (!historyOk ||
            (_brainInFlight[msg.from] ?? 0) >= 1 ||
            _brainInFlightTotal >= 2) {
          await sendBrainAnswer(msg.from, brainRequestId, (
            text: null,
            reachable: false,
          ));
          break;
        }
        _brainInFlight[msg.from] = (_brainInFlight[msg.from] ?? 0) + 1;
        _brainInFlightTotal++;
        BrainReply reply;
        final Stopwatch brainClock = Stopwatch()..start();
        try {
          // A generous output budget: thinking models such as Qwen3 can spend
          // the whole default 300 tokens on hidden reasoning and return no
          // text. The timeout guarantees the slot comes back even if the
          // model never answers.
          reply = await responder
              .reply(system: system, history: history, maxTokens: 1024)
              .timeout(brainAskTimeout);
        } on TimeoutException {
          debugPrint('NEXUS brain: reply timed out');
          reply = (text: null, reachable: false);
        } catch (error) {
          debugPrint('NEXUS brain: reply failed (${error.runtimeType})');
          reply = (text: null, reachable: false);
        } finally {
          final int left = (_brainInFlight[msg.from] ?? 1) - 1;
          if (left <= 0) {
            _brainInFlight.remove(msg.from);
          } else {
            _brainInFlight[msg.from] = left;
          }
          _brainInFlightTotal = _brainInFlightTotal > 0
              ? _brainInFlightTotal - 1
              : 0;
        }
        debugPrint(
          'NEXUS brain: reply in ${brainClock.elapsedMilliseconds}ms '
          'text=${reply.text?.length ?? 0} reachable=${reply.reachable}',
        );
        final bool answerSent = await sendBrainAnswer(
          msg.from,
          brainRequestId,
          reply,
        );
        if (!answerSent) {
          debugPrint('NEXUS brain: answer send failed to ${msg.from}');
        }

      case NexusMessage.brainAnswer:
        // The peer's brain answered our delegated question.
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        final brainAnswerId = msg.payload['requestId']?.toString();
        if (brainAnswerId == null) break;
        if (_pendingBrainPeers[brainAnswerId] != msg.from) break;
        final answerText = msg.payload['text']?.toString();
        final reachable = msg.payload['reachable'] == true;
        final brainPending = _pendingBrainResults.remove(brainAnswerId);
        _pendingBrainPeers.remove(brainAnswerId);
        if (brainPending != null && !brainPending.isCompleted) {
          brainPending.complete(
            answerText == null || answerText.isEmpty
                ? (text: null, reachable: reachable)
                : (text: answerText, reachable: reachable),
          );
        }

      case NexusMessage.agentLearned:
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        await _handleSyncedLearned(msg);
      case NexusMessage.agentFact:
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        await _handleSyncedFact(msg);
      case NexusMessage.agentReminder:
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        await _handleSyncedReminder(msg);
      case NexusMessage.agentDefault:
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        await _handleSyncedDefault(msg);
      case NexusMessage.agentProfile:
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        await _handleSyncedProfile(msg);
      case NexusMessage.agentRoutine:
        if (!encrypted || !_isAcceptedSensitiveFrame(msg)) return;
        await _handleSyncedRoutine(msg);
    }
  }
}
