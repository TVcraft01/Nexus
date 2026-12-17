import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path_provider/path_provider.dart';

import 'device_permissions.dart';
import 'identity.dart';
import 'memory.dart';

/// Which key proved a control request the file link accepted.
///
/// The three paths reach the same two endpoints with three different proofs and
/// three different lifetimes, so the meter counts them apart — a single total
/// could not say which one is safe to delete:
///
/// - [unsigned] — no signature at all, accepted only from a device this shell
///   already knows. The legacy path: it exists for builds that predate signing,
///   and it can be deleted the day none of them is still running.
/// - [token] — this device's own transfer token, the one-way direction where a
///   peer scanned this device's QR. Deletable once every such peer has been
///   re-paired through the mesh.
/// - [derived] — the per-pair key both sides of a mesh pairing compute from the
///   pairing secret. Nothing to delete: it is the direction that closes the
///   residual gap.
///
/// The names are the storage keys, so they are part of the on-disk shape and
/// renaming one is a migration.
enum ControlPath {
  unsigned,
  token,
  derived;
}

/// What this device will do with an action a paired peer asks for.
///
/// Per action, not per peer, because that is the shape of the question a person
/// actually answers: "should the car be able to play music when Kit asks?" is a
/// decision about playing music, and answering it once should not also answer
/// it for calls, alarms and the flashlight.
///
/// [ask] is the default and the only value a fresh install has. Nothing is
/// seeded: an action that did not exist when the user set their choices is
/// absent from the table, and absent means ask. Seeding every action would mean
/// migrating the table whenever the vocabulary grew.
enum AgentPolicy {
  /// Show the request and wait for the user. The default, and the only one
  /// that needs a person.
  ask,

  /// Run it without asking — but only for a frame that proved itself
  /// (`MeshService.agentFrameProven`). An unproven request falls back to
  /// [ask] rather than inheriting a promise made about a different peer.
  auto,

  /// Refuse it, with the reason the peer is told.
  deny,
}

/// Everything Nexus persists on one device lives in a single JSON file in the
/// app's private data directory. Nothing is ever sent anywhere; this is the
/// device's own copy of its identity, its pairing secrets, and its history.
class NexusStore {
  File? _file;
  final String? explicitPath;
  Map<String, dynamic> _data = {};

  /// [explicitPath] is used by tests so no plugin is needed; production code
  /// resolves the app-support directory automatically.
  NexusStore({this.explicitPath});

  DeviceInfo get identity {
    final raw = _data['identity'] as Map<String, dynamic>?;
    if (raw != null) return DeviceInfo.fromJson(raw);
    return DeviceInfo(id: 'unknown', name: 'My device', platform: 'other');
  }

  void setIdentity(DeviceInfo info) {
    _data['identity'] = info.toJson();
  }

  int get port =>
      ((_data['settings'] as Map<String, dynamic>?)?['port'] as num?)
          ?.toInt() ??
      51820;

  set port(int value) => _settings()['port'] = value;

  /// The bridge's bearer token. Made once, at the first launch that serves a
  /// bridge, and kept: an automation's configuration holds it, so a new token
  /// every launch would silently break the automation.
  String get bridgeToken =>
      ((_data['settings'] as Map<String, dynamic>?)?['bridgeToken'] as String?) ??
      '';

  set bridgeToken(String value) => _settings()['bridgeToken'] = value;

  /// The bridge's loopback port, remembered so the URL a Shortcut or Home
  /// Assistant was given keeps working. 0 means "the OS picks", which is what
  /// a fresh install asks for.
  int get bridgePort =>
      ((_data['settings'] as Map<String, dynamic>?)?['bridgePort'] as num?)
          ?.toInt() ??
      0;

  set bridgePort(int value) => _settings()['bridgePort'] = value;

  /// Whether clipboard text is pushed to paired devices. Off on a fresh
  /// install — copying is private until the user chooses otherwise in
  /// Settings › Capabilities. A stored value always wins: an existing user
  /// who already had sync on keeps it.
  bool get clipboardSync =>
      ((_data['settings'] as Map<String, dynamic>?)?['clipboardSync']
          as bool?) ??
      false;

