import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';
import 'dart:math' show Random;

import 'package:cryptography/cryptography.dart' show Sha256;
import 'package:ffi/ffi.dart' as ffi_pkg;
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:path_provider/path_provider.dart';

import 'device_permissions.dart';
import 'pair_scope.dart';
import 'private_file.dart';
import 'identity.dart';
import 'memory.dart';
import 'sync_offer.dart';
import 'protocol.dart' show jsonHasDuplicateKeys;
import 'text_safety.dart' show redactUrlsInText, redactUrlsInValue;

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
enum ControlPath { unsigned, token, derived }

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
    // Never let an unsafe id enter memory or reach a later save. Callers keep
    // the previous valid identity; startup regenerates one when state is bad.
    if (!isValidDeviceId(info.id)) return;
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
      ((_data['settings'] as Map<String, dynamic>?)?['bridgeToken']
          as String?) ??
      '';

  set bridgeToken(String value) => _settings()['bridgeToken'] = value;

  /// Removes the old plain-JSON bridge token after it has moved to secure
  /// storage. Kept separate from the getter so a failed secure write never
  /// destroys the only copy.

  void clearLegacyBridgeToken() {
    final settings = _data['settings'];
    if (settings is Map<String, dynamic>) settings.remove('bridgeToken');
  }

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

  set splitLabLastGate(String value) => _settings()['splitLabLastGate'] = value;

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
      ((_data['settings'] as Map<String, dynamic>?)?['fileShare'] as bool?) ??
      false;

  set fileShare(bool value) => _settings()['fileShare'] = value;

  /// Whether paired devices may trigger notifications on this device.
  /// OFF on a fresh install.
  bool get notificationShare =>
      ((_data['settings'] as Map<String, dynamic>?)?['notificationShare']
          as bool?) ??
      false;

  set notificationShare(bool value) => _settings()['notificationShare'] = value;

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
    _settings()['pairingAudit'] = list.length > 100
        ? list.sublist(list.length - 100)
        : list;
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

  set locationReminders(bool value) => _settings()['locationReminders'] = value;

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
      ((_data['settings'] as Map<String, dynamic>?)?['voiceInput'] as bool?) ??
      false;

  set voiceInput(bool value) => _settings()['voiceInput'] = value;

  /// Whether the phone listens for the wake word. OFF on a fresh install:
  /// an always-on microphone is the most privacy-sensitive thing Nexus can
  /// do, so it starts disabled, shows a persistent notification while on,
  /// and processes everything on-device. A stored value always wins.
  bool get wakeWord =>
      ((_data['settings'] as Map<String, dynamic>?)?['wakeWord'] as bool?) ??
      false;

  set wakeWord(bool value) => _settings()['wakeWord'] = value;

  /// Whether the wake word keeps listening in the background, in an Android
  /// foreground service with a persistent notice. Default ON: wake word is the
  /// promise that saying "Nexus" works with the screen off. It only runs while
  /// [wakeWord] is on.
  bool get backgroundListen =>
      ((_data['settings'] as Map<String, dynamic>?)?['backgroundListen']
          as bool?) ??
      true;

  set backgroundListen(bool value) => _settings()['backgroundListen'] = value;

  /// True once Nexus has asked Android for the battery optimization exemption.
  /// Asked once, when background listening is first turned on, never in a loop.
  bool get batteryExemptionAsked =>
      ((_data['settings'] as Map<String, dynamic>?)?['batteryExemptionAsked']
          as bool?) ??
      false;

  set batteryExemptionAsked(bool value) =>
      _settings()['batteryExemptionAsked'] = value;

  /// A saved place ("home", "work"): latitude and longitude cached
  /// on-device, set once by standing there. Null until saved.
  (double, double)? savedPlace(String name) {
    final raw = (_data['settings'] as Map<String, dynamic>?)?['place:$name'];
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
    return raw is String && const {'list', 'grid'}.contains(raw) ? raw : 'list';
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
    // The old granular list is kept only for devices with no explicit scope
    // record. It must never widen the six tick boxes of a scoped device.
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

  // --- Pairing scopes (the six tick boxes) ----------------------------------

  Map<String, dynamic> _scopeMap(String key) {
    final Object? raw = _data['settings'];
    if (raw is! Map) return <String, dynamic>{};
    final Object? map = raw[key];
    return map is Map ? Map<String, dynamic>.from(map) : <String, dynamic>{};
  }

  Map<String, dynamic> _scopeMapMut(String key) {
    final Object? existing = _settings()[key];
    if (existing is Map<String, dynamic>) return existing;
    final Map<String, dynamic> fresh = <String, dynamic>{};
    _settings()[key] = fresh;
    return fresh;
  }

  bool hasExplicitScope(String deviceId) {
    // Presence of the record is what selects the scope model. A malformed
    // record still fails closed (empty scope), never falls back to the old
    // permission list.
    return _scopeMap('deviceScopes').containsKey(deviceId);
  }

  /// The scopes in force for [deviceId]. An old paired device without a scope
  /// record keeps the permissions it had before this layer existed. A new
  /// pairing always has an explicit record and starts with nothing ticked.
  List<PairScope> scopesFor(String deviceId) {
    if (hasExplicitScope(deviceId)) {
      return parsePairScopesStrict(_scopeMap('deviceScopes')[deviceId]) ??
          const <PairScope>[];
    }
    final Set<NexusPermission> legacy = grantedPermissions(deviceId);
    return <PairScope>[
      for (final PairScope scope in PairScope.values)
        if (legacy.contains(scope.permission)) scope,
    ];
  }

  int revisionFor(String deviceId) {
    final Object? raw = _scopeMap('scopeRevisions')[deviceId];
    return raw is num ? raw.toInt() : 0;
  }

  String pairingIdFor(String deviceId) {
    final Object? raw = _scopeMap('scopePairingIds')[deviceId];
    return raw is String ? raw : '';
  }

  bool hasScope(String deviceId, PairScope scope) =>
      scopesFor(deviceId).contains(scope);

  /// Whether [deviceId] may use [permission] under the scope model. For a
  /// device with an explicit record this asks the tick boxes, not the old
  /// permission list; a revoked/removed device has no record and no grants.
  bool hasScopedPermission(String deviceId, NexusPermission permission) {
    if (hasExplicitScope(deviceId)) {
      final PairScope? scope = pairScopeForPermission(permission);
      if (scope == null) return hasPermission(deviceId, permission);
      return hasScope(deviceId, scope);
    }
    return hasPermission(deviceId, permission);
  }

  void _setExplicitScopesRaw(String deviceId, Iterable<PairScope> scopes) {
    final List<PairScope> clean = PairScope.values
        .where(scopes.toSet().contains)
        .toList();
    _scopeMapMut('deviceScopes')[deviceId] = <String>[
      for (final PairScope scope in clean) scope.wire,
    ];
  }

  /// Audit entries for scope changes, newest last. Kept in state.json as well
  /// as the JSONL file so they survive a restart.
  List<Map<String, dynamic>> get scopeAuditEntries {
    final Object? raw = _scopeMap('scopeAudit')['entries'];
    if (raw is! List) return const <Map<String, dynamic>>[];
    return <Map<String, dynamic>>[
      for (final Object? item in raw)
        if (item is Map) Map<String, dynamic>.from(item),
    ];
  }

  Future<File> scopeAuditFile() async {
    final File base = _file ?? await _defaultFile();
    return File('${base.parent.path}${Platform.pathSeparator}scope_audit.jsonl');
  }

  Future<File> scopeAuditMirrorFile() async {
    final File base = _file ?? await _defaultFile();
    return File(
      '${base.parent.path}${Platform.pathSeparator}scope_audit.mirror.json',
    );
  }

  Future<File> scopeAuditLockFile() async {
    final File base = _file ?? await _defaultFile();
    return File('${base.parent.path}${Platform.pathSeparator}scope_audit.lock');
  }

  bool _isHardLinkSync(String path) {
    try {
      final ProcessResult r =
          Process.runSync('stat', <String>['-c', '%h', path]);
      if (r.exitCode != 0) return false;
      final int? n = int.tryParse(r.stdout.toString().trim());
      return n != null && n > 1;
    } catch (_) {
      return false;
    }
  }

  void _checkPrivateAuditFileSync(String path, String label) {
    final FileSystemEntityType type =
        FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw FileSystemException(
        '$label is missing; it was deleted, shortened, or rolled back.',
        path,
      );
    }
    if (type == FileSystemEntityType.link) {
      throw FileSystemException(
        '$label is a symbolic link; the audit refuses to follow it.',
        path,
      );
    }
    if (type != FileSystemEntityType.file) {
      throw FileSystemException(
        '$label is not a regular file; the audit refuses to use it.',
        path,
      );
    }
    final List<int>? info = _statInfoSync(path);
    if (info == null) {
      throw FileSystemException(
        '$label could not be checked; the audit refuses to use it.',
        path,
      );
    }
    if (info[2] != _currentUidSync()) {
      throw FileSystemException(
        '$label is owned by another account; the audit refuses to use it.',
        path,
      );
    }
    if (info[3] > 1) {
      throw FileSystemException(
        '$label is a hard link to another file; the audit refuses to use it.',
        path,
      );
    }
    if ((info[5] & 0xFFF) != 0x180) {
      throw FileSystemException(
        '$label has loose or wrong permissions; it must be private (0600). The audit refuses to use it.',
        path,
      );
    }
  }

  bool _isSparseFileSync(String path) {
    try {
      final ProcessResult r =
          Process.runSync('stat', <String>['-c', '%s %b', path]);
      if (r.exitCode != 0) return false;
      final List<String> parts = r.stdout.toString().trim().split(RegExp(r'\s+'));
      if (parts.length != 2) return false;
      final int? size = int.tryParse(parts[0]);
      final int? blocks = int.tryParse(parts[1]);
      if (size == null || blocks == null) return false;
      return blocks * 512 < size;
    } catch (_) {
      return false;
    }
  }

  List<dynamic> _readAuditMirrorSync(String path) {
    _checkPrivateAuditFileSync(path, 'Audit anchor file');
    final int mode = File(path).statSync().mode & 0x1FF;
    if (mode != 0x180) {
      throw const FormatException(
        'Audit anchor file has loose permissions; it must be readable only by this account. The audit is refused.',
      );
    }
    if (_isSparseFileSync(path)) {
      throw const FormatException(
        'Audit anchor file is sparse; the audit refuses to use it.',
      );
    }
    final String raw = File(path).readAsStringSync();
    if (jsonHasDuplicateKeys(raw)) {
      throw const FormatException(
        'Audit anchor file has duplicate JSON keys; it was edited or damaged. The audit is refused.',
      );
    }
    final Object? decoded = jsonDecode(raw);
    if (decoded is! Map) {
      throw const FormatException(
        'Audit anchor file is damaged; it is not a JSON object.',
      );
    }
    final Object? seed = decoded['seed'];
    final Object? head = decoded['head'];
    final Object? count = decoded['count'];
    if (seed is! String || head is! String || count is! num) {
      throw const FormatException(
        'Audit anchor file is damaged; it has no valid seed, head or count.',
      );
    }
    return <dynamic>[seed, head, count.toInt()];
  }

  void _writeAuditMirrorSync(
    String path,
    String seed,
    String head,
    int count,
  ) {
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      _checkPrivateAuditFileSync(path, 'Audit anchor file');
    }
    final File f = File(path);
    f.writeAsStringSync(
      jsonEncode(<String, dynamic>{
        'seed': seed,
        'head': head,
        'count': count,
      }),
      mode: FileMode.write,
      flush: true,
    );
    makePrivatePath(path, mode: '600');
  }

  String _verifyScopeAuditAnchorSync(
    File audit,
    String seed,
    String head,
    int count,
  ) {
    final File mirror =
        File('${audit.parent.path}${Platform.pathSeparator}scope_audit.mirror.json');
    if (seed.isEmpty) {
      if (FileSystemEntity.typeSync(mirror.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        return 'Audit anchor file exists but state has no audit seed; state was deleted or rolled back. The audit is refused.';
      }
      final FileSystemEntityType at =
          FileSystemEntity.typeSync(audit.path, followLinks: false);
      if (at == FileSystemEntityType.link) {
        return 'Audit log file is a symbolic link; the audit refuses to follow it.';
      }
      if (at != FileSystemEntityType.notFound &&
          at != FileSystemEntityType.file) {
        return 'Audit log file is not a regular file; the audit refuses to use it.';
      }
      if (at == FileSystemEntityType.file && _isHardLinkSync(audit.path)) {
        return 'Audit log file is a hard link to another file; the audit refuses to use it.';
      }
      if (audit.existsSync() &&
          audit.readAsLinesSync().any((String l) => l.trim().isNotEmpty)) {
        return 'Audit log already has lines but this device has no audit seed; the log may have been copied from another device or written by an older build. New audit lines were not written.';
      }
      return '';
    }
    final List<dynamic> m = _readAuditMirrorSync(mirror.path);
    if (m[0] != seed || m[1] != head || m[2] != count) {
      return 'State and audit anchor file disagree on the audit seed, head or count; one of them was edited, truncated, or rolled back. The audit is refused.';
    }
    return '';
  }

  bool _scopeAuditLockHeld = false;

  static int? _cachedUid;
  static int _currentUidSync() {
    if (_cachedUid != null) return _cachedUid!;
    try {
      final ProcessResult r = Process.runSync('id', <String>['-u']);
      _cachedUid = int.tryParse(r.stdout.toString().trim()) ?? -1;
    } catch (_) {
      _cachedUid = -1;
    }
    return _cachedUid!;
  }

  static bool _lstatTried = false;
  static int Function(ffi.Pointer<ffi_pkg.Utf8>, ffi.Pointer<ffi.Uint8>)?
      _lstatFn;
  static int Function(ffi.Pointer<ffi_pkg.Utf8>, ffi.Pointer<ffi.Uint8>)?
      _lookupLstat() {
    if (_lstatTried) return _lstatFn;
    _lstatTried = true;
    try {
      if (Platform.isLinux && ffi.Abi.current() == ffi.Abi.linuxX64) {
        _lstatFn = ffi.DynamicLibrary.process().lookupFunction<
            ffi.Int32 Function(ffi.Pointer<ffi_pkg.Utf8>, ffi.Pointer<ffi.Uint8>),
            int Function(ffi.Pointer<ffi_pkg.Utf8>, ffi.Pointer<ffi.Uint8>)>(
          'lstat',
        );
      }
    } catch (_) {
      _lstatFn = null;
    }
    return _lstatFn;
  }

  /// Returns the fields of a path without following a symlink at the end:
  /// device|inode|owner uid|link count|size|mode (octal).
  List<int>? _statInfoSync(String path) {
    final int Function(ffi.Pointer<ffi_pkg.Utf8>, ffi.Pointer<ffi.Uint8>)?
        lstat = _lookupLstat();
    if (lstat != null) {
      ffi.Pointer<ffi_pkg.Utf8>? p;
      ffi.Pointer<ffi.Uint8>? buf;
      try {
        p = path.toNativeUtf8();
        buf = ffi_pkg.calloc<ffi.Uint8>(144);
        if (lstat(p, buf) != 0) return null;
        final ByteData bd = ByteData.sublistView(buf.asTypedList(144));
        final int dev = bd.getUint64(0, Endian.host);
        final int ino = bd.getUint64(8, Endian.host);
        final int nlink = bd.getUint64(16, Endian.host);
        final int mode = bd.getUint32(24, Endian.host) & 0xFFF;
        final int uid = bd.getUint32(28, Endian.host);
        final int size = bd.getInt64(48, Endian.host);
        return <int>[dev, ino, uid, nlink, size, mode];
      } catch (_) {
        // Fall through to the platform stat tool below.
      } finally {
        if (p != null) ffi_pkg.malloc.free(p);
        if (buf != null) ffi_pkg.calloc.free(buf);
      }
    }
    try {
      final ProcessResult r = Process.runSync(
        'stat',
        <String>['-c', '%d|%i|%u|%h|%s|%a', path],
      );
      if (r.exitCode != 0) return null;
      final List<String> p = r.stdout.toString().trim().split('|');
      if (p.length != 6) return null;
      final int? dev = int.tryParse(p[0]);
      final int? ino = int.tryParse(p[1]);
      final int? uid = int.tryParse(p[2]);
      final int? nlink = int.tryParse(p[3]);
      final int? size = int.tryParse(p[4]);
      final int? mode = int.tryParse(p[5], radix: 8);
      if (dev == null ||
          ino == null ||
          uid == null ||
          nlink == null ||
          size == null ||
          mode == null) {
        return null;
      }
      return <int>[dev, ino, uid, nlink, size, mode];
    } catch (_) {
      return null;
    }
  }

  static String? _processStartTicksSync(int pid) {
    try {
      final String stat = File('/proc/$pid/stat').readAsStringSync();
      final int close = stat.lastIndexOf(')');
      if (close <= 0 || close + 2 >= stat.length) return null;
      final List<String> fields =
          stat.substring(close + 2).trim().split(RegExp(r'\s+'));
      // Field 3 is state at index 0; field 22 (starttime) is index 19.
      if (fields.length <= 19) return null;
      return fields[19];
    } catch (_) {
      return null;
    }
  }

  @visibleForTesting
  static bool processAliveForTesting(int pid) => _processAliveSyncStatic(pid);

  bool _processAliveSync(int pid) => _processAliveSyncStatic(pid);

  static bool _processAliveSyncStatic(int pid) {
    if (pid <= 1) return true;
    // Test hook: simulate an unreadable /proc so the fail-closed branch is
    // exercised deterministically.
    if (Platform.environment['NEXUS_R66_PROC_UNREADABLE'] == '1') return true;
    try {
      // If /proc cannot be read, fail closed: treat the owner as alive.
      File('/proc/self/stat').statSync();
    } catch (_) {
      return true;
    }
    try {
      final String stat = File('/proc/$pid/stat').readAsStringSync();
      final int close = stat.lastIndexOf(')');
      if (close > 0 && close + 2 < stat.length) {
        final String state = stat[close + 2];
        if (state == 'Z' || state == 'X' || state == 'x') return false;
      }
      return true;
    } on FileSystemException catch (e) {
      if (e.osError?.errorCode == 2) return false; // ENOENT: no such process
      return true; // EACCES or unknown: do not steal a live claim
    } catch (_) {
      return true;
    }
  }

  /// A claim token's process is live only if it is not a zombie and, when the
  /// token carries a process start time, the live process has the same start
  /// time. A different start time means the PID was reused by another process
  /// (or the claim names an unrelated live process) and the claim is stale.
  bool _claimProcessAlive(int pid, String? startTicks) {
    if (!_processAliveSync(pid)) return false;
    if (startTicks != null && startTicks.isNotEmpty) {
      final String? now = _processStartTicksSync(pid);
      if (now != null && now != startTicks) return false;
    }
    return true;
  }

  static ({int pid, String? startTicks})? _parseClaimToken(String raw) {
    final RegExpMatch? modern = RegExp(
      r'^([0-9]{1,10}):([0-9]{1,20}):([0-9]{1,20}):([0-9a-zA-Z]{1,64})$',
    ).firstMatch(raw);
    if (modern != null) {
      final int? p = int.tryParse(modern.group(1)!);
      if (p == null || p <= 1) return null;
      return (pid: p, startTicks: modern.group(2));
    }
    // Legacy tokens have two or three fields and carry no start time. They
    // still fail closed while their PID is alive (Round 65 behaviour).
    final RegExpMatch? legacy =
        RegExp(r'^([0-9]{1,10})(?::.*)?$').firstMatch(raw);
    if (legacy == null) return null;
    final int? p = int.tryParse(legacy.group(1)!);
    if (p == null || p <= 1) return null;
    return (pid: p, startTicks: null);
  }

  String? _auditLockStillCurrentSync(_AuditLockHandle h) {
    final String parentPath = File(h.lockPath).parent.path;
    if (FileSystemEntity.typeSync(parentPath, followLinks: false) !=
        FileSystemEntityType.directory) {
      return 'Audit log folder was removed or replaced while the audit was running; the audit is refused and no audit line was written.';
    }
    final FileSystemEntityType type =
        FileSystemEntity.typeSync(h.lockPath, followLinks: false);
    if (type != FileSystemEntityType.file) {
      return 'Audit lock file was deleted or replaced while the audit was running; the audit is refused and no audit line was written.';
    }
    List<List<int>>? both;
    try {
      final ProcessResult r = Process.runSync(
        'stat',
        <String>['-c', '%d|%i|%u|%h|%s|%a', parentPath, h.lockPath],
      );
      if (r.exitCode == 0) {
        final List<String> lines = r.stdout.toString().trim().split('\n');
        if (lines.length == 2) {
          final List<List<int>> parsed = <List<int>>[];
          bool ok = true;
          for (final String line in lines) {
            final List<String> p = line.trim().split('|');
            if (p.length != 6) {
              ok = false;
              break;
            }
            final int? dev = int.tryParse(p[0]);
            final int? ino = int.tryParse(p[1]);
            final int? uid = int.tryParse(p[2]);
            final int? nlink = int.tryParse(p[3]);
            final int? size = int.tryParse(p[4]);
            final int? mode = int.tryParse(p[5], radix: 8);
            if (dev == null || ino == null || uid == null ||
                nlink == null || size == null || mode == null) {
              ok = false;
              break;
            }
            parsed.add(<int>[dev, ino, uid, nlink, size, mode]);
          }
          if (ok) both = parsed;
        }
      }
    } catch (_) {
      both = null;
    }
    if (both == null) {
      return 'Audit log folder or lock file could not be checked while the audit was running; the audit is refused and no audit line was written.';
    }
    final List<int> folder = both[0];
    final List<int> info = both[1];
    if ('${folder[0]}:${folder[1]}' != h.folderIdentity ||
        folder[2] != _currentUidSync()) {
      return 'Audit log folder was replaced while the audit was running; the audit is refused and no audit line was written.';
    }
    if ('${info[0]}:${info[1]}' != h.lockIdentity ||
        info[2] != _currentUidSync() ||
        info[3] != 1) {
      return 'Audit lock file was replaced while the audit was running; the audit is refused and no audit line was written.';
    }
    if (info[5] != 0x180) {
      return 'Audit lock file has loose permissions; the audit is refused and no audit line was written.';
    }
    return null;
  }

  static int _claimUidCheckSync() {
    final String? fake = Platform.environment['NEXUS_R66_FAKE_CLAIM_UID'];
    if (fake != null) {
      final int? parsed = int.tryParse(fake);
      if (parsed != null) return parsed;
    }
    return _currentUidSync();
  }

  String _newClaimToken() {
    final String nonce = Random.secure()
        .nextInt(0x7fffffff)
        .toRadixString(16)
        .padLeft(8, '0');
    final String start = _processStartTicksSync(pid) ?? '0';
    return '$pid:$start:${DateTime.now().microsecondsSinceEpoch}:$nonce';
  }

  Future<_AuditLockHandle> _acquireScopeAuditLock(
    String lockPath, {
    bool auditActive = false,
    bool waitForLock = true,
  }) async {
    final File lockFile = File(lockPath);
    final String parentPath = lockFile.parent.path;
    if (FileSystemEntity.typeSync(parentPath, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw FileSystemException(
        'Audit log folder is missing, a link, or not a folder; the audit lock could not be taken.',
        lockPath,
      );
    }
    final List<int>? folderBefore = _statInfoSync(parentPath);
    if (folderBefore == null || folderBefore[2] != _currentUidSync()) {
      throw FileSystemException(
        'Audit log folder is not a private folder owned by this account; the audit lock could not be taken.',
        lockPath,
      );
    }
    final FileSystemEntityType lockType =
        FileSystemEntity.typeSync(lockPath, followLinks: false);
    String? preIdentity;
    if (lockType != FileSystemEntityType.notFound) {
      _checkPrivateAuditFileSync(lockPath, 'Audit lock file');
      final List<int>? info = _statInfoSync(lockPath);
      if (info == null || info[2] != _currentUidSync()) {
        throw FileSystemException(
          'Audit lock file is owned by another account; the audit lock could not be taken.',
          lockPath,
        );
      }
      if (info[5] != 0x180) {
        throw FileSystemException(
          'Audit lock file has loose permissions; the audit lock could not be taken.',
          lockPath,
        );
      }
      preIdentity = '${info[0]}:${info[1]}';
    } else if (auditActive) {
      throw FileSystemException(
        'Audit lock file is missing; it was deleted between checks. The audit is refused and no audit line was written.',
        lockPath,
      );
    }
    final RandomAccessFile raf;
    try {
      raf = lockFile.openSync(mode: FileMode.append);
    } catch (e) {
      throw FileSystemException(
        'Audit lock file could not be opened: $e. The audit is refused and no audit line was written.',
        lockPath,
      );
    }
    try {
      if (lockType == FileSystemEntityType.notFound) {
        final FileSystemEntityType nowType =
            FileSystemEntity.typeSync(lockPath, followLinks: false);
        if (nowType == FileSystemEntityType.link ||
            (nowType != FileSystemEntityType.notFound &&
                nowType != FileSystemEntityType.file)) {
          throw FileSystemException(
            'Audit lock file is not a private regular file; the audit lock could not be taken.',
            lockPath,
          );
        }
        makePrivatePath(lockPath, mode: '600');
      }
      _checkPrivateAuditFileSync(lockPath, 'Audit lock file');
      final List<int>? info = _statInfoSync(lockPath);
      if (info == null ||
          info[2] != _currentUidSync() ||
          info[3] != 1 ||
          info[5] != 0x180) {
        throw FileSystemException(
          'Audit lock file is not a private regular file; the audit lock could not be taken.',
          lockPath,
        );
      }
      final String identity = '${info[0]}:${info[1]}';
      final List<int>? folderNow = _statInfoSync(parentPath);
      if ((preIdentity != null && identity != preIdentity) ||
          folderNow == null ||
          "${folderNow[0]}:${folderNow[1]}" !=
              "${folderBefore[0]}:${folderBefore[1]}") {
        throw FileSystemException(
          'Audit lock file or folder was replaced while the lock was being taken; the audit is refused and no audit line was written.',
          lockPath,
        );
      }
      final int lockDeadline =
          DateTime.now().millisecondsSinceEpoch + 10000;
      while (true) {
        try {
          raf.lockSync(FileLock.exclusive);
          break;
        } catch (e) {
          if (!waitForLock ||
              DateTime.now().millisecondsSinceEpoch >= lockDeadline) {
            throw FileSystemException(
              'Another Nexus process is writing the audit log right now; the audit lock was not taken and no audit line was written. Try again after the other process closes.',
              lockPath,
              OSError(e.toString()),
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }
      final _AuditLockHandle handle = _AuditLockHandle(
        raf: raf,
        lockPath: lockPath,
        claimPath: '$lockPath.claim',
        token: _newClaimToken(),
        lockIdentity: identity,
        folderIdentity: "${folderNow[0]}:${folderNow[1]}",
      );
      final String? initialProblem = _auditLockStillCurrentSync(handle);
      if (initialProblem != null) {
        throw FileSystemException(initialProblem, lockPath);
      }
      return await _claimScopeAuditLock(handle, lockPath);
    } catch (e) {
      try {
        raf.unlockSync();
      } catch (_) {}
      try {
        raf.closeSync();
      } catch (_) {}
      rethrow;
    }
  }

  Future<_AuditLockHandle> _acquireScopeAuditLockFast(
    String lockPath, {
    required bool auditActive,
  }) async {
    final File lockFile = File(lockPath);
    final String parentPath = lockFile.parent.path;
    if (FileSystemEntity.typeSync(parentPath, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw FileSystemException(
        'Audit log folder is missing, a link, or not a folder; the audit lock could not be taken.',
        lockPath,
      );
    }
    final FileSystemEntityType lockType =
        FileSystemEntity.typeSync(lockPath, followLinks: false);
    if (lockType == FileSystemEntityType.notFound) {
      if (auditActive) {
        throw FileSystemException(
          'Audit lock file is missing; it was deleted between checks. The audit is refused and no audit line was written.',
          lockPath,
        );
      }
    } else {
      if (lockType == FileSystemEntityType.link ||
          lockType != FileSystemEntityType.file) {
        throw FileSystemException(
          'Audit lock file is not a private regular file; the audit lock could not be taken.',
          lockPath,
        );
      }
      if ((File(lockPath).statSync().mode & 0x1FF) != 0x180) {
        throw FileSystemException(
          'Audit lock file has loose permissions; the audit lock could not be taken.',
          lockPath,
        );
      }
    }
    final RandomAccessFile raf;
    try {
      raf = lockFile.openSync(mode: FileMode.append);
    } catch (e) {
      throw FileSystemException(
        'Audit lock file could not be opened: $e. The audit is refused and no audit line was written.',
        lockPath,
      );
    }
    try {
      if (lockType == FileSystemEntityType.notFound) {
        makePrivatePath(lockPath, mode: '600');
      }
      if ((File(lockPath).statSync().mode & 0x1FF) != 0x180) {
        throw FileSystemException(
          'Audit lock file has loose permissions; the audit lock could not be taken.',
          lockPath,
        );
      }
      final int lockDeadline =
          DateTime.now().millisecondsSinceEpoch + 10000;
      while (true) {
        try {
          raf.lockSync(FileLock.exclusive);
          break;
        } catch (e) {
          if (DateTime.now().millisecondsSinceEpoch >= lockDeadline) {
            throw FileSystemException(
              'Another Nexus process is writing the audit log right now; the audit lock was not taken and no audit line was written. Try again after the other process closes.',
              lockPath,
              OSError(e.toString()),
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }
      final _AuditLockHandle handle = _AuditLockHandle(
        raf: raf,
        lockPath: lockPath,
        claimPath: '$lockPath.claim',
        token: _newClaimToken(),
        lockIdentity: '',
        folderIdentity: '',
      );
      return await _claimScopeAuditLockFast(handle, lockPath);
    } catch (e) {
      try {
        raf.unlockSync();
      } catch (_) {}
      try {
        raf.closeSync();
      } catch (_) {}
      rethrow;
    }
  }

  Future<_AuditLockHandle> _claimScopeAuditLockFast(
    _AuditLockHandle handle,
    String lockPath,
  ) async {
    final File claim = File(handle.claimPath);
    final int deadline = DateTime.now().millisecondsSinceEpoch + 10000;
    int iteration = 0;
    int? emptySince;
    final int myUid = _claimUidCheckSync();
    while (true) {
      if (iteration % 100 == 0) {
        final String parentPath = File(lockPath).parent.path;
        if (FileSystemEntity.typeSync(parentPath, followLinks: false) !=
                FileSystemEntityType.directory ||
            FileSystemEntity.typeSync(lockPath, followLinks: false) !=
                FileSystemEntityType.file) {
          throw FileSystemException(
            'Audit lock file or folder was removed or replaced while the audit was running; the audit is refused and no audit line was written.',
            lockPath,
          );
        }
      }
      iteration++;
      final FileSystemEntityType type =
          FileSystemEntity.typeSync(handle.claimPath, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        bool created = false;
        try {
          claim.createSync(exclusive: true);
          created = true;
          claim.writeAsStringSync(handle.token);
        } catch (e) {
          if (created) {
            try {
              if (claim.existsSync() && claim.readAsStringSync().trim().isEmpty) {
                claim.deleteSync();
              }
            } catch (_) {}
          }
          if (FileSystemEntity.typeSync(handle.claimPath, followLinks: false) ==
              FileSystemEntityType.notFound) {
            throw FileSystemException(
              'Audit lock claim file could not be created: $e. The audit is refused and no audit line was written.',
              lockPath,
            );
          }
          continue;
        }
        String content = '';
        try {
          if (FileSystemEntity.typeSync(handle.claimPath, followLinks: false) ==
              FileSystemEntityType.file) {
            content = claim.readAsStringSync().trim();
          }
        } catch (_) {}
        if (content != handle.token) {
          _deleteClaimIfToken(handle);
          throw FileSystemException(
            'Audit lock claim file was replaced while it was taken; the audit is refused and no audit line was written.',
            lockPath,
          );
        }
        return handle;
      }
      if (type == FileSystemEntityType.link) {
        throw FileSystemException(
          'Audit lock claim file is a symbolic link; the audit is refused and no audit line was written.',
          lockPath,
        );
      }
      if (type != FileSystemEntityType.file) {
        throw FileSystemException(
          'Audit lock claim file is not a regular file; the audit is refused and no audit line was written.',
          lockPath,
        );
      }
      final List<int>? readInfo = _statInfoSync(handle.claimPath);
      if (readInfo == null) continue;
      if (readInfo[2] != myUid) {
        throw FileSystemException(
          'Audit lock claim file is owned by another account; the audit is refused and no audit line was written.',
          lockPath,
        );
      }
      if ((readInfo[5] & 0x5B) != 0) {
        throw FileSystemException(
          'Audit lock claim file has loose permissions; the audit is refused and no audit line was written.',
          lockPath,
        );
      }
      int size;
      try {
        size = claim.lengthSync();
      } catch (_) {
        continue;
      }
      if (size <= 0) {
        emptySince ??= DateTime.now().millisecondsSinceEpoch;
        if (DateTime.now().millisecondsSinceEpoch - emptySince > 250) {
          throw FileSystemException(
            'Audit lock claim file is empty or damaged; the audit is refused and no audit line was written.',
            lockPath,
          );
        }
        if (DateTime.now().millisecondsSinceEpoch >= deadline) {
          throw FileSystemException(
            'Another Nexus process is writing the audit log right now; the audit lock was not taken and no audit line was written. Try again after the other process closes.',
            lockPath,
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
        continue;
      }
      emptySince = null;
      if (size > 512) {
        throw FileSystemException(
          'Audit lock claim file is empty or damaged; the audit is refused and no audit line was written.',
          lockPath,
        );
      }
      final List<int>? fastInfo = _statInfoSync(handle.claimPath);
      if (fastInfo == null) continue;
      if (fastInfo[2] != myUid) {
        throw FileSystemException(
          'Audit lock claim file is owned by another account; the audit is refused and no audit line was written.',
          lockPath,
        );
      }
      if ((fastInfo[5] & 0x5B) != 0) {
        throw FileSystemException(
          'Audit lock claim file has loose permissions; the audit is refused and no audit line was written.',
          lockPath,
        );
      }
      String raw;
      try {
        raw = claim.readAsStringSync().trim();
      } catch (_) {
        continue;
      }
      final ({int pid, String? startTicks})? parsed = _parseClaimToken(raw);
      if (parsed == null || parsed.pid <= 1) {
        throw FileSystemException(
          'Audit lock claim file is empty or damaged; the audit is refused and no audit line was written.',
          lockPath,
        );
      }
      final int otherPid = parsed.pid;
      if (!_claimProcessAlive(otherPid, parsed.startTicks)) {
        final FileSystemEntityType t2 =
            FileSystemEntity.typeSync(handle.claimPath, followLinks: false);
        String raw2 = '';
        try {
          raw2 = t2 == FileSystemEntityType.file
              ? claim.readAsStringSync().trim()
              : '';
        } catch (_) {}
        if (t2 == FileSystemEntityType.file && raw2 == raw) {
          try {
            claim.deleteSync();
          } catch (_) {}
          if (FileSystemEntity.typeSync(handle.claimPath, followLinks: false) ==
              FileSystemEntityType.notFound) {
            continue;
          }
        }
      }
      if (DateTime.now().millisecondsSinceEpoch >= deadline) {
        throw FileSystemException(
          'Another Nexus process is writing the audit log right now; the audit lock was not taken and no audit line was written. Try again after the other process closes.',
          lockPath,
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<_AuditLockHandle> _claimScopeAuditLock(
    _AuditLockHandle handle,
    String lockPath,
  ) async {
    final File claim = File(handle.claimPath);
    final int deadline = DateTime.now().millisecondsSinceEpoch + 10000;
    int iteration = 0;
    String? lastRaw;
    List<int>? lastInfo;
    int statAge = 999;
    int? emptySince;
    final int myUid = _claimUidCheckSync();
    while (true) {
      if (iteration % 100 == 0) {
        final String? problem = _auditLockStillCurrentSync(handle);
        if (problem != null) {
          throw FileSystemException(problem, lockPath);
        }
      }
      iteration++;
      if (Platform.environment['NEXUS_R65_FAIL_CLAIM'] == 'enospc') {
        throw FileSystemException(
          'Audit lock claim file could not be created: No space left on device (simulated full disk). The audit is refused and no audit line was written.',
          lockPath,
        );
      }
      final FileSystemEntityType type =
          FileSystemEntity.typeSync(handle.claimPath, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        bool created = false;
        try {
          claim.createSync(exclusive: true);
          created = true;
          if (FileSystemEntity.typeSync(handle.claimPath, followLinks: false) !=
              FileSystemEntityType.file) {
            throw const FileSystemException(
              'Audit lock claim file is not a private regular file',
            );
          }
          claim.writeAsStringSync(handle.token);
        } catch (e) {
          if (created) {
            try {
              if (claim.existsSync() && claim.readAsStringSync().trim().isEmpty) {
                claim.deleteSync();
              }
            } catch (_) {}
          }
          if (FileSystemEntity.typeSync(handle.claimPath, followLinks: false) ==
              FileSystemEntityType.notFound) {
            final String? problem = _auditLockStillCurrentSync(handle);
            if (problem != null) {
              throw FileSystemException(problem, lockPath);
            }
            throw FileSystemException(
              'Audit lock claim file could not be created: $e. The audit is refused and no audit line was written.',
              lockPath,
            );
          }
          continue; // another writer won the race; inspect its claim next
        }
        final String? problem = _auditLockStillCurrentSync(handle);
        if (problem != null) {
          _deleteClaimIfToken(handle);
          throw FileSystemException(problem, lockPath);
        }
        final FileSystemEntityType t2 =
            FileSystemEntity.typeSync(handle.claimPath, followLinks: false);
        String content = '';
        try {
          if (t2 == FileSystemEntityType.file) {
            content = claim.readAsStringSync().trim();
          }
        } catch (_) {}
        if (t2 != FileSystemEntityType.file || content != handle.token) {
          _deleteClaimIfToken(handle);
          throw FileSystemException(
            'Audit lock claim file was replaced while it was taken; the audit is refused and no audit line was written.',
            lockPath,
          );
        }
        return handle;
      }
      if (type == FileSystemEntityType.link) {
        throw FileSystemException(
          'Audit lock claim file is a symbolic link; the audit is refused and no audit line was written.',
          lockPath,
        );
      }
      if (type != FileSystemEntityType.file) {
        throw FileSystemException(
          'Audit lock claim file is not a regular file; the audit is refused and no audit line was written.',
          lockPath,
        );
      }
      int size;
      try {
        size = claim.lengthSync();
      } catch (_) {
        continue;
      }
      if (size <= 0) {
        // A live holder writes its token right after the exclusive create.
        // Wait a short moment for that; a planted empty claim fails closed.
        emptySince ??= DateTime.now().millisecondsSinceEpoch;
        if (DateTime.now().millisecondsSinceEpoch - emptySince > 250) {
          final List<int>? info = _statInfoSync(handle.claimPath);
          if (info == null) continue;
          if (info[2] != myUid) {
            throw FileSystemException(
              'Audit lock claim file is owned by another account; the audit is refused and no audit line was written.',
              lockPath,
            );
          }
          if ((info[5] & 0x5B) != 0) {
            throw FileSystemException(
              'Audit lock claim file has loose permissions; the audit is refused and no audit line was written.',
              lockPath,
            );
          }
          throw FileSystemException(
            info[3] > 1
                ? 'Audit lock claim file is a hard link to another file; the audit is refused and no audit line was written.'
                : 'Audit lock claim file is empty or damaged; the audit is refused and no audit line was written.',
            lockPath,
          );
        }
        if (DateTime.now().millisecondsSinceEpoch >= deadline) {
          throw FileSystemException(
            'Another Nexus process is writing the audit log right now; the audit lock was not taken and no audit line was written. Try again after the other process closes.',
            lockPath,
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
        continue;
      }
      emptySince = null;
      if (size > 512) {
        final List<int>? info = _statInfoSync(handle.claimPath);
        if (info == null) continue;
        if (info[2] != myUid) {
          throw FileSystemException(
            'Audit lock claim file is owned by another account; the audit is refused and no audit line was written.',
            lockPath,
          );
        }
        if ((info[5] & 0x5B) != 0) {
          throw FileSystemException(
            'Audit lock claim file has loose permissions; the audit is refused and no audit line was written.',
            lockPath,
          );
        }
        throw FileSystemException(
          info[3] > 1
              ? 'Audit lock claim file is a hard link to another file; the audit is refused and no audit line was written.'
              : 'Audit lock claim file is empty or damaged; the audit is refused and no audit line was written.',
          lockPath,
        );
      }
      String raw;
      try {
        raw = claim.readAsStringSync().trim();
      } catch (_) {
        if (FileSystemEntity.typeSync(handle.claimPath, followLinks: false) !=
            FileSystemEntityType.file) {
          continue;
        }
        throw FileSystemException(
          'Audit lock claim file is unreadable; the audit is refused and no audit line was written.',
          lockPath,
        );
      }
      List<int>? info;
      if (lastInfo == null || lastRaw != raw || statAge >= 100) {
        info = _statInfoSync(handle.claimPath);
        if (info == null) continue;
        if (info[2] != myUid) {
          throw FileSystemException(
            'Audit lock claim file is owned by another account; the audit is refused and no audit line was written.',
            lockPath,
          );
        }
        if ((info[5] & 0x5B) != 0) {
          throw FileSystemException(
            'Audit lock claim file has loose permissions; the audit is refused and no audit line was written.',
            lockPath,
          );
        }
        lastInfo = info;
        lastRaw = raw;
        statAge = 0;
      } else {
        info = lastInfo;
        statAge++;
      }
      final bool hardLinked = info[3] > 1;
      final ({int pid, String? startTicks})? parsed = _parseClaimToken(raw);
      if (parsed == null) {
        throw FileSystemException(
          hardLinked
              ? 'Audit lock claim file is a hard link to another file; the audit is refused and no audit line was written.'
              : 'Audit lock claim file is empty or damaged; the audit is refused and no audit line was written.',
          lockPath,
        );
      }
      final int otherPid = parsed.pid;
      if (otherPid <= 1) {
        throw FileSystemException(
          'Audit lock claim file is damaged; the audit is refused and no audit line was written.',
          lockPath,
        );
      }
      final bool alive = _claimProcessAlive(otherPid, parsed.startTicks);
      if (hardLinked) {
        if (!alive) {
          throw FileSystemException(
            'Audit lock claim file is a hard link to another file; the audit is refused and no audit line was written.',
            lockPath,
          );
        }
      } else if (!alive) {
        final FileSystemEntityType t2 =
            FileSystemEntity.typeSync(handle.claimPath, followLinks: false);
        final List<int>? info2 = _statInfoSync(handle.claimPath);
        String raw2 = '';
        try {
          raw2 = t2 == FileSystemEntityType.file
              ? claim.readAsStringSync().trim()
              : '';
        } catch (_) {}
        if (t2 == FileSystemEntityType.file &&
            info2 != null &&
            info2[3] == 1 &&
            info2[2] == myUid &&
            (info2[5] & 0x5B) == 0 &&
            raw2 == raw) {
          try {
            claim.deleteSync();
          } catch (_) {}
          if (FileSystemEntity.typeSync(handle.claimPath, followLinks: false) ==
              FileSystemEntityType.notFound) {
            continue;
          }
        }
      }
      if (DateTime.now().millisecondsSinceEpoch >= deadline) {
        throw FileSystemException(
          'Another Nexus process is writing the audit log right now; the audit lock was not taken and no audit line was written. Try again after the other process closes.',
          lockPath,
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  void _deleteClaimIfToken(_AuditLockHandle handle) {
    try {
      final FileSystemEntityType t =
          FileSystemEntity.typeSync(handle.claimPath, followLinks: false);
      if (t != FileSystemEntityType.file) return;
      final List<int>? info = _statInfoSync(handle.claimPath);
      if (info == null || info[3] != 1) return;
      final File c = File(handle.claimPath);
      if (c.readAsStringSync().trim() == handle.token) {
        c.deleteSync();
      }
    } catch (_) {}
  }

  /// A second isolate or store may have appended while this one waited for
  /// the audit lock. Its in-memory audit anchor is stale. Take the newest
  /// persisted anchor before checking the chain, so the new line links to the
  /// real head instead of failing or forking the chain.
  Future<void> _refreshScopeAuditAnchorFromStateFile(File stateFile) async {
    try {
      if (!await stateFile.exists()) return;
      final Object? decoded = jsonDecode(await stateFile.readAsString());
      if (decoded is! Map) return;
      final Object? settings = decoded['settings'];
      if (settings is! Map) return;
      final Object? remote = settings['scopeAudit'];
      if (remote is! Map) return;
      final Map<String, dynamic> mine = _scopeMapMut('scopeAudit');
      for (final String key in <String>['seed', 'head', 'count', 'entries']) {
        if (remote.containsKey(key)) {
          mine[key] = remote[key];
        } else {
          mine.remove(key);
        }
      }
    } catch (_) {}
  }

  void _releaseScopeAuditLockSync(_AuditLockHandle? handle, String lockPath) {
    if (handle != null) {
      _deleteClaimIfToken(handle);
      try {
        handle.raf.unlockSync();
      } catch (_) {}
      try {
        handle.raf.closeSync();
      } catch (_) {}
    } else {
      if (lockPath.isEmpty) return;
    }
  }

  Future<List<String>?> _readScopeAuditAnchorFromStateFile(File stateFile) async {
    try {
      if (!await stateFile.exists()) return null;
      final Object? decoded = jsonDecode(await stateFile.readAsString());
      if (decoded is! Map) return null;
      final Object? settings = decoded['settings'];
      if (settings is! Map) return <String>['', '', '0'];
      final Object? remote = settings['scopeAudit'];
      if (remote is! Map) return <String>['', '', '0'];
      final Object? seed = remote['seed'];
      final Object? head = remote['head'];
      final Object? count = remote['count'];
      if (seed is! String || head is! String || count is! num) return null;
      return <String>[seed, head, '${count.toInt()}'];
    } catch (_) {
      return null;
    }
  }

  /// Latest warning about the audit log file (for example a planted symlink
  /// or an unwritable path). Null when the last write was clean.
  String? get scopeAuditWarning {
    final Object? raw = _scopeMap('scopeAudit')['warning'];
    return raw is String && raw.isNotEmpty ? raw : null;
  }

  void _setScopeAuditWarning(String? warning) {
    if (warning == null) {
      _scopeMapMut('scopeAudit').remove('warning');
    } else {
      _scopeMapMut('scopeAudit')['warning'] = warning;
    }
  }

  static String _auditCanonical(Object? value) {
    if (value is Map) {
      final List<String> keys = value.keys.map((Object? k) => k.toString()).toList()
        ..sort();
      final StringBuffer out = StringBuffer('{');
      for (int i = 0; i < keys.length; i++) {
        if (i > 0) out.write(',');
        out.write(jsonEncode(keys[i]));
        out.write(':');
        out.write(_auditCanonical(value[keys[i]]));
      }
      out.write('}');
      return out.toString();
    }
    if (value is List) {
      return '[${value.map(_auditCanonical).join(',')}]';
    }
    return jsonEncode(value);
  }

  static String _auditHash(String text) {
    final digest = Sha256().toSync().newHashSink();
    digest.add(utf8.encode(text));
    digest.close();
    return digest
        .hashSync()
        .bytes
        .map((int b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  static String _newAuditSeed() {
    final Random rng = Random.secure();
    return List<int>.generate(32, (_) => rng.nextInt(256))
        .map((int b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  String _verifyScopeAuditChainSync(
    File file,
    String seed,
    String head,
    int count,
  ) {
    final FileSystemEntityType type =
        FileSystemEntity.typeSync(file.path, followLinks: false);
    if (type == FileSystemEntityType.link) {
      return 'Audit log file is a symbolic link; the audit refuses to follow it.';
    }
    if (type == FileSystemEntityType.notFound) {
      if (count == 0 && head.isEmpty) return '';
      return 'Audit log file is missing but state says $count sealed lines were written; the log was deleted, shortened, or rolled back.';
    }
    if (type != FileSystemEntityType.file) {
      return 'Audit log file is not a regular file; the audit refuses to use it.';
    }
    final List<int>? info = _statInfoSync(file.path);
    if (info == null) {
      return 'Audit log file could not be checked; the audit refuses to use it.';
    }
    if (info[2] != _currentUidSync()) {
      return 'Audit log file is owned by another account; the audit refuses to use it.';
    }
    if (info[3] > 1) {
      return 'Audit log file is a hard link to another file; the audit refuses to use it.';
    }
    if ((info[5] & 0xFFF) != 0x180) {
      return 'Audit log file has loose or wrong permissions; it must be private (0600). The audit refuses to use it.';
    }
    final List<int> bytes;
    try {
      bytes = file.readAsBytesSync();
    } catch (e) {
      return 'Audit log file could not be read: $e';
    }
    if (bytes.length > 64 * 1024 * 1024) {
      return 'Audit log file is too large; the audit refuses a file over 64 MiB.';
    }
    final String text;
    try {
      text = utf8.decode(bytes);
    } on FormatException {
      return 'Audit log file is not valid UTF-8; it was edited or damaged.';
    }
    final List<String> lines;
    if (text.isEmpty) {
      lines = <String>[];
    } else {
      lines = text.split('\n');
      // A well-formed log ends with exactly one newline. Any other empty
      // entry is a real blank line and is rejected below.
      if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
    }
    if (lines.length != count) {
      return 'Audit log has ${lines.length} lines but $count sealed lines were recorded; the log was shortened, truncated, or lines were added or rolled back.';
    }
    if (lines.isEmpty) {
      return head.isEmpty
          ? ''
          : 'Audit log is empty but a sealed head hash was recorded; the log was truncated or rolled back.';
    }
    if (seed.isEmpty) {
      return 'Audit log has lines but this device has no audit seed; the log may have been copied from another device or written by an older build.';
    }
    String expectedPrev = seed;
    for (int i = 0; i < lines.length; i++) {
      final String line = lines[i];
      if (line.isEmpty) {
        return 'Audit log line ${i + 1} is empty; lines were added or the file was damaged.';
      }
      if (utf8.encode(line).length > 16 * 1024) {
        return 'Audit log line ${i + 1} is too long; the audit refuses a line over 16 KiB.';
      }
      for (int u = 0; u < line.length; u++) {
        final int c = line.codeUnitAt(u);
        if (c < 0x20 || c == 0x7f || c == 0x2028 || c == 0x2029) {
          return 'Audit log line ${i + 1} has a control character; it was edited or damaged.';
        }
      }
      if (jsonHasDuplicateKeys(line)) {
        return 'Audit log line ${i + 1} has duplicate JSON keys; it was edited or damaged.';
      }
      Object? decoded;
      try {
        decoded = jsonDecode(lines[i]);
      } catch (_) {
        return 'Audit log line ${i + 1} is not valid JSON; it was edited or damaged.';
      }
      if (decoded is! Map) {
        return 'Audit log line ${i + 1} is not a JSON object; it was edited or damaged.';
      }
      final Map<String, dynamic> obj = Map<String, dynamic>.from(decoded);
      final Object? prev = obj['prev'];
      final Object? recorded = obj['hash'];
      if (prev is! String) {
        return 'Audit log line ${i + 1} has no link to the line before it; it was edited, inserted, or copied.';
      }
      if (recorded is! String) {
        return 'Audit log line ${i + 1} has no seal hash; it was edited or written by an older build.';
      }
      if (prev != expectedPrev) {
        if (i == 0 && prev != seed) {
          return 'Audit log starts with a different device seed; the log was copied from another device or replaced.';
        }
        return 'Audit log line ${i + 1} is linked to a different line; lines were reordered, inserted, removed, or copied from another log.';
      }
      final Map<String, dynamic> body = Map<String, dynamic>.from(obj)
        ..remove('hash');
      final String computed = _auditHash(_auditCanonical(body));
      if (computed != recorded) {
        return 'Audit log line ${i + 1} was edited: its contents no longer match its seal hash.';
      }
      expectedPrev = recorded;
    }
    if (expectedPrev != head) {
      return 'Audit log does not end at the sealed head hash; the newest line was removed, replaced, or rolled back.';
    }
    return '';
  }

  Future<void> _verifyScopeAuditOnLoad() async {
    final File file = await scopeAuditFile();
    final File mirror = await scopeAuditMirrorFile();
    final File lock = await scopeAuditLockFile();
    final Map<String, dynamic> audit = _scopeMap('scopeAudit');
    final String seed = audit['seed'] is String ? audit['seed'] as String : '';
    final String head = audit['head'] is String ? audit['head'] as String : '';
    final int count = audit['count'] is num ? (audit['count'] as num).toInt() : 0;
    if (seed.isEmpty &&
        FileSystemEntity.typeSync(file.path, followLinks: false) ==
            FileSystemEntityType.notFound &&
        FileSystemEntity.typeSync(mirror.path, followLinks: false) ==
            FileSystemEntityType.notFound) {
      return;
    }
    _AuditLockHandle? lockHandle;
    try {
      lockHandle = await _acquireScopeAuditLock(lock.path,
          auditActive: true, waitForLock: false);
      String reason = _verifyScopeAuditAnchorSync(file, seed, head, count);
      if (reason.isEmpty) {
        reason = _verifyScopeAuditChainSync(file, seed, head, count);
      }
      if (reason.isNotEmpty) {
        _setScopeAuditWarning(reason);
      } else if (scopeAuditWarning != null &&
          !scopeAuditWarning!.contains('symbolic link')) {
        _setScopeAuditWarning(null);
      }
    } catch (e) {
      _setScopeAuditWarning(
        e.toString().contains('symbolic link')
            ? e.toString()
            : e is FormatException
            ? 'Audit anchor file is damaged: ${e.message}'
            : 'Audit log could not be checked: $e',
      );
    } finally {
      _releaseScopeAuditLockSync(lockHandle, lock.path);
    }
  }

  Future<void> _recordScopeAudit({
    required String event,
    required String deviceId,
    required List<PairScope> before,
    required List<PairScope> after,
    required int revision,
    String detail = '',
  }) async {
    final Map<String, dynamic> audit = _scopeMapMut('scopeAudit');
    String seed = audit['seed'] is String ? audit['seed'] as String : '';
    String head = audit['head'] is String ? audit['head'] as String : '';
    int count = audit['count'] is num ? (audit['count'] as num).toInt() : 0;
    _AuditLockHandle? lockHandle;
    try {
      final File file = await scopeAuditFile();
      final File mirror = await scopeAuditMirrorFile();
      final File lock = await scopeAuditLockFile();
      final String parentPath = file.parent.path;
      final String filePath = file.path;
      if (FileSystemEntity.isLinkSync(parentPath)) {
        _setScopeAuditWarning(
          'Audit log folder is a symbolic link; audit file was not written.',
        );
        return;
      }
      await file.parent.create(recursive: true);
      if (FileSystemEntity.isLinkSync(parentPath)) {
        _setScopeAuditWarning(
          'Audit log folder is a symbolic link; audit file was not written.',
        );
        return;
      }
      if (FileSystemEntity.isLinkSync(filePath)) {
        _setScopeAuditWarning(
          'Audit log file is a symbolic link; audit file was not written.',
        );
        return;
      }
      if ((File(parentPath).statSync().mode & 0x80) == 0) {
        _setScopeAuditWarning(
          'Audit log folder is read-only; audit file was not written.',
        );
        return;
      }
      final bool auditActive = seed.isNotEmpty ||
          FileSystemEntity.typeSync(mirror.path, followLinks: false) !=
              FileSystemEntityType.notFound ||
          (file.existsSync() && file.lengthSync() > 0);
      lockHandle = await _acquireScopeAuditLock(lock.path, auditActive: auditActive);
      _scopeAuditLockHeld = true;
      final int holdMs =
          int.tryParse(Platform.environment['NEXUS_R65_HOLD_AFTER_CLAIM_MS'] ?? '') ?? 0;
      if (holdMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: holdMs));
      }
      final File stateFile = _file ?? await _defaultFile();
      await _refreshScopeAuditAnchorFromStateFile(stateFile);
      seed = audit['seed'] is String ? audit['seed'] as String : '';
      head = audit['head'] is String ? audit['head'] as String : '';
      count = audit['count'] is num ? (audit['count'] as num).toInt() : 0;
      final String anchorReason =
          _verifyScopeAuditAnchorSync(file, seed, head, count);
      if (anchorReason.isNotEmpty) {
        _setScopeAuditWarning(
          '$anchorReason New audit lines were not written until the log is repaired.',
        );
        return;
      }
      final String? lockNow = _auditLockStillCurrentSync(lockHandle);
      if (lockNow != null) {
        _setScopeAuditWarning('$lockNow New audit lines were not written.');
        return;
      }
      final List<String>? diskAnchor =
          await _readScopeAuditAnchorFromStateFile(stateFile);
      if (diskAnchor == null ||
          diskAnchor[0] != seed ||
          diskAnchor[1] != head ||
          diskAnchor[2] != '$count') {
        _setScopeAuditWarning(
          'The state audit anchor changed while the audit was running; the audit is refused and no audit line was written.',
        );
        return;
      }
      if (FileSystemEntity.isLinkSync(filePath)) {
        _setScopeAuditWarning(
          'Audit log file is a symbolic link; audit file was not written.',
        );
        return;
      }
      final String oldSeed = seed;
      final String oldHead = head;
      final int oldCount = count;
      if (seed.isEmpty) {
        seed = _newAuditSeed();
        head = '';
        count = 0;
        audit['seed'] = seed;
        audit['head'] = '';
        audit['count'] = 0;
      } else {
        if (FileSystemEntity.typeSync(filePath, followLinks: false) !=
            FileSystemEntityType.notFound) {
          _checkPrivateAuditFileSync(filePath, 'Audit log file');
        }
      }
      final String reason = _verifyScopeAuditChainSync(file, seed, head, count);
      if (reason.isNotEmpty) {
        _setScopeAuditWarning(
          '$reason New audit lines were not written until the log is repaired.',
        );
        return;
      }
      final Map<String, dynamic> body = <String, dynamic>{
        'prev': head.isEmpty ? seed : head,
        'ts': DateTime.now().toUtc().toIso8601String(),
        'event': event,
        'deviceId': deviceId,
        'before': before.map((s) => s.wire).toList(),
        'after': after.map((s) => s.wire).toList(),
        'revision': revision,
        if (detail.isNotEmpty) 'detail': detail,
      };
      final String seal = _auditHash(_auditCanonical(body));
      final Map<String, dynamic> entry = Map<String, dynamic>.from(body)
        ..['hash'] = seal;
      final bool auditExisted = FileSystemEntity.typeSync(
            filePath,
            followLinks: false,
          ) !=
          FileSystemEntityType.notFound;
      final List<int>? infoAtCheck = _statInfoSync(filePath);
      // Round 66 failpoints: simulate lock/folder/hardlink/permission sabotage
      // in the window after the last chain check and before the append.
      final String preAppend =
          Platform.environment['NEXUS_R66_PRE_APPEND'] ?? '';
      if (preAppend.isNotEmpty) {
        try {
          if (preAppend == 'lock_delete') {
            File(lock.path).deleteSync();
          } else if (preAppend == 'lock_swap') {
            File(lock.path).deleteSync();
            File(lock.path).writeAsStringSync('new-lock');
            makePrivatePath(lock.path, mode: '600');
          } else if (preAppend == 'folder_swap') {
            final Directory dir = Directory(parentPath);
            final String moved = '$parentPath.r66-moved';
            if (Directory(moved).existsSync()) {
              Directory(moved).deleteSync(recursive: true);
            }
            dir.renameSync(moved);
            dir.createSync();
            makePrivatePath(dir.path, mode: '700');
          } else if (preAppend == 'file_hardlink') {
            final File victim = File('$filePath.r66-victim');
            victim.writeAsStringSync('keep');
            makePrivatePath(victim.path, mode: '600');
            final String orig = '$filePath.r66-orig';
            if (File(orig).existsSync()) File(orig).deleteSync();
            File(filePath).renameSync(orig);
            final ProcessResult ln = Process.runSync(
              'ln',
              <String>[victim.path, filePath],
            );
            if (ln.exitCode != 0) {
              throw FileSystemException('ln failed', filePath);
            }
          } else if (preAppend == 'file_chmod644') {
            Process.runSync('chmod', <String>['644', filePath]);
          } else if (preAppend == 'file_chmod400') {
            Process.runSync('chmod', <String>['400', filePath]);
          }
        } catch (e) {
          if (preAppend == 'folder_swap') {
            _setScopeAuditWarning(
              'Audit log folder was replaced while the audit was running; the audit is refused and no audit line was written.',
            );
            return;
          }
        }
        final String? lockProblem = _auditLockStillCurrentSync(lockHandle);
        if (lockProblem != null) {
          _setScopeAuditWarning('$lockProblem New audit lines were not written.');
          return;
        }
        final FileSystemEntityType tNow =
            FileSystemEntity.typeSync(filePath, followLinks: false);
        if (tNow == FileSystemEntityType.notFound) {
          _setScopeAuditWarning(
            'Audit log file is missing; it was deleted between checks. New audit lines were not written.',
          );
          return;
        }
        if (tNow != FileSystemEntityType.file) {
          _setScopeAuditWarning(
            'Audit log file is not a private regular file; no audit line was written.',
          );
          return;
        }
        _checkPrivateAuditFileSync(filePath, 'Audit log file');
        final List<int>? fresh = _statInfoSync(filePath);
        if (fresh != null &&
            auditExisted &&
            infoAtCheck != null &&
            (fresh[0] != infoAtCheck[0] || fresh[1] != infoAtCheck[1])) {
          _setScopeAuditWarning(
            'Audit log file was replaced between checks; no audit line was written.',
          );
          return;
        }
      }
      final RandomAccessFile auditRaf;
      try {
        auditRaf = File(filePath).openSync(mode: FileMode.append);
      } catch (e) {
        _setScopeAuditWarning(
          'Audit log file could not be opened for append: $e. New audit lines were not written.',
        );
        return;
      }
      List<int>? openedInfo;
      try {
        if (!auditExisted) {
          makePrivatePath(filePath, mode: '600');
        }
        openedInfo = _statInfoSync(filePath);
        if (openedInfo == null ||
            openedInfo[2] != _currentUidSync() ||
            openedInfo[3] != 1 ||
            (openedInfo[5] & 0xFFF) != 0x180) {
          auditRaf.closeSync();
          _setScopeAuditWarning(
            'Audit log file is not a private regular file; no audit line was written.',
          );
          return;
        }
        final String afterOpen =
            Platform.environment['NEXUS_R66_AFTER_OPEN'] ?? '';
        if (afterOpen == 'file_hardlink') {
          final File victim = File('$filePath.r66-victim2');
          victim.writeAsStringSync('keep');
          makePrivatePath(victim.path, mode: '600');
          final String orig = '$filePath.r66-orig2';
          if (File(orig).existsSync()) File(orig).deleteSync();
          File(filePath).renameSync(orig);
          Process.runSync('ln', <String>[victim.path, filePath]);
        }
        final String? lockOpenProblem = _auditLockStillCurrentSync(lockHandle);
        final List<int>? pathNow = _statInfoSync(filePath);
        final bool sameOpened = pathNow != null &&
            openedInfo != null &&
            pathNow[0] == openedInfo[0] &&
            pathNow[1] == openedInfo[1] &&
            pathNow[3] == 1 &&
            (pathNow[5] & 0xFFF) == 0x180;
        if (lockOpenProblem != null || !sameOpened) {
          auditRaf.closeSync();
          _setScopeAuditWarning(
            '${lockOpenProblem ?? 'Audit log path was replaced while the audit line was being prepared;'} New audit lines were not written.',
          );
          return;
        }
        auditRaf.writeStringSync('${jsonEncode(entry)}\n');
        auditRaf.flushSync();
        auditRaf.closeSync();
      } catch (e) {
        try {
          auditRaf.closeSync();
        } catch (_) {}
        _setScopeAuditWarning('$e New audit line was not written.');
        return;
      }
      if (!auditExisted) {
        makePrivatePath(filePath, mode: '600');
      }
      final String postAppend =
          Platform.environment['NEXUS_R66_AFTER_APPEND'] ?? '';
      if (postAppend == 'chmod644') {
        Process.runSync('chmod', <String>['644', filePath]);
      } else if (postAppend == 'chmod0400') {
        Process.runSync('chmod', <String>['400', filePath]);
      }
      final List<int>? afterWriteInfo = _statInfoSync(filePath);
      final String? lockWriteProblem = _auditLockStillCurrentSync(lockHandle);
      final bool sameAfterWrite = afterWriteInfo != null &&
          openedInfo != null &&
          afterWriteInfo[0] == openedInfo[0] &&
          afterWriteInfo[1] == openedInfo[1];
      final bool privateAfterWrite = afterWriteInfo != null &&
          afterWriteInfo[2] == _currentUidSync() &&
          afterWriteInfo[3] == 1 &&
          (afterWriteInfo[5] & 0xFFF) == 0x180;
      if (lockWriteProblem != null ||
          !sameAfterWrite ||
          !privateAfterWrite) {
        final String why = lockWriteProblem ??
            (!sameAfterWrite
                ? 'Audit log path was replaced while the audit line was being written; '
                : 'Audit log file permissions or owner changed while the audit line was being written; ');
        _setScopeAuditWarning(
          '$why The audit line was written but the anchor was not updated; the audit is blocked until repaired.',
        );
        return;
      }
      final String lockAction =
          Platform.environment['NEXUS_R65_LOCK_ACTION'] ?? '';
      if (lockAction == 'delete') {
        try {
          File(lock.path).deleteSync();
        } catch (_) {}
      } else if (lockAction == 'swap') {
        try {
          File(lock.path).deleteSync();
          File(lock.path).writeAsStringSync('new-lock');
          makePrivatePath(lock.path, mode: '600');
        } catch (_) {}
      }
      final int newCount = count + 1;
      String? afterProblem = _auditLockStillCurrentSync(lockHandle);
      if (afterProblem != null) {
        _setScopeAuditWarning(
          '$afterProblem The audit line was written but the anchor was not updated; the audit is blocked until repaired.',
        );
        return;
      }
      final String chainAfter =
          _verifyScopeAuditChainSync(file, seed, seal, newCount);
      if (chainAfter.isNotEmpty) {
        _setScopeAuditWarning(
          '$chainAfter The audit line was written but the anchor was not updated; the audit is blocked until repaired.',
        );
        return;
      }
      final List<String>? anchorAfter =
          await _readScopeAuditAnchorFromStateFile(stateFile);
      bool mirrorOldOk;
      if (oldSeed.isEmpty) {
        mirrorOldOk = FileSystemEntity.typeSync(mirror.path, followLinks: false) ==
            FileSystemEntityType.notFound;
      } else {
        final List<dynamic> mirrorBefore = _readAuditMirrorSync(mirror.path);
        mirrorOldOk = mirrorBefore[0] == oldSeed &&
            mirrorBefore[1] == oldHead &&
            mirrorBefore[2] == oldCount;
      }
      if (anchorAfter == null ||
          anchorAfter[0] != oldSeed ||
          anchorAfter[1] != oldHead ||
          anchorAfter[2] != '$oldCount' ||
          !mirrorOldOk) {
        _setScopeAuditWarning(
          'Another writer changed the state or audit anchor file while the audit was running; the audit line was written but the anchor was not updated; the audit is blocked until repaired.',
        );
        return;
      }
      try {
        if (Platform.environment['NEXUS_R66_FAIL_MIRROR_WRITE'] == 'enospc') {
          throw const FileSystemException(
            'Audit anchor file could not be written completely: No space left on device (simulated full disk).',
          );
        }
        _writeAuditMirrorSync(mirror.path, seed, seal, newCount);
      } catch (e) {
        _setScopeAuditWarning(
          '$e The audit line was written but the anchor was not updated; the audit is blocked until repaired.',
        );
        return;
      }
      afterProblem = _auditLockStillCurrentSync(lockHandle);
      if (afterProblem != null) {
        _setScopeAuditWarning(
          '$afterProblem The audit anchor file was written but state.json was not updated; the audit is blocked until repaired.',
        );
        return;
      }
      final List<String>? anchorAfterMirror =
          await _readScopeAuditAnchorFromStateFile(stateFile);
      final List<dynamic> mirrorNow = _readAuditMirrorSync(mirror.path);
      final String chainAfterMirror =
          _verifyScopeAuditChainSync(file, seed, seal, newCount);
      if (anchorAfterMirror == null ||
          anchorAfterMirror[0] != oldSeed ||
          anchorAfterMirror[1] != oldHead ||
          anchorAfterMirror[2] != '$oldCount' ||
          mirrorNow[0] != seed ||
          mirrorNow[1] != seal ||
          mirrorNow[2] != newCount ||
          chainAfterMirror.isNotEmpty) {
        _setScopeAuditWarning(
          'Another writer changed the audit files while the anchor was being updated; the audit anchor file was written but state.json was not updated; the audit is blocked until repaired.',
        );
        return;
      }
      final List<dynamic> list = audit['entries'] is List
          ? List<dynamic>.from(audit['entries'] as List)
          : <dynamic>[];
      list.add(entry);
      while (list.length > 200) {
        list.removeAt(0);
      }
      audit['entries'] = list;
      audit['head'] = seal;
      audit['count'] = newCount;
      _setScopeAuditWarning(null);
      // Persist the new anchor while the lock is still held. A waiter must
      // see this anchor (not an old one) when it takes the lock next.
      if (Platform.environment['NEXUS_R66_FAIL_STATE_WRITE'] == 'enospc') {
        _setScopeAuditWarning(
          'The audit line and anchor were written but state.json could not be saved: No space left on device (simulated full disk); the audit is blocked until repaired.',
        );
        return;
      }
      await save();
      final List<String>? savedAnchor =
          await _readScopeAuditAnchorFromStateFile(stateFile);
      if (savedAnchor == null ||
          savedAnchor[0] != seed ||
          savedAnchor[1] != seal ||
          savedAnchor[2] != '$newCount') {
        _setScopeAuditWarning(
          'The audit line and anchor were written but state.json could not be saved; the audit is blocked until repaired.',
        );
        return;
      }
    } catch (e) {
      _setScopeAuditWarning('$e New audit line was not written.');
    } finally {
      _scopeAuditLockHeld = false;
      _releaseScopeAuditLockSync(
        lockHandle,
        lockHandle?.lockPath ?? await scopeAuditLockFile().then((File f) => f.path),
      );
    }
  }

  /// Starts the explicit scope record for a freshly paired device: nothing
  /// ticked, revision 1, and a fresh pairing id that old scope frames cannot
  /// reuse after a device is removed and paired again.
  Future<void> initDeviceScope(
    String deviceId, {
    String? pairingId,
    String source = 'pairing',
  }) async {
    final List<PairScope> before = hasExplicitScope(deviceId)
        ? scopesFor(deviceId)
        : <PairScope>[];
    final String oldPid = pairingIdFor(deviceId);
    // Retire the old pairing id so a re-pair or malicious pair-request cannot
    // reuse it for old scope frames.
    if (oldPid.isNotEmpty) {
      final Map<String, dynamic> retired = _scopeMap('retiredScopePairingIds');
      final List<dynamic> mine = retired[deviceId] is List
          ? List<dynamic>.from(retired[deviceId] as List)
          : <dynamic>[];
      if (!mine.contains(oldPid)) mine.add(oldPid);
      while (mine.length > 64) {
        mine.removeAt(0);
      }
      retired[deviceId] = mine;
      _settings()['retiredScopePairingIds'] = retired;
    }
    final Set<String> used = <String>{
      if (oldPid.isNotEmpty) oldPid,
      ..._scopeMap('scopePairingIds').values.whereType<String>(),
      for (final Object? v in _scopeMap('retiredScopePairingIds').values)
        if (v is List) ...v.whereType<String>(),
    };
    String pid = (pairingId != null && pairingId.isNotEmpty)
        ? pairingId
        : generateDeviceId();
    if (used.contains(pid)) pid = generateDeviceId();
    while (used.contains(pid)) {
      pid = generateDeviceId();
    }
    // A fresh pairing starts clean: no stale local grants, no stale display
    // scope from the old pairing for this device.
    for (final String key in const <String>[
      'devicePermissions',
      'peerPermissions',
      'peerScopes',
      'peerScopeRevisions',
      'pendingRenames',
    ]) {
      final Object? all = (_data['settings'] as Map<String, dynamic>?)?[key];
      if (all is Map) all.remove(deviceId);
    }
    _scopeMapMut('deviceScopes')[deviceId] = <String>[];
    _scopeMapMut('scopeRevisions')[deviceId] = 1;
    _scopeMapMut('scopePairingIds')[deviceId] = pid;
    await _recordScopeAudit(
      event: 'scope.init',
      deviceId: deviceId,
      before: before,
      after: const <PairScope>[],
      revision: 1,
      detail: source,
    );
  }

  Future<void> removeDeviceScope(
    String deviceId, {
    String reason = 'removed',
  }) async {
    final int oldRev = revisionFor(deviceId);
    final List<PairScope> before = scopesFor(deviceId);
    for (final String key in const <String>[
      'devicePermissions',
      'peerPermissions',
      'deviceScopes',
      'scopeRevisions',
      'scopePairingIds',
      'peerScopes',
      'peerScopeRevisions',
      'pendingRenames',
    ]) {
      final Object? all = (_data['settings'] as Map<String, dynamic>?)?[key];
      if (all is Map) all.remove(deviceId);
    }
    await _recordScopeAudit(
      event: 'scope.remove',
      deviceId: deviceId,
      before: before,
      after: const <PairScope>[],
      revision: oldRev,
      detail: reason,
    );
  }

  /// Applies a fresh on-screen scope change. Only the mesh calls this after
  /// the owner tapped Yes; callers cannot pass a closed set without it.
  Future<void> applyScopeChange(
    String deviceId,
    List<PairScope> scopes, {
    required String source,
  }) async {
    final List<PairScope> before = scopesFor(deviceId);
    final int revision = revisionFor(deviceId) + 1;
    _setExplicitScopesRaw(deviceId, scopes);
    _scopeMapMut('scopeRevisions')[deviceId] = revision;
    await _recordScopeAudit(
      event: 'scope.change',
      deviceId: deviceId,
      before: before,
      after: scopes,
      revision: revision,
      detail: source,
    );
  }

  Future<void> recordScopeFrame(
    String deviceId, {
    required String event,
    required List<PairScope> scopes,
    required int revision,
    String detail = '',
  }) async {
    final int local = revisionFor(deviceId);
    final List<PairScope> before = <PairScope>[];
    _scopeMapMut('peerScopes')[deviceId] =
        scopes.map((s) => s.wire).toList();
    _scopeMapMut('peerScopeRevisions')[deviceId] = revision;
    await _recordScopeAudit(
      event: event,
      deviceId: deviceId,
      before: before,
      after: scopes,
      revision: local,
      detail: 'peerRev=$revision $detail',
    );
  }

  Future<void> recordScopeRejection(
    String deviceId,
    String reason, {
    int revision = 0,
  }) async {
    final List<PairScope> current = peerScopesFor(deviceId);
    await _recordScopeAudit(
      event: 'scope.reject',
      deviceId: deviceId,
      before: current,
      after: current,
      revision: localRevisionForAudit(deviceId),
      detail: 'rev=$revision $reason',
    );
  }

  int localRevisionForAudit(String deviceId) => revisionFor(deviceId);

  List<PairScope> peerScopesFor(String deviceId) =>
      parsePairScopesStrict(_scopeMap('peerScopes')[deviceId]) ??
      const <PairScope>[];

  String pendingRenameFor(String deviceId) {
    final Object? raw = _scopeMap('pendingRenames')[deviceId];
    return raw is String ? raw : '';
  }

  void setPendingRename(String deviceId, String name) {
    _scopeMapMut('pendingRenames')[deviceId] = name;
  }

  void clearPendingRename(String deviceId) {
    final Object? all = (_data['settings'] as Map<String, dynamic>?)?['pendingRenames'];
    if (all is Map) all.remove(deviceId);
  }

  int peerScopeRevisionFor(String deviceId) {
    final Object? raw = _scopeMap('peerScopeRevisions')[deviceId];
    return raw is num ? raw.toInt() : 0;
  }

  /// What [deviceId] has granted to *this* device, as last reported by it over
  /// the mesh. Empty until the paired device says otherwise.
  Set<NexusPermission> peerGrants(String deviceId) {
    final Object? all =
        (_data['settings'] as Map<String, dynamic>?)?['peerPermissions'];
    if (all is! Map) return <NexusPermission>{};
    return _permissionSet(all[deviceId]);
  }

  void setPeerGrants(String deviceId, Iterable<NexusPermission> permissions) {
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
      'deviceScopes',
      'scopeRevisions',
      'scopePairingIds',
      'peerScopes',
      'peerScopeRevisions',
      'pendingRenames',
    ]) {
      final Object? all = (_data['settings'] as Map<String, dynamic>?)?[key];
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
    _agentSection()['learned'] = <String, dynamic>{
      for (final MapEntry<String, String> entry in value.entries)
        redactUrlsInText(entry.key): redactUrlsInText(entry.value),
    };
  }

  /// Remembered answers to "which …?" questions, keyed by the argument
  /// (e.g. `media.play.playlist` -> "Chill Mix"). Survives restarts.
  Map<String, dynamic> get agentDefaults => Map<String, dynamic>.from(
    (_data['agent'] as Map<String, dynamic>?)?['defaults'] as Map? ?? const {},
  );

  set agentDefaults(Map<String, dynamic> value) {
    _agentSection()['defaults'] = redactUrlsInValue(value);
  }

  /// Things the user told the assistant about their world ("my wifi
  /// password is nexus"), each with the provenance of where it came from.
  /// Survives restarts, like taught phrases.
  ///
  /// Facts written by an older Nexus were stored as bare strings and had no
  /// provenance; they load as [MemoryOrigin.legacy], which is the honest
  /// answer rather than a guessed "you told me this". Nothing is dropped, and
  /// an entry with no origin is refused rather than accepted.
  List<MemoryFact> get agentFacts {
    final List<MemoryFact> out = <MemoryFact>[];
    for (final Object? raw
        in (_data['agent'] as Map<String, dynamic>?)?['facts'] as List? ??
            const <Object?>[]) {
      try {
        out.add(MemoryFact.fromJson(raw));
      } catch (_) {
        // A corrupt fact row is skipped; the rest of the vault still loads.
      }
    }
    return out;
  }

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
    _agentSection()['profileUserName'] = value == null
        ? null
        : redactUrlsInText(value);
  }

  /// The assistant's name as synced from a paired device — same role as
  /// [profileUserName].
  String? get profileAssistantName =>
      (_data['agent'] as Map<String, dynamic>?)?['profileAssistantName']
          as String?;

  set profileAssistantName(String? value) {
    _agentSection()['profileAssistantName'] = value == null
        ? null
        : redactUrlsInText(value);
  }

  /// Promises the assistant made to say something back later ("remind me to
  /// take out the trash at 8"), one JSON line each. Survives restarts, so a
  /// reminder set before quitting still fires after launching again.
  List<String> get agentReminders => List<String>.from(
    (_data['agent'] as Map<String, dynamic>?)?['reminders'] as List? ??
        const [],
  );

  set agentReminders(List<String> value) {
    _agentSection()['reminders'] = <String>[
      for (final String line in value) redactUrlsInText(line),
    ];
  }

  /// Observed real actions with local times, one JSON line each — the history
  /// routines are detected from and the honest answer to "what time did I …
  /// last time?". Survives restarts with the rest of the device memory.
  List<String> get routineHistory => List<String>.from(
    (_data['agent'] as Map<String, dynamic>?)?['routineHistory'] as List? ??
        const [],
  );

  set routineHistory(List<String> value) {
    _agentSection()['routineHistory'] = <String>[
      for (final String line in value) redactUrlsInText(line),
    ];
  }

  /// Named routines found on this device (and adopted from paired devices),
  /// one JSON line each. Shared over the mesh like other patterns.
  List<String> get agentRoutines => List<String>.from(
    (_data['agent'] as Map<String, dynamic>?)?['routines'] as List? ?? const [],
  );

  set agentRoutines(List<String> value) {
    _agentSection()['routines'] = <String>[
      for (final String line in value) redactUrlsInText(line),
    ];
  }

  /// Facts, reminders and routines a paired device shared that still wait for
  /// the phone owner's yes. Kept across restarts so a share that arrives while
  /// the app is closed is shown on the next open, never silently adopted.
  List<SyncOffer> get pendingSyncOffers {
    final Object? agent = _data['agent'];
    final Object? rawList = agent is Map ? agent['pendingSync'] : null;
    if (rawList is! List) return <SyncOffer>[];
    final List<SyncOffer> out = <SyncOffer>[];
    final Set<String> ids = <String>{};
    for (final Object? raw in rawList) {
      if (out.length >= 500) break;
      if (SyncOffer.fromJson(raw) case final SyncOffer offer
          when ids.add(offer.id)) {
        out.add(offer);
      }
    }
    return out;
  }

  set pendingSyncOffers(List<SyncOffer> value) {
    _agentSection()['pendingSync'] = <Object?>[
      for (final SyncOffer offer in value) offer.toJson(),
    ];
  }

  /// Content keys from paired devices that already produced an approval card
  /// (adopted or dismissed). Kept so a replayed share cannot bring the same
  /// card back after a restart. Bounded by the caller.
  Map<String, String> get agentSyncSeen {
    final Object? agent = _data['agent'];
    final Object? raw = agent is Map ? agent['syncSeen'] : null;
    if (raw is! Map) return <String, String>{};
    final Map<String, String> out = <String, String>{};
    for (final MapEntry<Object?, Object?> entry in raw.entries) {
      if (out.length >= 2000) break;
      final Object? key = entry.key;
      final Object? value = entry.value;
      if (key is String && key.isNotEmpty && value is String && value.isNotEmpty) {
        out[key] = value;
      }
    }
    return out;
  }

  set agentSyncSeen(Map<String, String> value) {
    _agentSection()['syncSeen'] = Map<String, dynamic>.of(value);
  }

  Map<String, dynamic> _agentSection() =>
      _data.putIfAbsent('agent', () => <String, dynamic>{})
          as Map<String, dynamic>;

  /// Deletes everything the assistant remembered across restarts: taught
  /// phrases, remembered defaults, facts, provenance, reminders, routines,
  /// routine history, synced profile names, pending sync offers and the seen
  /// set. Privacy's Delete everything calls this beside the vault and chats.
  Future<void> clearAgentMemory() async {
    _data.remove('agent');
    await save();
  }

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

  /// Removes legacy plaintext transfer tokens from all paired rows. The
  /// secure store keeps them under `SecureSecrets.keyPeerTransferTokens`.
  void scrubPairedTransferTokens() {
    final Object? list = _data['paired'];
    if (list is List) {
      for (final Object? row in list) {
        if (row is Map) {
          final Object? token = row['transferToken'];
          if (token is String &&
              token.trim().isNotEmpty &&
              row['code'] == token) {
            // Very old rows stored the same transfer token in `code` too.
            row.remove('code');
          }
          row.remove('transferToken');
        }
      }
    }
  }

  /// Removes any legacy plain pairing secret from every paired row. The
  /// secure, Keystore-backed map is the only place it is kept.
  void scrubPairedPairingSecrets() {
    final Object? list = _data['paired'];
    if (list is List) {
      for (final Object? row in list) {
        if (row is Map) row.remove('pairingSecret');
      }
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
    // A forgotten device's pending shares must not survive to be approved.
    final Map<String, dynamic> agent = _agentSection();
    if (agent['pendingSync'] is List) {
      agent['pendingSync'] = <Object?>[
        for (final Object? raw in agent['pendingSync'] as List)
          if (SyncOffer.fromJson(raw) case final SyncOffer offer
              when offer.peerId != deviceId)
            offer.toJson(),
      ];
    }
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
    if (!isValidDeviceId(id) || address.trim().isEmpty || port <= 0 || port > 65535) {
      return;
    }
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
    final list = _data.putIfAbsent(
      'recentFetched',
      () => <Map<String, dynamic>>[],
    ) as List;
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
    // A save killed mid-write leaves a half-written temp beside the real file.
    // Startup is before any writer is running, so it is safe to discard.
    try {
      final File stale = File('${_file!.path}.tmp');
      if (await stale.exists()) await stale.delete();
    } catch (_) {}
    if (await _file!.exists()) {
      try {
        final text = await _file!.readAsString();
        final Object? decoded = jsonDecode(text);
        _data = decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
        _sanitizeLoaded();
        await _verifyScopeAuditOnLoad();
      } catch (_) {
        // A corrupted store must never brick the app — start fresh but keep
        // the file around so the user can inspect it.
        _data = {};
      }
    }
  }

  /// Keeps the valid parts of a half-corrupt state file and drops fields whose
  /// type would make a getter throw. A fuzzed settings block must not crash
  /// launch, and a valid paired list beside it must survive.
  void _sanitizeLoaded() {
    final Object? identity = _data['identity'];
    if (identity is! Map ||
        identity['id'] is! String ||
        !isValidDeviceId(identity['id'] as String) ||
        identity['name'] is! String) {
      _data.remove('identity');
    } else if (identity['platform'] != null &&
        identity['platform'] is! String) {
      final Map<String, dynamic> clean = Map<String, dynamic>.from(identity)
        ..remove('platform');
      _data['identity'] = clean;
    }
    final Object? settings = _data['settings'];
    if (settings is! Map) {
      _data.remove('settings');
    } else {
      final Map<String, dynamic> s = Map<String, dynamic>.from(settings);
      const Set<String> boolKeys = <String>{
        'clipboardSync',
        'chatSyncEnabled',
        'broadcastDiscovery',
        'irohReach',
        'splitLabEnabled',
        'pairingEnabled',
        'fileShare',
        'notificationShare',
        'locationShare',
        'autoUpdate',
        'alwaysMerge',
        'locationReminders',
        'voiceInput',
        'wakeWord',
        'backgroundListen',
        'batteryExemptionAsked',
      };
      const Set<String> numKeys = <String>{
        'port',
        'bridgePort',
        'irohFixedPort',
        'gatewayPort',
      };
      const Set<String> stringKeys = <String>{
        'bridgeToken',
        'splitLabLastGate',
        'gatewayToken',
        'fileSort',
        'fileLayout',
      };
      const Set<String> mapKeys = <String>{
        'agentPolicy',
        'devicePermissions',
        'peerPermissions',
        'controlPaths',
      };
      s.removeWhere((String key, Object? value) {
        if (key.startsWith('place:')) return value is! Map;
        if (boolKeys.contains(key)) return value is! bool;
        if (numKeys.contains(key)) return value is! num;
        if (stringKeys.contains(key)) return value is! String;
        if (mapKeys.contains(key)) {
          if (value is! Map) return true;
          if (key == 'controlPaths') {
            return value.values.any((Object? v) => v is! Map);
          }
          if (key == 'agentPolicy') {
            return value.values.any((Object? v) => v is! String);
          }
          return false;
        }
        // Unknown keys are kept: a newer build may have written them.
        return false;
      });
      if (s['controlPaths'] is Map) {
        final Map<String, dynamic> paths = Map<String, dynamic>.from(
          s['controlPaths'] as Map,
        );
        s['controlPaths'] = <String, dynamic>{
          for (final MapEntry<String, dynamic> e in paths.entries)
            if (e.value is Map)
              e.key: Map<String, dynamic>.from(e.value as Map),
        };
      }
      _data['settings'] = s;
    }
    final Object? agent = _data['agent'];
    if (agent is! Map) {
      _data.remove('agent');
    } else {
      final Map<String, dynamic> a = Map<String, dynamic>.from(agent);
      const Set<String> mapKeys = <String>{
        'learned',
        'defaults',
        'syncSeen',
      };
      const Set<String> listKeys = <String>{
        'facts',
        'reminders',
        'routineHistory',
        'routines',
        'provenance',
        'pendingSync',
      };
      const Set<String> stringKeys = <String>{
        'profileUserName',
        'profileAssistantName',
      };
      a.removeWhere((String key, Object? value) {
        if (mapKeys.contains(key)) return value is! Map;
        if (listKeys.contains(key)) return value is! List;
        if (stringKeys.contains(key)) return value is! String;
        return false;
      });
      if (a['syncSeen'] is Map) {
        final int now = DateTime.now().millisecondsSinceEpoch;
        final Map<String, dynamic> clean = <String, dynamic>{};
        for (final MapEntry<Object?, Object?> entry
            in (a['syncSeen'] as Map).entries) {
          if (clean.length >= 2000) break;
          final Object? key = entry.key;
          final Object? value = entry.value;
          if (key is! String || key.isEmpty || value is! String) continue;
          final int? stamp = int.tryParse(value);
          // Round 18 wrote the marker "1"; a missing/old marker is treated as
          // seen now so an upgraded store cannot evict young entries at once.
          clean[key] = (stamp != null && stamp >= 1000000000000)
              ? value
              : now.toString();
        }
        a['syncSeen'] = clean;
      }
      if (a['pendingSync'] is List) {
        final List<Object?> clean = <Object?>[];
        final Set<String> ids = <String>{};
        for (final Object? raw in a['pendingSync'] as List) {
          if (clean.length >= 500) break;
          final SyncOffer? offer = SyncOffer.fromJson(raw);
          if (offer != null && ids.add(offer.id)) {
            clean.add(offer.toJson());
          }
        }
        a['pendingSync'] = clean;
      }
      _data['agent'] = redactUrlsInValue(a);
    }
    final Object? paired = _data['paired'];
    if (paired is! List) {
      _data.remove('paired');
    } else {
      _data['paired'] = <Map<String, dynamic>>[
        for (final Object? row in paired)
          if (row is Map<String, dynamic> && row['id'] is String) row,
      ];
    }
    for (final String key in const <String>[
      'serialDevices',
      'neighbors',
      'recentFetched',
    ]) {
      final Object? list = _data[key];
      if (list is! List) _data.remove(key);
    }
  }

  /// Saves are chained so concurrent calls never write the same `.tmp` path
  /// at the same time. The old code raced: a second save could write the
  /// temp file while the first was renaming it, and the first's rename then
  /// deleted the second's file mid-write — failing the whole save.
  Future<void> _saveChain = Future<void>.value();
  int _lastSavedStateLen = -1;
  int _lastSavedStateMtime = -1;

  /// Persistence is best-effort: a failed write is logged and swallowed,
  /// never thrown at callers (settings toggles and the assistant save with
  /// `unawaited(...)` — an error here would become an unhandled async
  /// exception and could take the app down). The chain stays clean so the
  /// next save always retries.
  Future<void> save() async {
    if (_scopeAuditLockHeld) {
      await _saveNow();
      return;
    }
    try {
      final File stateFile = _file ?? await _defaultFile();
      final File auditFile = File(
        '${stateFile.parent.path}${Platform.pathSeparator}scope_audit.jsonl',
      );
      final File mirrorFile = File(
        '${stateFile.parent.path}${Platform.pathSeparator}scope_audit.mirror.json',
      );
      final File lockFile = File(
        '${stateFile.parent.path}${Platform.pathSeparator}scope_audit.lock',
      );
      final Map<String, dynamic> audit = _scopeMap('scopeAudit');
      final String seed = audit['seed'] is String ? audit['seed'] as String : '';
      final bool auditActive = seed.isNotEmpty ||
          FileSystemEntity.typeSync(mirrorFile.path, followLinks: false) !=
              FileSystemEntityType.notFound ||
          (auditFile.existsSync() && auditFile.lengthSync() > 0);
      if (!auditActive) {
        await _saveNow();
        return;
      }
      // A scope-audit append in another isolate/process is short and publishes
      // its new anchor under the claim lock. If that claim is present, skip this
      // ordinary save instead of racing its stale anchor over the new one.
      final FileSystemEntityType claimType = FileSystemEntity.typeSync(
        '${lockFile.path}.claim',
        followLinks: false,
      );
      if (claimType != FileSystemEntityType.notFound) {
        debugPrint(
          'NEXUS store: save skipped while audit lock is busy (claim present)',
        );
        return;
      }
      int diskLen = -1;
      int diskMtime = -1;
      try {
        final FileStat st = stateFile.statSync();
        diskLen = st.size;
        diskMtime = st.modified.microsecondsSinceEpoch;
      } catch (_) {}
      if (diskLen != _lastSavedStateLen || diskMtime != _lastSavedStateMtime) {
        await _refreshScopeAuditAnchorFromStateFile(stateFile);
      }
      await _saveNow();
    } catch (e) {
      // Never overwrite a newer audit anchor with a stale snapshot when the
      // lock cannot be taken. Saves stay best-effort like before.
      debugPrint('NEXUS store: save skipped while audit lock is busy (${e.runtimeType})');
    }
  }

  Future<void> _saveNow() async {
    if (_data['agent'] is Map && (_data['agent'] as Map).isEmpty) {
      _data.remove('agent');
    }
    final file = _file ??= await _defaultFile();
    final run = _saveChain.then((_) => _writeTo(file));
    // The chain must never hold an error, or every later save would be
    // skipped; callers still see failures through `run`.
    _saveChain = run.catchError((_) {});
    try {
      await run;
    } catch (e) {
      debugPrint('NEXUS store: save failed (${e.runtimeType})');
    }
  }

  Future<void> _writeTo(File file) async {
    await file.parent.create(recursive: true);
    makePrivatePath(file.parent.path, mode: '700');
    final tmp = File('${file.path}.tmp');
    final Map<String, dynamic> snapshot = Map<String, dynamic>.from(_data);
    final Object? identity = snapshot['identity'];
    if (identity is! Map ||
        identity['id'] is! String ||
        !isValidDeviceId(identity['id'] as String)) {
      snapshot.remove('identity');
    }
    try {
      await tmp.writeAsString(jsonEncode(snapshot), flush: true);
      makePrivatePath(tmp.path);
      if (Platform.environment['NEXUS_R66_FAIL_STATE_RENAME'] == 'eacces') {
        throw FileSystemException(
          'Path rename failed: Permission denied (simulated EACCES)',
          file.path,
        );
      }
      await tmp.rename(file.path);
      makePrivatePath(file.path);
      try {
        final FileStat st = file.statSync();
        _lastSavedStateLen = st.size;
        _lastSavedStateMtime = st.modified.microsecondsSinceEpoch;
      } catch (_) {}
    } catch (e) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      rethrow;
    }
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

class _AuditLockHandle {
  _AuditLockHandle({
    required this.raf,
    required this.lockPath,
    required this.claimPath,
    required this.token,
    required this.lockIdentity,
    required this.folderIdentity,
  });

  final RandomAccessFile raf;
  final String lockPath;
  final String claimPath;
  final String token;
  final String lockIdentity;
  final String folderIdentity;
}
