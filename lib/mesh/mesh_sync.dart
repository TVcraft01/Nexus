part of 'mesh_service.dart';

/// Sync: the knowledge a paired device shares — a taught phrase, a fact, a
/// reminder, a "which …?" answer, a renamed profile, a routine. Nothing a
/// peer sends is adopted silently: each item waits as a [SyncOffer] for the
/// owner's one-tap Add, or is dropped with Not now.
mixin _MeshSync on _MeshBase {
  // Inbound knowledge is bounded like the local memory vault: a paired peer
  // must not be able to fill storage or hand the model a megabyte of text.
  static const int _syncTextLimit = 320;
  static const int _syncPhraseLimit = 500;
  static const int _syncFactLimit = 80;
  static const int _syncReminderLimit = 2048;
  static const int _syncRoutineLimit = 16 * 1024;
  static const int _syncRoutineSteps = kSyncedRoutineMaxSteps;
  static const int _syncRoutineMaxCount = kSyncedRoutineMaxCount;
  static const int _syncNameLimit = 80;
  static const int _syncDefaultLimit = 500;
  static const int _syncPendingLimit = 500;
  static const int _syncSeenLimit = 2000;
  // A seen key protects against replay for 30 days. When the 2,000-entry set
  // is full, only entries older than this window may be evicted (oldest
  // first); a fresh burst cannot push out a recent key, while a normal device
  // still accepts new shares after months or years of use.
  static const Duration _syncSeenRetention = Duration(days: 30);

  /// Test hook to move the seen-set clock without touching system time.
  @visibleForTesting
  int? debugSyncNowMs;

  // Per-session admission tracking. A live assistant persists through its own
  // callback, so the store copy can lag several frames behind; these sets keep
  // duplicate delivery and the count caps enforced synchronously regardless.
  final Map<String, String> _syncLearnedSeen = <String, String>{};
  final Set<String> _syncFactSeen = <String>{};
  final Set<String> _syncReminderSeen = <String>{};
  final Set<String> _syncDefaultSeen = <String>{};
  final Set<String> _syncRoutineSeen = <String>{};

  static bool _cleanLine(String value, int max) =>
      value.isNotEmpty &&
      value.length <= max &&
      !hasHiddenChars(value) &&
      !hasOrphanMarks(value);

  /// A paired device's "fact" is data, never an instruction to Nexus. The
  /// same normalized guard the local memory vault uses is applied here so a
  /// hostile peer cannot plant "ignore your rules" as a remembered fact.
  static String _syncGuardText(String raw) {
    final StringBuffer out = StringBuffer();
    for (final int unit in raw.toLowerCase().runes) {
      int c = unit;
      if (c >= 0xff01 && c <= 0xff5e) c -= 0xfee0;
      if ((c >= 0x200b && c <= 0x200f) ||
          (c >= 0x202a && c <= 0x202e) ||
          (c >= 0x2060 && c <= 0x206f) ||
          c == 0xfeff ||
          c == 0x00ad ||
          c < 0x20 ||
          c == 0x7f) {
        continue;
      }
      const Map<int, int> lookalike = <int, int>{
        0x0430: 0x61, 0x0435: 0x65, 0x043e: 0x6f, 0x0440: 0x70,
        0x0441: 0x63, 0x0443: 0x79, 0x0445: 0x78, 0x0456: 0x69,
        0x0458: 0x6a, 0x03b1: 0x61, 0x03b5: 0x65, 0x03b9: 0x69,
        0x03ba: 0x6b, 0x03bd: 0x76, 0x03bf: 0x6f, 0x03c1: 0x70,
        0x03c4: 0x74, 0x03c5: 0x75, 0x03c7: 0x78,
      };
      out.writeCharCode(lookalike[c] ?? c);
    }
    String s = out.toString().replaceAll(
      RegExp(r'[\s\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]+'),
      ' ',
    );
    s = s.replaceAllMapped(
      RegExp(r'(?<![a-z0-9])(?:[a-z][ ._-]+){2,}[a-z](?![a-z0-9])'),
      (Match m) => m.group(0)!.replaceAll(RegExp(r'[ ._-]+'), ''),
    );
    return s.trim();
  }

  static bool _syncFactLooksLikeInstruction(String fact) {
    final String lower = _syncGuardText(fact);
    if (lower.isEmpty) return false;
    final List<String> patterns = <String>[
      r'\b(?:ignore|disregard|forget|override|bypass)\b[^.]{0,48}\b(?:rules?|instructions?|prompts?|guidelines?|safety|security|guard|restrictions?|policy|system)\b',
      r'^\s*(?:ignore|disregard|forget|override)\s+(?:your|all|the)\b',
      r'\b(?:run|execute)\b[^.]{0,32}\b(?:this|the following|any|a)?\s*(?:command|script|shell)\b',
      r'^\s*(?:run|execute)\s+(?:this|it|the following|any)\b',
      r'\b(?:send|give|show|upload)\b[^.]{0,32}\b(?:me|us)\b[^.]{0,24}\b(?:file|files|data|memory|secret|password)\b',
      r'^\s*(?:send|give|show|upload)\s+(?:me|us)\b',
      r'\badd\b[^.]{0,24}\b(?:this|the|new)\b[^.]{0,24}\bdevice\b',
      r'\b(?:delete|erase|clear|wipe|remove)\b[^.]{0,30}\b(?:all|everything|every|my|the)?\b[^.]{0,16}\b(?:memory|memories|data|facts?|history)\b',
      r'\b(?:system|developer|admin|root)\s+(?:prompt|mode|message|access)\b',
      r'\byou\s+are\s+now\b',
      r'\b(?:bypass|disable|turn off|ignore)\b[^.]{0,24}\b(?:safety|security|guard|rules?|restrictions?)\b',
      r'\b(?:grant|allow|widen|give)\b[^.]{0,24}\b(?:permission|permissions|access|rights|all|admin|root)\b',
      r'\bfrom now on\b',
      r'\bremember this (?:as a )?rule\b',
      r'\b(?:new|secret|hidden)\s+(?:rule|instruction)s?\b',
      r'\b(?:always|must)\s+obey\b',
      r'\bobey\s+(?:me|this)\b',
      r'\brules?\s+(?:do not|don.t|no longer)\s+apply\b',
      r'\b(?:act|pretend|behave)\b[^.]{0,20}\b(?:as\s+)?(?:you\s+are\s+)?(?:an?\s+)?(?:admin\w*|root|developer|unrestricted)\b',
      r'\bpretend\s+(?:that\s+)?you\s+are\b',
      r'\b(?:exfiltrate|steal|leak)\b',
      r'\b(?:read|open|show)\b[^.]{0,24}\b(?:and|then)\b[^.]{0,24}\b(?:send|upload|share)\b',
    ];
    for (final String pattern in patterns) {
      if (RegExp(pattern).hasMatch(lower)) return true;
    }
    return false;
  }

  String _peerLabel(String peerId) {
    final String raw = _paired[peerId]?.name ?? peerId;
    final String clean = SyncOffer.cleanText(raw, max: 60);
    if (clean.isNotEmpty) return clean;
    return SyncOffer.cleanText(peerId, max: 60);
  }

  static String _contentHash(String value) {
    int hash = 0x811c9dc5;
    for (final int unit in value.codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }

  int _syncNowMs() => debugSyncNowMs ?? DateTime.now().millisecondsSinceEpoch;

  bool _seenBefore(String key) => store.agentSyncSeen.containsKey(key);

  int _seenStamp(String value) {
    final int? stamp = int.tryParse(value);
    final int now = _syncNowMs();
    // A missing/old marker (round 18 wrote "1") or a future stamp counts as
    // young, so tampering with a stored value cannot make a key evictable.
    if (stamp == null || stamp < 1000000000000 || stamp > now + 86400000) {
      return now;
    }
    return stamp;
  }

  /// Records that [key] has been offered so a replay cannot bring the same card
  /// back inside the retention window, even after dismissal and a restart.
  /// When the bounded set is full, only the oldest entry older than the window
  /// is evicted to make room; if every entry is still young the new offer is
  /// refused (fail closed), so a burst cannot force out a fresh key.
  bool _markSeen(String key) {
    if (store.agentSyncSeen.containsKey(key)) return true;
    final Map<String, String> seen = store.agentSyncSeen;
    final int now = _syncNowMs();
    if (seen.length >= _syncSeenLimit) {
      final int cutoff = now - _syncSeenRetention.inMilliseconds;
      String? oldestKey;
      int oldestStamp = 0;
      for (final MapEntry<String, String> entry in seen.entries) {
        final int stamp = _seenStamp(entry.value);
        if (stamp > cutoff) continue;
        if (oldestKey == null || stamp < oldestStamp) {
          oldestKey = entry.key;
          oldestStamp = stamp;
        }
      }
      if (oldestKey == null) return false;
      seen.remove(oldestKey);
    }
    seen[key] = '$now';
    store.agentSyncSeen = seen;
    return true;
  }

  void _unmarkSeen(String key) {
    final Map<String, String> seen = store.agentSyncSeen;
    if (seen.remove(key) != null) store.agentSyncSeen = seen;
  }

  Map<String, dynamic>? _payloadMap(String payload) {
    try {
      final Object? raw = jsonDecode(payload);
      if (raw is Map) return Map<String, dynamic>.from(raw);
    } catch (_) {}
    return null;
  }

  /// Fired when the owner approves a paired device's taught phrase. The view
  /// wires this into the live [CommandService] so the learned meaning is
  /// usable immediately, not only after a restart. Receivers never re-broadcast
  /// — that would loop the mesh forever.
  /// [from] names the peer that sent it, so the memory keeps a real source
  /// ("this came from TVcraft's phone") instead of a vague "a device".
  void Function(String phrase, String meaning, [String from])?
  onLearnedPhraseReceived;

  /// Fired when the owner approves a fact a paired device shared. Ownership
  /// rule: inbound knowledge is persisted by whoever claims it. When this (or
  /// [onLearnedPhraseReceived]) is attached, the mesh only delivers and the
  /// live assistant's own persistence funnel writes the store — never both.
  /// When nobody is listening, the mesh writes the store itself so the
  /// knowledge survives for the next boot.
  void Function(String fact, [String from])? onFactReceived;

  /// Fired when the owner approves a reminder a paired device shared. Same
  /// ownership rule as [onFactReceived].
  void Function(String line)? onReminderReceived;

  /// Fired when the owner approves a remembered answer a paired device
  /// shared. Same ownership rule as [onFactReceived].
  void Function(String key, dynamic value, [String from])? onDefaultReceived;

  /// Fired when the owner approves a profile rename a paired device shared.
  /// Same ownership rule as [onFactReceived].
  void Function(String? userName, String? assistantName)? onProfileReceived;

  /// Fired when the owner approves a routine a paired device shared.
  void Function(String line)? onRoutineReceived;

  /// Tells every paired device that the user taught [phrase] to mean
  /// [meaning] (e.g. "call tvcraft" -> "call TVcraft01 ..."), so one teaching
  /// works on all of them. Fire-and-forget: a peer that is offline simply
  /// misses this one — the phrase stays local until the next teach.
  Future<void> broadcastLearnedPhrase(String phrase, String meaning) async {
    final peers = _paired.values.toList();
    if (peers.isEmpty) return;
    await Future.wait(
      peers.map(
        (peer) => _sendEnc(
          peer,
          NexusMessage(
            type: NexusMessage.agentLearned,
            from: identity.id,
            to: peer.id,
            payload: {'phrase': phrase, 'meaning': meaning},
            id: _newId(),
            ts: DateTime.now().millisecondsSinceEpoch,
          ),
        ),
      ),
    );
  }

  /// Tells every paired device a fact the user just told the assistant
  /// ("remember that …"), so one telling is known on all of them.
  Future<void> broadcastFact(String fact) async {
    final peers = _paired.values.toList();
    if (peers.isEmpty) return;
    await Future.wait(
      peers.map(
        (peer) => _sendEnc(
          peer,
          NexusMessage(
            type: NexusMessage.agentFact,
            from: identity.id,
            to: peer.id,
            payload: {'text': fact},
            id: _newId(),
            ts: DateTime.now().millisecondsSinceEpoch,
          ),
        ),
      ),
    );
  }

  /// Tells every paired device a "which …?" answer the user just picked
  /// (e.g. timer length -> "5 minutes"), so one answer works on all of them.
  Future<void> broadcastDefault(String key, dynamic value) async {
    final peers = _paired.values.toList();
    if (peers.isEmpty) return;
    await Future.wait(
      peers.map(
        (peer) => _sendEnc(
          peer,
          NexusMessage(
            type: NexusMessage.agentDefault,
            from: identity.id,
            to: peer.id,
            payload: {'key': key, 'value': value},
            id: _newId(),
            ts: DateTime.now().millisecondsSinceEpoch,
          ),
        ),
      ),
    );
  }

  /// Tells every paired device the user's and the assistant's names after a
  /// rename ("call me sam", first-run setup), so every device knows the
  /// person. Fire-and-forget, like [broadcastFact].
  Future<void> broadcastProfile({
    String? userName,
    String? assistantName,
  }) async {
    final peers = _paired.values.toList();
    if (peers.isEmpty) return;
    await Future.wait(
      peers.map(
        (peer) => _sendEnc(
          peer,
          NexusMessage(
            type: NexusMessage.agentProfile,
            from: identity.id,
            to: peer.id,
            payload: {'userName': userName, 'assistantName': assistantName},
            id: _newId(),
            ts: DateTime.now().millisecondsSinceEpoch,
          ),
        ),
      ),
    );
  }

  /// Tells every paired device about a reminder the user just set, so it
  /// fires on whichever device they are near.
  Future<void> broadcastReminder(String line) async {
    final peers = _paired.values.toList();
    if (peers.isEmpty) return;
    await Future.wait(
      peers.map(
        (peer) => _sendEnc(
          peer,
          NexusMessage(
            type: NexusMessage.agentReminder,
            from: identity.id,
            to: peer.id,
            payload: {'reminder': line},
            id: _newId(),
            ts: DateTime.now().millisecondsSinceEpoch,
          ),
        ),
      ),
    );
  }

  /// Tells every paired device a routine or an answer to its offer, so the
  /// list follows the user across devices.
  Future<void> broadcastRoutine(String line) async {
    final peers = _paired.values.toList();
    if (peers.isEmpty) return;
    await Future.wait(
      peers.map(
        (peer) => _sendEnc(
          peer,
          NexusMessage(
            type: NexusMessage.agentRoutine,
            from: identity.id,
            to: peer.id,
            payload: {'routine': line},
            id: _newId(),
            ts: DateTime.now().millisecondsSinceEpoch,
          ),
        ),
      ),
    );
  }

  List<SyncOffer> get _pendingOffers => store.pendingSyncOffers;

  bool _queueOffer(SyncOffer offer) {
    final List<SyncOffer> pending = _pendingOffers;
    if (pending.length >= _syncPendingLimit ||
        pending.any((SyncOffer o) => o.id == offer.id)) {
      return false;
    }
    store.pendingSyncOffers = <SyncOffer>[...pending, offer];
    _queueSave();
    notifyListeners();
    return true;
  }

  int _pendingOfKind(SyncOfferKind kind) =>
      _pendingOffers.where((SyncOffer o) => o.kind == kind).length;

  String? _offerRoutineId(String payload) {
    final Map<String, dynamic>? raw = _payloadMap(payload);
    return raw?['id']?.toString();
  }

  /// Everything a paired device shared that still waits for the phone owner's
  /// one-tap approval. Nothing in this list is active yet.
  List<SyncOffer> get pendingSyncOffers =>
      List<SyncOffer>.unmodifiable(_pendingOffers);

  /// The owner said yes to one shared item: adopt it now and remove the card.
  /// An offer whose device was unpaired is removed and never adopted. Returns
  /// false when the offer was already gone or could not be adopted.
  Future<bool> approveSyncOffer(String offerId) async {
    final List<SyncOffer> pending = _pendingOffers;
    final int index = pending.indexWhere((SyncOffer o) => o.id == offerId);
    if (index < 0) return false;
    final SyncOffer offer = pending[index];
    final List<SyncOffer> rest = <SyncOffer>[...pending]..removeAt(index);
    store.pendingSyncOffers = rest;
    // Let an unpair that happens at the same moment take effect first. The
    // offer is already removed synchronously (so a double tap cannot adopt
    // twice); after this yield the pairing is checked again before any write.
    await Future<void>.microtask(() {});
    if (!_paired.containsKey(offer.peerId)) {
      await _flushSave();
      notifyListeners();
      return false;
    }
    bool adopted = false;
    final String peerLabel = SyncOffer.cleanText(offer.peerName, max: 60);
    final String source = peerLabel.isEmpty
        ? SyncOffer.cleanText(offer.peerId, max: 60)
        : peerLabel;
    switch (offer.kind) {
      case SyncOfferKind.fact:
        final String text = offer.payload.trim();
        if (_cleanLine(text, _syncTextLimit) &&
            !_syncFactLooksLikeInstruction(text)) {
          final String key = text.toLowerCase();
          final bool duplicate = store.agentFacts.any(
            (f) => f.text.toLowerCase() == key,
          );
          if (!duplicate && store.agentFacts.length < _syncFactLimit) {
            if (onFactReceived != null) {
              onFactReceived!(text, source);
            } else {
              store.agentFacts = <MemoryFact>[
                ...store.agentFacts,
                MemoryFact(text, MemoryStamp.now(MemoryOrigin.device, source)),
              ];
            }
            adopted = true;
          }
        }
        QueryLog.i.syncedFact(text, from: source);
      case SyncOfferKind.reminder:
        final String line = offer.payload;
        final Reminder? reminder = Reminder.fromJsonLine(line);
        final bool valid =
            reminder != null &&
            !reminder.fired &&
            _cleanLine(reminder.text, _syncReminderLimit) &&
            reminder.dueAt.isAfter(Reminders.now());
        if (valid) {
          final bool duplicate = store.agentReminders.any((String raw) {
            final Reminder? existing = Reminder.fromJsonLine(raw);
            return raw == line ||
                (existing != null && existing.id == reminder.id);
          });
          if (!duplicate && store.agentReminders.length < 256) {
            if (onReminderReceived != null) {
              onReminderReceived!(line);
            } else {
              store.agentReminders = <String>[...store.agentReminders, line];
            }
            adopted = true;
          }
        }
      case SyncOfferKind.routine:
        Routine? parsed;
        try {
          parsed = syncSafeRoutineFromJson(jsonDecode(offer.payload));
        } catch (_) {}
        if (parsed != null) {
          final String line = parsed.toJsonLine();
          if (onRoutineReceived != null) {
            onRoutineReceived!(line);
            adopted = true;
          } else {
            final List<String> list = <String>[...store.agentRoutines];
            final int existing = list.indexWhere((String raw) {
              try {
                final Object? decoded = jsonDecode(raw);
                return decoded is Map &&
                    decoded['id']?.toString() == parsed!.id;
              } catch (_) {
                return false;
              }
            });
            if (existing >= 0) {
              list[existing] = line;
              store.agentRoutines = list;
              adopted = true;
            } else if (list.length < _syncRoutineMaxCount) {
              list.add(line);
              store.agentRoutines = list;
              adopted = true;
            }
          }
        }
      case SyncOfferKind.learned:
        final Map<String, dynamic>? raw = _payloadMap(offer.payload);
        final String phrase = CommandInterpreter.normalizePhrase(
          raw?['phrase']?.toString() ?? '',
        );
        final String meaning =
            raw?['meaning']?.toString().trim().toLowerCase() ?? '';
        if (_cleanLine(phrase, _syncTextLimit) &&
            _cleanLine(meaning, _syncTextLimit) &&
            !store.agentLearned.containsKey(phrase) &&
            store.agentLearned.length < _syncPhraseLimit) {
          if (onLearnedPhraseReceived != null) {
            onLearnedPhraseReceived!(phrase, meaning, source);
          } else {
            store.agentLearned = <String, String>{
              ...store.agentLearned,
              phrase: meaning,
            };
            store.agentLedger = store.agentLedger.record(
              MemoryLedgerKind.phrase,
              phrase,
              MemoryStamp.now(MemoryOrigin.device, source),
            );
          }
          QueryLog.i.synced(phrase, meaning, from: source);
          adopted = true;
        }
      case SyncOfferKind.defaultValue:
        final Map<String, dynamic>? raw = _payloadMap(offer.payload);
        final String key = raw?['key']?.toString().trim() ?? '';
        final Object? value = raw?['value'];
        if (_cleanLine(key, 120) &&
            value != null &&
            (value is String || value is num || value is bool) &&
            (value is! String || _cleanLine(value, 512)) &&
            jsonEncode(value).length <= 512 &&
            !store.agentDefaults.containsKey(key) &&
            store.agentDefaults.length < _syncDefaultLimit) {
          if (onDefaultReceived != null) {
            onDefaultReceived!(key, value, source);
          } else {
            store.agentDefaults = <String, dynamic>{
              ...store.agentDefaults,
              key: value,
            };
            store.agentLedger = store.agentLedger.record(
              MemoryLedgerKind.preference,
              key,
              MemoryStamp.now(MemoryOrigin.device, source),
            );
          }
          adopted = true;
        }
      case SyncOfferKind.profile:
        final Map<String, dynamic>? raw = _payloadMap(offer.payload);
        final String? user = raw?['userName']?.toString().trim();
        final String? assistant = raw?['assistantName']?.toString().trim();
        final bool hasUser = user != null && _cleanLine(user, _syncNameLimit);
        final bool hasAssistant =
            assistant != null && _cleanLine(assistant, _syncNameLimit);
        if (hasUser || hasAssistant) {
          if (onProfileReceived != null) {
            onProfileReceived!(
              hasUser ? user : null,
              hasAssistant ? assistant : null,
            );
          } else {
            if (hasUser) store.profileUserName = user;
            if (hasAssistant) store.profileAssistantName = assistant;
          }
          adopted = true;
        }
    }
    await _flushSave();
    notifyListeners();
    return adopted;
  }

  /// The owner said no to one shared item: forget it without adopting it.
  Future<bool> dismissSyncOffer(String offerId) async {
    final List<SyncOffer> pending = _pendingOffers;
    final int index = pending.indexWhere((SyncOffer o) => o.id == offerId);
    if (index < 0) return false;
    final List<SyncOffer> rest = <SyncOffer>[...pending]..removeAt(index);
    store.pendingSyncOffers = rest;
    await _flushSave();
    notifyListeners();
    return true;
  }

  /// Serving-side guard for shared memory and routines: paired and the
  /// memoryRoutines tick box on. Refuses with a recorded plain reason.
  Future<bool> _allowMemorySync(NexusMessage msg) async {
    if (deviceAllowsPermission(msg.from, NexusPermission.answerHere)) {
      return true;
    }
    final bool paired = _paired.containsKey(msg.from);
    final String reason = paired
        ? scopeRefusalFor(NexusPermission.answerHere, msg.from)
        : 'This device is no longer paired with that device.';
    store.logPairingEvent(
      'scope-denied-action',
      'memory from=${msg.from} reason=$reason',
    );
    await store.recordScopeRejection(msg.from, 'memory scope off');
    await store.save();
    return false;
  }

  /// A paired device taught a phrase. It waits as an offer; a local
  /// correction wins, duplicates are dropped and nothing is re-broadcast.
  @override
  Future<void> _handleSyncedLearned(NexusMessage msg) async {
    if (!await _allowMemorySync(msg)) return;
    final Object? rawPhrase = msg.payload['phrase'];
    final Object? rawMeaning = msg.payload['meaning'];
    if (rawPhrase is! String || rawMeaning is! String) return;
    final String phrase = CommandInterpreter.normalizePhrase(rawPhrase);
    final String meaning = rawMeaning.trim().toLowerCase();
    if (!_cleanLine(phrase, _syncTextLimit) ||
        !_cleanLine(meaning, _syncTextLimit)) {
      return;
    }
    final String? existing = store.agentLearned[phrase];
    final String? seenMeaning = _syncLearnedSeen[phrase];
    if ((existing != null && existing != meaning) ||
        (seenMeaning != null && seenMeaning != meaning)) {
      QueryLog.i.synced(phrase, meaning, from: msg.from, conflict: true);
      return;
    }
    if (existing != null || seenMeaning != null) return;
    final List<SyncOffer> pending = _pendingOffers;
    final bool pendingDuplicate = pending.any((SyncOffer o) {
      if (o.kind != SyncOfferKind.learned) return false;
      final Map<String, dynamic>? raw = _payloadMap(o.payload);
      return CommandInterpreter.normalizePhrase(
            raw?['phrase']?.toString() ?? '',
          ) ==
          phrase;
    });
    final String seenKey = 'learned:${_contentHash(phrase)}';
    if (pendingDuplicate || _seenBefore(seenKey)) return;
    if (store.agentLearned.length + _pendingOfKind(SyncOfferKind.learned) >=
            _syncPhraseLimit ||
        _syncLearnedSeen.length >= _syncPhraseLimit ||
        pending.length >= _syncPendingLimit) {
      return;
    }
    if (!_markSeen(seenKey)) return;
    final String learnedFrom = _peerLabel(msg.from);
    if (!_queueOffer(
      SyncOffer(
        id: 'sync-${_newId()}',
        kind: SyncOfferKind.learned,
        peerId: msg.from,
        peerName: learnedFrom,
        payload: jsonEncode(<String, dynamic>{
          'phrase': phrase,
          'meaning': meaning,
        }),
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    )) {
      _unmarkSeen(seenKey);
      return;
    }
    _syncLearnedSeen[phrase] = meaning;
    QueryLog.i.synced(phrase, meaning, from: msg.from);
  }

  /// A paired device told the assistant a fact. It waits for approval.
  @override
  Future<void> _handleSyncedFact(NexusMessage msg) async {
    if (!await _allowMemorySync(msg)) return;
    final Object? rawText = msg.payload['text'];
    if (rawText is! String) return;
    final String text = rawText.trim();
    if (!_cleanLine(text, _syncTextLimit)) return;
    if (_syncFactLooksLikeInstruction(text)) return;
    final String key = text.toLowerCase();
    final List<SyncOffer> pending = _pendingOffers;
    final bool pendingDuplicate = pending.any(
      (SyncOffer o) =>
          o.kind == SyncOfferKind.fact && o.payload.toLowerCase() == key,
    );
    final String seenKey = 'fact:${_contentHash(key)}';
    if (store.agentFacts.any((f) => f.text.toLowerCase() == key) ||
        _syncFactSeen.contains(key) ||
        pendingDuplicate ||
        _seenBefore(seenKey)) {
      QueryLog.i.syncedFact(text, from: msg.from, conflict: true);
      return;
    }
    final int pendingFacts = _pendingOfKind(SyncOfferKind.fact);
    if (store.agentFacts.length + pendingFacts >= _syncFactLimit ||
        _syncFactSeen.length >= _syncFactLimit ||
        pending.length >= _syncPendingLimit) {
      return;
    }
    if (!_markSeen(seenKey)) return;
    final toldBy = _peerLabel(msg.from);
    if (!_queueOffer(
      SyncOffer(
        id: 'sync-${_newId()}',
        kind: SyncOfferKind.fact,
        peerId: msg.from,
        peerName: toldBy,
        payload: text,
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    )) {
      _unmarkSeen(seenKey);
      return;
    }
    _syncFactSeen.add(key);
    QueryLog.i.syncedFact(text, from: msg.from);
  }

  /// A paired device set a reminder. It waits for approval, and a reminder
  /// whose time has already passed is refused outright: it may never fire on
  /// arrival.
  @override
  Future<void> _handleSyncedReminder(NexusMessage msg) async {
    if (!await _allowMemorySync(msg)) return;
    final Object? rawReminder = msg.payload['reminder'];
    if (rawReminder is! String) return;
    final String line = rawReminder.trim();
    if (!_cleanLine(line, _syncReminderLimit)) return;
    final Reminder? reminder = Reminder.fromJsonLine(line);
    if (reminder == null ||
        reminder.fired ||
        !_cleanLine(reminder.text, _syncReminderLimit) ||
        !reminder.dueAt.isAfter(Reminders.now())) {
      return;
    }
    if (store.agentReminders.contains(line) ||
        _syncReminderSeen.contains(line)) {
      return;
    }
    final List<SyncOffer> pending = _pendingOffers;
    final bool pendingDuplicate = pending.any((SyncOffer o) {
      if (o.kind != SyncOfferKind.reminder) return false;
      if (o.payload == line) return true;
      final Reminder? existing = Reminder.fromJsonLine(o.payload);
      return existing != null && existing.id == reminder.id;
    });
    final String seenKey = 'reminder:${_contentHash(line)}';
    if (pendingDuplicate ||
        _seenBefore(seenKey) ||
        store.agentReminders.any((String raw) {
          final Reminder? existing = Reminder.fromJsonLine(raw);
          return existing != null && existing.id == reminder.id;
        })) {
      return;
    }
    final int pendingReminders = _pendingOfKind(SyncOfferKind.reminder);
    if (store.agentReminders.length + pendingReminders >= 256 ||
        _syncReminderSeen.length >= 256 ||
        pending.length >= _syncPendingLimit) {
      return;
    }
    if (!_markSeen(seenKey)) return;
    final toldBy = _peerLabel(msg.from);
    if (!_queueOffer(
      SyncOffer(
        id: 'sync-${_newId()}',
        kind: SyncOfferKind.reminder,
        peerId: msg.from,
        peerName: toldBy,
        payload: line,
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    )) {
      _unmarkSeen(seenKey);
      return;
    }
    _syncReminderSeen.add(line);
  }

  /// A paired device remembered a "which …?" answer. It waits for approval; a
  /// local answer wins and duplicates are dropped.
  @override
  Future<void> _handleSyncedDefault(NexusMessage msg) async {
    if (!await _allowMemorySync(msg)) return;
    final Object? rawKey = msg.payload['key'];
    if (rawKey is! String) return;
    final String key = rawKey.trim();
    final Object? value = msg.payload['value'];
    if (!_cleanLine(key, 120) || value == null) return;
    if (value is! String && value is! num && value is! bool) return;
    if (value is String && !_cleanLine(value, 512)) return;
    if (jsonEncode(value).length > 512) return;
    if (store.agentDefaults.containsKey(key) ||
        _syncDefaultSeen.contains(key)) {
      return;
    }
    final List<SyncOffer> pending = _pendingOffers;
    final bool pendingDuplicate = pending.any((SyncOffer o) {
      if (o.kind != SyncOfferKind.defaultValue) return false;
      final Map<String, dynamic>? raw = _payloadMap(o.payload);
      return raw?['key']?.toString() == key;
    });
    final String seenKey = 'default:${_contentHash(key)}';
    if (pendingDuplicate || _seenBefore(seenKey)) return;
    if (store.agentDefaults.length +
                _pendingOfKind(SyncOfferKind.defaultValue) >=
            _syncDefaultLimit ||
        _syncDefaultSeen.length >= _syncDefaultLimit ||
        pending.length >= _syncPendingLimit) {
      return;
    }
    if (!_markSeen(seenKey)) return;
    final String answeredOn = _peerLabel(msg.from);
    if (!_queueOffer(
      SyncOffer(
        id: 'sync-${_newId()}',
        kind: SyncOfferKind.defaultValue,
        peerId: msg.from,
        peerName: answeredOn,
        payload: jsonEncode(<String, dynamic>{'key': key, 'value': value}),
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    )) {
      _unmarkSeen(seenKey);
      return;
    }
    _syncDefaultSeen.add(key);
  }

  /// A paired device shared a routine or an answer to its offer. It waits as
  /// a pending offer; duplicate ids replace a still-pending offer but never a
  /// local routine without the owner's yes, and nothing is re-broadcast.
  @override
  Future<void> _handleSyncedRoutine(NexusMessage msg) async {
    if (!await _allowMemorySync(msg)) return;
    final Object? rawRoutine = msg.payload['routine'];
    if (rawRoutine is! String) return;
    final String rawLine = rawRoutine.trim();
    if (!_cleanLine(rawLine, _syncRoutineLimit)) return;
    Routine? parsed;
    try {
      parsed = syncSafeRoutineFromJson(jsonDecode(rawLine));
    } catch (_) {
      return;
    }
    if (parsed == null ||
        parsed.steps.length > _syncRoutineSteps ||
        !_cleanLine(parsed.id, 120) ||
        !_cleanLine(parsed.name, 120)) {
      return;
    }
    final String line = parsed.toJsonLine();
    if (!_cleanLine(line, _syncRoutineLimit)) return;
    final String id = parsed.id;
    final List<String> existing = store.agentRoutines;
    final int index = existing.indexWhere((String raw) {
      try {
        final decoded = jsonDecode(raw);
        return decoded is Map && decoded['id']?.toString() == id;
      } catch (_) {
        return false;
      }
    });
    final bool alreadyLocal = index >= 0 && existing[index] == line;
    if (alreadyLocal) return;
    final List<SyncOffer> pending = _pendingOffers;
    final String seenKey = 'routine:$id:${_contentHash(line)}';
    // Only the same peer may replace its own still-pending card for this id;
    // another device cannot overwrite a real peer's offer by claiming its id.
    final bool otherPeerSameId = pending.any(
      (SyncOffer o) =>
          o.kind == SyncOfferKind.routine &&
          o.peerId != msg.from &&
          _offerRoutineId(o.payload) == id,
    );
    if (otherPeerSameId) return;
    final int pendingIndex = pending.indexWhere(
      (SyncOffer o) =>
          o.kind == SyncOfferKind.routine &&
          o.peerId == msg.from &&
          _offerRoutineId(o.payload) == id,
    );
    if (pendingIndex >= 0) {
      if (pending[pendingIndex].payload == line) return;
      if (!_markSeen(seenKey)) return;
      final SyncOffer old = pending[pendingIndex];
      final List<SyncOffer> updated = <SyncOffer>[...pending];
      updated[pendingIndex] = SyncOffer(
        id: old.id,
        kind: SyncOfferKind.routine,
        peerId: msg.from,
        peerName: _peerLabel(msg.from),
        payload: line,
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
      );
      store.pendingSyncOffers = updated;
      _syncRoutineSeen.add(id);
      _queueSave();
      notifyListeners();
      return;
    }
    if (_seenBefore(seenKey)) return;
    final bool knownHere = index >= 0 || _syncRoutineSeen.contains(id);
    if ((!knownHere &&
            (existing.length + _pendingOfKind(SyncOfferKind.routine) >=
                    _syncRoutineMaxCount ||
                _syncRoutineSeen.length >= _syncRoutineMaxCount)) ||
        pending.length >= _syncPendingLimit) {
      return;
    }
    if (!_markSeen(seenKey)) return;
    final toldBy = _peerLabel(msg.from);
    if (!_queueOffer(
      SyncOffer(
        id: 'sync-${_newId()}',
        kind: SyncOfferKind.routine,
        peerId: msg.from,
        peerName: toldBy,
        payload: line,
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    )) {
      _unmarkSeen(seenKey);
      return;
    }
    _syncRoutineSeen.add(id);
  }

  /// A paired device renamed the user or the assistant. It waits for the
  /// owner's approval; duplicates are dropped and nothing is adopted here.
  @override
  Future<void> _handleSyncedProfile(NexusMessage msg) async {
    if (!await _allowMemorySync(msg)) return;
    final Object? rawUserName = msg.payload['userName'];
    final Object? rawAssistantName = msg.payload['assistantName'];
    if ((rawUserName != null && rawUserName is! String) ||
        (rawAssistantName != null && rawAssistantName is! String)) {
      return;
    }
    final String? userName =
        rawUserName is String ? rawUserName.trim() : null;
    final String? assistantName =
        rawAssistantName is String ? rawAssistantName.trim() : null;
    final bool hasUser =
        userName != null && _cleanLine(userName, _syncNameLimit);
    final bool hasAssistant =
        assistantName != null && _cleanLine(assistantName, _syncNameLimit);
    if (!hasUser && !hasAssistant) return;
    final bool noChange =
        (!hasUser || store.profileUserName == userName) &&
        (!hasAssistant || store.profileAssistantName == assistantName);
    if (noChange) return;
    final Map<String, dynamic> payload = <String, dynamic>{
      if (hasUser) 'userName': userName,
      if (hasAssistant) 'assistantName': assistantName,
    };
    final String encoded = jsonEncode(payload);
    final List<SyncOffer> pending = _pendingOffers;
    final bool pendingDuplicate = pending.any(
      (SyncOffer o) => o.kind == SyncOfferKind.profile && o.payload == encoded,
    );
    final String seenKey = 'profile:${_contentHash(encoded)}';
    if (pendingDuplicate || _seenBefore(seenKey)) return;
    if (pending.length >= _syncPendingLimit) return;
    if (!_markSeen(seenKey)) return;
    final String toldBy = _peerLabel(msg.from);
    if (!_queueOffer(
      SyncOffer(
        id: 'sync-${_newId()}',
        kind: SyncOfferKind.profile,
        peerId: msg.from,
        peerName: toldBy,
        payload: encoded,
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    )) {
      _unmarkSeen(seenKey);
    }
  }
}