  set clipboardSync(bool value) => _settings()['clipboardSync'] = value;

  /// Whether normal chats are shared with paired devices. On by default, but
  /// each device must also grant the "Sync chats" permission; local-only and
  /// incognito chats are never shared whichever way this is set.
  bool get chatSyncEnabled =>
      ((_data['settings'] as Map<String, dynamic>?)?['chatSyncEnabled']
          as bool?) ??
      true;

  set chatSyncEnabled(bool value) => _settings()['chatSyncEnabled'] = value;

  bool get broadcastDiscovery =>
      ((_data['settings'] as Map<String, dynamic>?)?['broadcastDiscovery']
          as bool?) ??
      true;

  set broadcastDiscovery(bool value) =>
      _settings()['broadcastDiscovery'] = value;

  /// Whether paired devices may reach this one from another network over the
  /// peer-to-peer link (see lib/mesh/iroh_link.dart). ON on a fresh install:
  /// the switch exists for the person who does not want it, and the link still
  /// tries a direct connection before any relay. Off means the endpoint is not
  /// even bound, so no iroh code path runs. A stored value always wins.
  bool get irohReach =>
      ((_data['settings'] as Map<String, dynamic>?)?['irohReach'] as bool?) ??
      true;

  set irohReach(bool value) => _settings()['irohReach'] = value;

  /// The fixed local UDP port this PC's iroh endpoint publishes and forwards
  /// on, chosen once on first start and kept so a firewall rule stays valid
  /// and the ticket is stable across restarts. 0 means not chosen.
  int get irohFixedPort =>
      ((_data['settings'] as Map<String, dynamic>?)?['irohFixedPort'] as num?)
          ?.toInt() ??
      0;

  set irohFixedPort(int value) => _settings()['irohFixedPort'] = value;

  /// Whether the Model split lab is on. OFF on a fresh install: the lab is an
  /// opt-in experiment and normal chat never routes through it.
  bool get splitLabEnabled =>
      ((_data['settings'] as Map<String, dynamic>?)?['splitLabEnabled']
          as bool?) ??
      false;

  set splitLabEnabled(bool value) => _settings()['splitLabEnabled'] = value;

  /// The last local gate verdict from the split lab, as JSON. Empty until a
  /// lab run has recorded one. Nothing in normal chat reads it.
  String get splitLabLastGate =>
      ((_data['settings'] as Map<String, dynamic>?)?['splitLabLastGate']
          as String?) ??
      '';

  set splitLabLastGate(String value) =>
      _settings()['splitLabLastGate'] = value;

  /// Whether this device may pair with new devices. OFF on a fresh install:
  /// pairing is explicit and user-controlled — showing a QR / typing a code
  /// is consent, but nothing pairs silently and no inbound request is
  /// accepted while this is off. A stored value always wins.
  bool get pairingEnabled =>
      ((_data['settings'] as Map<String, dynamic>?)?['pairingEnabled']
          as bool?) ??
      false;

  set pairingEnabled(bool value) => _settings()['pairingEnabled'] = value;

  /// Whether paired devices may browse files on this device. OFF on a fresh
  /// install; the Files UI and the mesh file handlers both gate on this.
  bool get fileShare =>
      ((_data['settings'] as Map<String, dynamic>?)?['fileShare']
          as bool?) ??
      false;

  set fileShare(bool value) => _settings()['fileShare'] = value;

  /// Whether paired devices may trigger notifications on this device.
  /// OFF on a fresh install.
  bool get notificationShare =>
      ((_data['settings'] as Map<String, dynamic>?)?['notificationShare']
          as bool?) ??
      false;

  set notificationShare(bool value) =>
      _settings()['notificationShare'] = value;

  /// Whether this device shares its location with paired devices.
  /// OFF on a fresh install. Distinct from [locationReminders] (which gates
  /// on-device place reminders): this gates sharing location outward.
  bool get locationShare =>
      ((_data['settings'] as Map<String, dynamic>?)?['locationShare']
          as bool?) ??
      false;

  set locationShare(bool value) => _settings()['locationShare'] = value;

  /// Pairing audit log: newest last, capped at 100 entries. Each entry is
  /// `{t, event, detail}` — e.g. qr-shown, qr-request-sent, qr-request-got,
  /// qr-accepted, qr-denied, paired, revoked, expired.
  List<Map<String, dynamic>> get pairingAudit => [
    for (final raw
        in (_data['settings'] as Map<String, dynamic>?)?['pairingAudit']
            as List? ??
            const [])
      if (raw is Map<String, dynamic>)
        raw
      else if (raw is Map)
        Map<String, dynamic>.from(raw),
  ];

  /// Appends one audit event, capped at the latest 100.
  void logPairingEvent(String event, [String detail = '']) {
    final list = pairingAudit
      ..add({
        't': DateTime.now().toIso8601String(),
        'event': event,
        if (detail.isNotEmpty) 'detail': detail,
      });
    _settings()['pairingAudit'] =
        list.length > 100 ? list.sublist(list.length - 100) : list;
  }

  /// Whether the app checks GitHub for a newer release on startup.
  bool get autoUpdate =>
      ((_data['settings'] as Map<String, dynamic>?)?['autoUpdate'] as bool?) ??
      true;

  set autoUpdate(bool value) => _settings()['autoUpdate'] = value;

  /// When true, clipboard changes are pushed immediately to all paired
  /// devices. When false, the smart delayed sync is used (3 s delay +
  /// activity filter). Only matters while [clipboardSync] is on.
  bool get alwaysMerge =>
      ((_data['settings'] as Map<String, dynamic>?)?['alwaysMerge'] as bool?) ??
      true;

  set alwaysMerge(bool value) => _settings()['alwaysMerge'] = value;

  /// Whether place reminders may exist on this device. Off on a fresh
  /// install: location is the most sensitive thing Nexus can ask for, so
  /// the set_location_reminder tool refuses while this is off and no
  /// lookup ever happens.
  bool get locationReminders =>
      ((_data['settings'] as Map<String, dynamic>?)?['locationReminders']
          as bool?) ??
      false;

  set locationReminders(bool value) =>
      _settings()['locationReminders'] = value;

  /// Place reminders ("milk at the store"), stored beside the switch that
  /// gates them. Raw maps — [LocationReminder] converts — under a key of
  /// its own: 'locationReminders' is the bool switch, this is the list.
  List<Map<String, dynamic>> get placeReminders => [
    for (final raw
        in (_data['settings'] as Map<String, dynamic>?)?['placeReminders']
            as List? ??
            const [])
      if (raw is Map<String, dynamic>)
        raw
      else if (raw is Map)
        Map<String, dynamic>.from(raw),
  ];

  void addPlaceReminder(Map<String, dynamic> json) {
    final list = placeReminders..add(Map<String, dynamic>.from(json));
    _settings()['placeReminders'] = list;
  }

  /// Marks the fired fence spent. True when the id was there: a fire the
  /// platform reported but the store never held is a log line, not a
  /// silent write.
  bool markPlaceReminderFired(String id) {
    final list = placeReminders;
    final index = list.indexWhere((raw) => raw['id']?.toString() == id);
    if (index < 0) return false;
    list[index] = {...list[index], 'fired': true};
    _settings()['placeReminders'] = list;
    return true;
  }

  /// Whether the microphone button listens. Off on a fresh install;
  /// enabling asks for the microphone the same way it always did.
  bool get voiceInput =>
      ((_data['settings'] as Map<String, dynamic>?)?['voiceInput']
          as bool?) ??
      false;

  set voiceInput(bool value) => _settings()['voiceInput'] = value;

  /// Whether the phone listens for the wake word. OFF on a fresh install:
  /// an always-on microphone is the most privacy-sensitive thing Nexus can
  /// do, so it starts disabled, shows a persistent notification while on,
  /// and processes everything on-device. A stored value always wins.
  bool get wakeWord =>
      ((_data['settings'] as Map<String, dynamic>?)?['wakeWord']
          as bool?) ??
      false;

  set wakeWord(bool value) => _settings()['wakeWord'] = value;

  /// A saved place ("home", "work"): latitude and longitude cached
  /// on-device, set once by standing there. Null until saved.
  (double, double)? savedPlace(String name) {
    final raw =
        (_data['settings'] as Map<String, dynamic>?)?['place:$name'];
    if (raw is! Map) return null;
    final lat = (raw['lat'] as num?)?.toDouble();
    final lng = (raw['lng'] as num?)?.toDouble();
    if (lat == null || lng == null) return null;
    return (lat, lng);
  }

  void savePlace(String name, double lat, double lng) {
    _settings()['place:$name'] = {'lat': lat, 'lng': lng};
  }

  /// How the Files listing is ordered: 'name', 'date' or 'size'. Anything else
  /// — a value from a newer build, a hand-edited store — reads as the default
  /// rather than throwing on a preference.
  String get fileSort {
    final raw = (_data['settings'] as Map<String, dynamic>?)?['fileSort'];
    return raw is String && const {'name', 'date', 'size'}.contains(raw)
        ? raw
        : 'name';
  }

  set fileSort(String value) => _settings()['fileSort'] = value;

  /// Whether the Files listing is drawn as rows or as a grid: 'list' or
  /// 'grid'. Bounded the same way as [fileSort].
  String get fileLayout {
    final raw = (_data['settings'] as Map<String, dynamic>?)?['fileLayout'];
    return raw is String && const {'list', 'grid'}.contains(raw)
        ? raw
        : 'list';
  }

  set fileLayout(String value) => _settings()['fileLayout'] = value;

  /// Localhost gateway (Linux FUSE mount companion): a fixed default port the
  /// mount script can find, and a per-launch random token the daemon must
  /// present so only it (and the app) can use the gateway.
  int get gatewayPort =>
      ((_data['settings'] as Map<String, dynamic>?)?['gatewayPort'] as num?)
          ?.toInt() ??
      51823;

  set gatewayPort(int value) => _settings()['gatewayPort'] = value;

  String? get gatewayToken =>
      ((_data['settings'] as Map<String, dynamic>?)?['gatewayToken']
          as String?);

  set gatewayToken(String? value) {
    if (value == null) {
      (_data['settings'] as Map<String, dynamic>?)?.remove('gatewayToken');
    } else {
      _settings()['gatewayToken'] = value;
    }
  }

  // --- The control meter ---------------------------------------------------

  /// How many control requests this device has accepted on [path], ever.
  ///
  /// The deletion criterion for the unsigned ping path is "none from a build
  /// that signs", and a released install has no console to read `debugPrint`
  /// from, so the counts live here where a later pass can read them off the
  /// device. Written only by the file link's `onControl`.
  ///
  /// Counted per path rather than as one total, because the three paths die on
  /// three different questions and a mixed count could answer none of them:
  /// `unsigned` is deleted when no current build sends it, `token` when the
  /// last pairing older than the mesh has been re-paired, `derived` never.
  int controlPathSeen(ControlPath path) {
    final Map<String, dynamic>? all =
        (_data['settings'] as Map<String, dynamic>?)?['controlPaths']
            as Map<String, dynamic>?;
    final Map<String, dynamic>? entry =
        all?[path.name] as Map<String, dynamic>?;
    return (entry?['seen'] as num?)?.toInt() ?? 0;
  }

  /// Who the last one on [path] came from, as `name version (id)` — the same
  /// three facts the log line carries, kept because a count alone cannot tell
  /// a retired build from a forgotten pairing.
  String controlPathLast(ControlPath path) {
    final Map<String, dynamic>? all =
        (_data['settings'] as Map<String, dynamic>?)?['controlPaths']
            as Map<String, dynamic>?;
    final Map<String, dynamic>? entry =
        all?[path.name] as Map<String, dynamic>?;
    return (entry?['last'] as String?) ?? '';
  }

  void noteControlPath(
    ControlPath path,
    String peerId,
    String name,
    String version,
  ) {
    final Map<String, dynamic> all =
        (_settings()['controlPaths'] ??= <String, dynamic>{})
            as Map<String, dynamic>;
    final Map<String, dynamic> entry =
        (all[path.name] ??= <String, dynamic>{}) as Map<String, dynamic>;
    entry['seen'] = ((entry['seen'] as num?)?.toInt() ?? 0) + 1;
    entry['last'] = '$name $version ($peerId)';
  }

  /// The unsigned path's count and last sender, read through the meter above.
  ///
  /// The names are kept because they are what `docs/notes/known-surfaces.md`
  /// and the commit that introduced them call this number; they become
  /// `controlPathSeen(ControlPath.unsigned)` when the projection pass renames
  /// everything together rather than one call site at a time.
  int get unsignedControlSeen => controlPathSeen(ControlPath.unsigned);

  String get unsignedControlLast => controlPathLast(ControlPath.unsigned);

  void noteUnsignedControl(String peerId, String name, String version) =>
      noteControlPath(ControlPath.unsigned, peerId, name, version);

  // --- Per-device permissions -----------------------------------------------

  /// What this device has allowed [deviceId] to do here. Empty on a fresh
  /// pairing: a device starts with nothing granted.
  Set<NexusPermission> grantedPermissions(String deviceId) {
    final Object? all =
        (_data['settings'] as Map<String, dynamic>?)?['devicePermissions'];
    if (all is! Map) return <NexusPermission>{};
    return _permissionSet(all[deviceId]);
  }

  /// Whether [deviceId] may use [permission] on this device right now.
  bool hasPermission(String deviceId, NexusPermission permission) =>
      grantedPermissions(deviceId).contains(permission);

  void grantPermission(String deviceId, NexusPermission permission) {
    final Set<NexusPermission> next = grantedPermissions(deviceId)
      ..add(permission);
    setGrantedPermissions(deviceId, next);
  }

  void revokePermission(String deviceId, NexusPermission permission) {
    final Set<NexusPermission> next = grantedPermissions(deviceId)
      ..remove(permission);
    setGrantedPermissions(deviceId, next);
  }

  void setGrantedPermissions(
    String deviceId,
    Iterable<NexusPermission> permissions,
  ) {
    final Map<String, dynamic> all =
        (_settings()['devicePermissions'] ??= <String, dynamic>{})
            as Map<String, dynamic>;
    final List<String> names = <String>{
      for (final NexusPermission permission in permissions) permission.name,
    }.toList()..sort();
    all[deviceId] = names;
  }

  /// What [deviceId] has granted to *this* device, as last reported by it over
  /// the mesh. Empty until the paired device says otherwise.
  Set<NexusPermission> peerGrants(String deviceId) {
    final Object? all =
        (_data['settings'] as Map<String, dynamic>?)?['peerPermissions'];
    if (all is! Map) return <NexusPermission>{};
    return _permissionSet(all[deviceId]);
  }

  void setPeerGrants(
    String deviceId,
    Iterable<NexusPermission> permissions,
  ) {
    final Map<String, dynamic> all =
        (_settings()['peerPermissions'] ??= <String, dynamic>{})
            as Map<String, dynamic>;
    final List<String> names = <String>{
      for (final NexusPermission permission in permissions) permission.name,
    }.toList()..sort();
    all[deviceId] = names;
  }

  /// Forgets both halves for a device that was unpaired: what it was allowed
  /// here, and what it last said it allowed us.
  void clearPermissionsFor(String deviceId) {
    for (final String key in const <String>[
      'devicePermissions',
      'peerPermissions',
    ]) {
      final Object? all =
          (_data['settings'] as Map<String, dynamic>?)?[key];
      if (all is Map) all.remove(deviceId);
    }
  }

  static Set<NexusPermission> _permissionSet(Object? raw) {
    final Set<NexusPermission> out = <NexusPermission>{};
    if (raw is! List) return out;
    for (final Object? entry in raw) {
      final NexusPermission? permission = permissionFromWire(entry);
      if (permission != null) out.add(permission);
    }
    return out;
  }

  // --- What this device accepts from paired peers ---------------------------

  /// What [action] is allowed to do here, read fresh so a change takes effect
  /// on the next request rather than the next launch.
  ///
  /// Absent means [AgentPolicy.ask]: the table holds only what the user chose,
  /// which is what makes a new action safe by construction rather than by
  /// remembering to seed it.
  AgentPolicy agentPolicy(String action) {
    final Map<String, dynamic>? all =
        (_data['settings'] as Map<String, dynamic>?)?['agentPolicy']
            as Map<String, dynamic>?;
    final String? stored = all?[action] as String?;
    for (final AgentPolicy policy in AgentPolicy.values) {
      if (policy.name == stored) return policy;
    }
    return AgentPolicy.ask;
  }

  /// Every choice the user has made, by action id. Empty on a fresh install.
  Map<String, AgentPolicy> get agentPolicyChoices {
    final Map<String, dynamic>? all =
        (_data['settings'] as Map<String, dynamic>?)?['agentPolicy']
            as Map<String, dynamic>?;
    final Map<String, AgentPolicy> out = <String, AgentPolicy>{};
    all?.forEach((String action, Object? value) {
      for (final AgentPolicy policy in AgentPolicy.values) {
        if (policy.name == value) out[action] = policy;
      }
    });
    return out;
  }

  void setAgentPolicy(String action, AgentPolicy policy) {
    final Map<String, dynamic> all =
        (_settings()['agentPolicy'] ??= <String, dynamic>{})
            as Map<String, dynamic>;
    all[action] = policy.name;
  }

  Map<String, dynamic> _settings() =>
      _data.putIfAbsent('settings', () => <String, dynamic>{});

  /// Phrases the user taught the assistant, mapped to the command they mean
  /// ("bring me home" -> "show my devices"). Survives restarts.
  Map<String, String> get agentLearned => Map<String, String>.from(
    (_data['agent'] as Map<String, dynamic>?)?['learned'] as Map? ?? const {},
  );

  set agentLearned(Map<String, String> value) {
    _agentSection()['learned'] = Map<String, dynamic>.of(value);
  }

  /// Remembered answers to "which …?" questions, keyed by the argument
  /// (e.g. `media.play.playlist` -> "Chill Mix"). Survives restarts.
  Map<String, dynamic> get agentDefaults => Map<String, dynamic>.from(
    (_data['agent'] as Map<String, dynamic>?)?['defaults'] as Map? ?? const {},
  );

  set agentDefaults(Map<String, dynamic> value) {
    _agentSection()['defaults'] = Map<String, dynamic>.of(value);
  }

  /// Things the user told the assistant about their world ("my wifi
  /// password is nexus"), each with the provenance of where it came from.
  /// Survives restarts, like taught phrases.
  ///
  /// Facts written by an older Nexus were stored as bare strings and had no
  /// provenance; they load as [MemoryOrigin.legacy], which is the honest
  /// answer rather than a guessed "you told me this". Nothing is dropped, and
  /// an entry with no origin is refused rather than accepted.
  List<MemoryFact> get agentFacts => [
    for (final raw
        in (_data['agent'] as Map<String, dynamic>?)?['facts'] as List? ??
            const [])
      MemoryFact.fromJson(raw),
  ];

  set agentFacts(List<MemoryFact> value) {
    _agentSection()['facts'] = [for (final fact in value) fact.toJson()];
  }

  /// Where the taught phrases and remembered preferences came from. Reads as
  /// one stamp per learned value: whatever provenance was recorded, plus a
  /// legacy stamp for every phrase or preference stored before provenance
  /// existed — so no learned entry is ever without an origin.
  MemoryLedger get agentLedger {
    var ledger = MemoryLedger.fromJson(
      (_data['agent'] as Map<String, dynamic>?)?['provenance'],
    );
    for (final phrase in agentLearned.keys) {
      ledger = ledger.seedLegacy(MemoryLedgerKind.phrase, phrase);
    }
    for (final key in agentDefaults.keys) {
      ledger = ledger.seedLegacy(MemoryLedgerKind.preference, key);
    }
    return ledger;
  }

  set agentLedger(MemoryLedger value) {
    _agentSection()['provenance'] = value.toJson();
  }

  /// The user's name as synced from a paired device. The live profile lives
  /// in SharedPreferences; these are the mesh's fallback so a rename
  /// survives even when no assistant is listening (headless / startup).
  String? get profileUserName =>
      (_data['agent'] as Map<String, dynamic>?)?['profileUserName'] as String?;

  set profileUserName(String? value) {
    _agentSection()['profileUserName'] = value;
  }

  /// The assistant's name as synced from a paired device — same role as
  /// [profileUserName].
  String? get profileAssistantName =>
      (_data['agent'] as Map<String, dynamic>?)?['profileAssistantName']
          as String?;

  set profileAssistantName(String? value) {
    _agentSection()['profileAssistantName'] = value;
  }

  /// Promises the assistant made to say something back later ("remind me to
  /// take out the trash at 8"), one JSON line each. Survives restarts, so a
  /// reminder set before quitting still fires after launching again.
  List<String> get agentReminders => List<String>.from(
    (_data['agent'] as Map<String, dynamic>?)?['reminders'] as List? ??
        const [],
  );

  set agentReminders(List<String> value) {
    _agentSection()['reminders'] = List<String>.of(value);
  }

  Map<String, dynamic> _agentSection() =>
      _data.putIfAbsent('agent', () => <String, dynamic>{})
          as Map<String, dynamic>;

  List<Map<String, dynamic>> get pairedDevices =>
      ((_data['paired'] as List?) ?? const [])
          .whereType<Map<String, dynamic>>()
          .toList();

  /// This device's long-term X25519 identity for offline pairing, as
  /// `{v, seed}` (see `lib/mesh/offline_pairing.dart`). Null until the first
  /// offline pairing. It is a secret: never logged, never shown.
  Map<String, dynamic>? get offlinePairingIdentity =>
      (_data['offlinePairingIdentity'] as Map?)?.cast<String, dynamic>();

  set offlinePairingIdentity(Map<String, dynamic>? identity) {
    if (identity == null) {
      _data.remove('offlinePairingIdentity');
    } else {
      _data['offlinePairingIdentity'] = identity;
    }
  }

  void upsertPaired(Map<String, dynamic> device) {
    final list =
        _data.putIfAbsent('paired', () => <Map<String, dynamic>>[]) as List;
    final idx = list.indexWhere((e) => e['id'] == device['id']);
    if (idx >= 0) {
      list[idx] = device;
    } else {
      list.add(device);
    }
  }

  void removePaired(String deviceId) {
    final list = _data['paired'] as List?;
    list?.removeWhere((e) => e['id'] == deviceId);
    clearPermissionsFor(deviceId);
  }

  /// Serial nodes (ESP32, …) the app has seen on the cable, kept so a board
  /// that is unplugged at startup still shows as Disconnected instead of
  /// never appearing until it is plugged back in.
  List<Map<String, dynamic>> get knownSerialDevices =>
      ((_data['serialDevices'] as List?) ?? const [])
          .whereType<Map<String, dynamic>>()
          .toList();

  /// Replaces the whole known-serial-device list. The bridge owns this list
  /// and hands us its pruned state whenever it changes.
  void setKnownSerialDevices(List<Map<String, dynamic>> devices) {
    _data['serialDevices'] = devices;
  }

  /// Recently-seen device addresses, so discovery can say hello directly to
  /// known devices even when multicast is filtered by the router.
  List<Map<String, dynamic>> get neighbors =>
      ((_data['neighbors'] as List?) ?? const [])
          .whereType<Map<String, dynamic>>()
          .toList();

  void upsertNeighbor(String id, String address, int port, String name) {
    final list =
        _data.putIfAbsent('neighbors', () => <Map<String, dynamic>>[]) as List;
    final now = DateTime.now().toIso8601String();
    final idx = list.indexWhere((e) => e['id'] == id);
    if (idx >= 0) {
      list[idx] = {
        'id': id,
        'address': address,
        'port': port,
        'name': name,
        'lastSeen': now,
      };
    } else {
      list.add({
        'id': id,
        'address': address,
        'port': port,
        'name': name,
        'lastSeen': now,
      });
    }
    // Keep it small: the most recent 12 devices, dropping anything not seen
    // within the last day (a stale address is worse than none — a phone that
    // was switched off overnight is re-discovered when it announces again).
    final cutoff = DateTime.now().subtract(const Duration(hours: 24));
    list.removeWhere((e) {
      final seen = DateTime.tryParse(e['lastSeen'] as String? ?? '');
      return seen != null && seen.isBefore(cutoff);
    });
    if (list.length > 12) list.removeRange(12, list.length);
  }

  /// Drops stored neighbors not seen in the last 24h. Called on startup so
  /// ghost devices from an earlier session disappear instead of being
  /// re-greeted forever.
  void pruneStaleNeighbors() {
    final list = _data['neighbors'] as List?;
    if (list == null) return;
    final cutoff = DateTime.now().subtract(const Duration(hours: 24));
    list.removeWhere((e) {
      if (e is! Map) return false;
      final seen = DateTime.tryParse(e['lastSeen'] as String? ?? '');
      return seen != null && seen.isBefore(cutoff);
    });
  }

  /// The last files this device fetched, newest first — the Files tab's
  /// "Recent" section. Purely local facts (path, name, size, source peer,
  /// when it landed); no peer is ever asked to draw this list.
  List<Map<String, dynamic>> get recentFetched =>
      ((_data['recentFetched'] as List?) ?? const [])
          .whereType<Map<String, dynamic>>()
          .toList();

  /// Remembers a file this device just saved. Re-fetching the same path
  /// moves it back to the top rather than appearing twice; the list keeps
  /// the latest 10 and drops the rest.
  void recordFetchedFile(Map<String, dynamic> file) {
    final path = file['path']?.toString() ?? '';
    if (path.isEmpty) return;
    final list =
        _data.putIfAbsent('recentFetched', () => <Map<String, dynamic>>[])
            as List;
    list.removeWhere((e) => e is Map && e['path'] == path);
    list.insert(0, {...file, 'fetchedAt': DateTime.now().toIso8601String()});
    if (list.length > 10) list.removeRange(10, list.length);
  }

  /// Forgets a fetched file — deleted from the assistant's card, or gone
  /// from disk when the Files tab went looking for it.
  void removeFetchedFile(String path) {
    final list = _data['recentFetched'] as List?;
    list?.removeWhere((e) => e is Map && e['path'] == path);
  }

  Future<void> load() async {
    _file ??= await _defaultFile();
    if (await _file!.exists()) {
      try {
        final text = await _file!.readAsString();
        _data = (jsonDecode(text) as Map<String, dynamic>?) ?? {};
      } catch (_) {
        // A corrupted store must never brick the app — start fresh but keep
        // the file around so the user can inspect it.
        _data = {};
      }
    }
  }

  /// Saves are chained so concurrent calls never write the same `.tmp` path
  /// at the same time. The old code raced: a second save could write the
  /// temp file while the first was renaming it, and the first's rename then
  /// deleted the second's file mid-write — failing the whole save.
  Future<void> _saveChain = Future<void>.value();

  /// Persistence is best-effort: a failed write is logged and swallowed,
  /// never thrown at callers (settings toggles and the assistant save with
  /// `unawaited(...)` — an error here would become an unhandled async
  /// exception and could take the app down). The chain stays clean so the
  /// next save always retries.
  Future<void> save() async {
    final file = _file ??= await _defaultFile();
    final run = _saveChain.then((_) => _writeTo(file));
    // The chain must never hold an error, or every later save would be
    // skipped; callers still see failures through `run`.
    _saveChain = run.catchError((_) {});
    try {
      await run;
    } catch (e) {
      debugPrint('NEXUS store: save failed ($e)');
    }
  }

  Future<void> _writeTo(File file) async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(_data), flush: true);
    await tmp.rename(file.path);
  }

  Future<File> _defaultFile() async {
    if (explicitPath != null) {
      return File(explicitPath!);
    }
    final dir = await getApplicationSupportDirectory();
    return File(
      '${dir.path}${Platform.pathSeparator}nexus${Platform.pathSeparator}state.json',
    );
  }
}
