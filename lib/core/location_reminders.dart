// Location reminders: "remind me when I get to X", and "remind me to buy milk".
//
// One file on purpose: the model, the arrival logic, and the bridge that arms
// the phone's own fences. A reminder has two targets:
//
// - a **place** the user named, with its coordinates and a circle;
// - a **task** with no coordinates: "buy milk" plus a kind of shop. Nexus
//   searches for shops of that kind near the phone (see shop_search.dart),
//   keeps the nearest three, and fences each of them. Walking into any one
//   rings one notification.
//
// The fences are the platform's (Android proximity alerts, iOS region
// monitoring), so an arrival still fires with Nexus closed. The pure logic
// ([distanceMeters], [checkArrival], the cache rule) is what the tests drive.
//
// The only network use is the shop search, and only for a task reminder: the
// query goes to OpenStreetMap's public services (Overpass, then Nominatim) with
// no account and no key. A place reminder never touches the network, and nothing
// about the user is sent with either.
import 'dart:async';

import 'package:flutter/services.dart' show MethodChannel;

import 'geo_distance.dart';
import 'shop_kinds.dart';
import 'shop_search.dart';

export 'geo_distance.dart' show distanceMeters, earthRadiusM;
export 'shop_kinds.dart' show ShopKind, kShopKinds, shopKindById;
export 'shop_search.dart' show Shop, ShopSearch;

/// What one position check decided.
class ArrivalCheck {
  const ArrivalCheck({required this.inside, required this.fire});

  /// Whether the fix is inside any circle of the reminder now. The caller
  /// keeps this and hands it back as `wasInside`, so one arrival fires once.
  final bool inside;

  /// Whether this is a new arrival that should fire: inside now, outside
  /// before, and not already done.
  final bool fire;
}

/// Decides an arrival for [reminder] at ([lat], [lng]) — inside any of its
/// circles.
///
/// A fire is an *enter*: crossing into the circle. Standing still inside it is
/// not a new arrival, which is why [wasInside] is an argument rather than a
/// field kept inside this file. A repeat reminder fires again after the user
/// leaves and comes back; a one-shot one is done after its first fire.
ArrivalCheck checkArrival(
  LocationReminder reminder, {
  required double lat,
  required double lng,
  required bool wasInside,
}) {
  final inside = reminder.fences.any(
    (fence) =>
        distanceMeters(fence.lat, fence.lng, lat, lng) <= reminder.radiusM,
  );
  final fire = inside && !wasInside && !reminder.isDone;
  return ArrivalCheck(inside: inside, fire: fire);
}

/// One circle the platform arms: a named place, or one shop of a task.
class ReminderFence {
  const ReminderFence({
    required this.id,
    required this.lat,
    required this.lng,
    required this.label,
  });

  /// The reminder's own id for a place, or `<reminder>#<shop>` for a task, so
  /// one fire can be traced back to the reminder it belongs to.
  final String id;
  final double lat;
  final double lng;

  /// What the notification calls this circle: the place name, or the shop.
  final String label;
}

/// What a reminder waits for.
enum ReminderTarget {
  /// A place the user named and placed on the map.
  place,

  /// A kind of shop near the phone: the user named no place.
  shop,
}

/// One reminder tied to a place, or to the shops near the phone.
///
/// [fired] is the one-shot mark: it stays set so the list can say "done" and
/// the fences can be dropped. A repeat reminder never sets it; its last
/// arrival is written to [lastFiredAt] instead, and its fences stay armed.
class LocationReminder {
  /// The default circle around a place, and around each shop of a task.
  /// 150 m covers a shop and its doorway without firing across the street.
  static const double defaultRadiusM = 150;

  /// The smallest circle the app offers: below this a normal GPS wobble
  /// could fire before the user is there.
  static const double minRadiusM = 50;

  /// The largest circle the app offers. Past this "arriving" loses meaning.
  static const double maxRadiusM = 5000;

  /// How far around the phone a task looks for shops.
  static const double searchRadiusM = 2000;

  /// How far the phone may move before the shop list is searched again.
  static const double moveRefreshM = 500;

  /// How old a shop list may be before it is searched again.
  static const Duration cacheMaxAge = Duration(hours: 24);

  final String id;
  final String title;
  final String note;

  /// For a place: its name. For a task: the kind's label, so a row always has
  /// a place to name.
  final String placeName;

  final ReminderTarget target;

  /// The kind of shop a task waits for; null for a place reminder.
  final ShopKind? shopKind;

  /// The nearest shops found for a task, already sorted and capped at three.
  /// Empty until the first search succeeds.
  final List<Shop> shops;

  /// When [shops] was last searched. Null until then.
  final DateTime? searchedAt;

  /// For a place: its centre. For a task: the fix the shop search used, so
  /// the "has the phone moved" rule has a point to measure from. Zero until
  /// the first search.
  final double lat;
  final double lng;

  final double radiusM;

  /// True for "every time I arrive", false for "the next time".
  final bool repeat;

  /// The one-shot mark: this reminder already rang.
  final bool fired;

  /// When a repeat reminder last rang. Null until its first arrival.
  final DateTime? lastFiredAt;

  const LocationReminder({
    required this.id,
    required this.title,
    this.note = '',
    required this.placeName,
    this.target = ReminderTarget.place,
    this.shopKind,
    this.shops = const [],
    this.searchedAt,
    required this.lat,
    required this.lng,
    this.radiusM = defaultRadiusM,
    this.repeat = false,
    this.fired = false,
    this.lastFiredAt,
  });

  /// A new reminder for a place, with a stable, time-ordered id. The id is the
  /// fence's request code on the platform, so it must not come from a
  /// re-seeded hash.
  factory LocationReminder.create({
    required String title,
    String note = '',
    required String placeName,
    required double lat,
    required double lng,
    double radiusM = defaultRadiusM,
    bool repeat = false,
  }) {
    return LocationReminder(
      id: 'lr-${DateTime.now().microsecondsSinceEpoch}',
      title: title.trim(),
      note: note.trim(),
      placeName: placeName.trim(),
      lat: lat,
      lng: lng,
      radiusM: clampRadius(radiusM),
      repeat: repeat,
    );
  }

  /// A new reminder for shops of one kind near the phone. No coordinates: the
  /// shops arrive from the first search.
  factory LocationReminder.createTask({
    required String title,
    String note = '',
    required ShopKind kind,
    double radiusM = defaultRadiusM,
    bool repeat = false,
  }) {
    return LocationReminder(
      id: 'lr-${DateTime.now().microsecondsSinceEpoch}',
      title: title.trim(),
      note: note.trim(),
      placeName: kind.label,
      target: ReminderTarget.shop,
      shopKind: kind,
      lat: 0,
      lng: 0,
      radiusM: clampRadius(radiusM),
      repeat: repeat,
    );
  }

  /// Keeps a typed or handed radius inside what the app can honour.
  static double clampRadius(double radiusM) {
    if (radiusM.isNaN) return defaultRadiusM;
    return radiusM.clamp(minRadiusM, maxRadiusM).toDouble();
  }

  bool get isTask => target == ReminderTarget.shop;

  /// A one-shot reminder after its fire: spent, and finished in the list.
  /// A repeat reminder is never done — [markArrived] is its mark.
  bool get isDone => fired && !repeat;

  /// Whether this reminder still waits for an arrival.
  bool get isPending => !isDone;

  bool get hasNote => note.trim().isNotEmpty;

  /// "Every arrival" or "Next arrival", the words the list shows.
  String get repeatLabel => repeat ? 'Every arrival' : 'Next arrival';

  /// The notification's one line. A task says what to do, in the user's own
  /// words; a place says they have arrived.
  String get message {
    if (!isTask) return 'You arrived at $placeName.';
    final task = title.trim();
    if (task.toLowerCase().startsWith('you need')) return '$task.';
    return 'You need to $task.';
  }

  /// The circles to arm. A place has one; a task has one per shop found.
  List<ReminderFence> get fences {
    if (!isTask) {
      return [ReminderFence(id: id, lat: lat, lng: lng, label: placeName)];
    }
    return [
      for (final shop in shops)
        ReminderFence(
          id: '$id#${shop.id}',
          lat: shop.lat,
          lng: shop.lng,
          label: shop.name,
        ),
    ];
  }

  /// The reminder a fence id belongs to: a place's id is its own, a task's is
  /// everything before the `#`.
  static String reminderIdForFence(String fenceId) => fenceId.split('#').first;

  /// Whether a task's shop list must be searched again.
  ///
  /// A task with no shops always needs one. After that, the answer is reused
  /// until the phone has moved more than [moveRefreshM] from where the search
  /// was made, or the answer is older than [cacheMaxAge]. No fix means the
  /// phone cannot search, not that the cached shops are wrong: they stay
  /// armed.
  bool needsShopSearch({
    required (double, double)? fix,
    required DateTime now,
  }) {
    if (!isTask || isDone) return false;
    if (shops.isEmpty || searchedAt == null) return true;
    if (now.difference(searchedAt!) > cacheMaxAge) return true;
    if (fix == null) return false;
    return distanceMeters(lat, lng, fix.$1, fix.$2) > moveRefreshM;
  }

  /// The copy a successful search leaves behind: the nearest three shops, the
  /// fix they were measured from, and the search time.
  LocationReminder withShops(
    Iterable<Shop> found, {
    required (double, double) fix,
    required DateTime at,
    int limit = 3,
  }) {
    final sorted = found.toList()
      ..sort(
        (a, b) => distanceMeters(
          fix.$1,
          fix.$2,
          a.lat,
          a.lng,
        ).compareTo(distanceMeters(fix.$1, fix.$2, b.lat, b.lng)),
      );
    return _copy(
      shops: sorted.take(limit).toList(),
      lat: fix.$1,
      lng: fix.$2,
      searchedAt: at,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'note': note,
    'placeName': placeName,
    'target': isTask ? 'shop' : 'place',
    if (shopKind != null) 'shopKind': shopKind!.id,
    if (shops.isNotEmpty) 'shops': [for (final shop in shops) shop.toJson()],
    if (searchedAt != null) 'searchedAt': searchedAt!.toIso8601String(),
    'lat': lat,
    'lng': lng,
    'radiusM': radiusM,
    'repeat': repeat,
    'fired': fired,
    if (lastFiredAt != null) 'lastFiredAt': lastFiredAt!.toIso8601String(),
  };

  /// A torn or foreign line never breaks a location reminder.
  ///
  /// A place with no centre is refused: a fence nowhere is worse than none. A
  /// task needs a known kind, and a kind this build no longer has is refused
  /// the same way. An old line written before [title] existed is read from
  /// `what`, so an upgrade keeps the user's reminders.
  static LocationReminder? fromJson(Map<String, dynamic>? data) {
    if (data == null) return null;
    try {
      final id = data['id']?.toString();
      final title = (data['title'] ?? data['what'])?.toString();
      if (id == null || id.isEmpty || title == null || title.trim().isEmpty) {
        return null;
      }
      final kind = shopKindById(data['shopKind']?.toString());
      final isTask = data['target'] == 'shop' || kind != null;
      final lat = (data['lat'] as num?)?.toDouble() ?? 0;
      final lng = (data['lng'] as num?)?.toDouble() ?? 0;
      final placeName = (data['placeName'] ?? data['whereQuery'])?.toString();
      if (!isTask && (placeName == null || lat == 0 && lng == 0)) {
        return null;
      }
      if (isTask && kind == null) return null;
      final shops = <Shop>[];
      final rawShops = data['shops'];
      if (rawShops is List) {
        for (final raw in rawShops) {
          if (raw is! Map) continue;
          final shop = Shop.fromJson(Map<String, dynamic>.from(raw));
          if (shop != null) shops.add(shop);
        }
      }
      final rawRadius = (data['radiusM'] as num?)?.toDouble();
      return LocationReminder(
        id: id,
        title: title,
        note: data['note']?.toString() ?? '',
        placeName: placeName ?? kind?.label ?? 'Shop',
        target: isTask ? ReminderTarget.shop : ReminderTarget.place,
        shopKind: isTask ? kind : null,
        shops: isTask ? shops : const [],
        searchedAt: DateTime.tryParse(data['searchedAt']?.toString() ?? ''),
        lat: lat,
        lng: lng,
        radiusM: rawRadius == null ? defaultRadiusM : clampRadius(rawRadius),
        repeat: data['repeat'] == true,
        fired: data['fired'] == true,
        lastFiredAt: DateTime.tryParse(data['lastFiredAt']?.toString() ?? ''),
      );
    } catch (_) {
      return null;
    }
  }

  /// The spent copy, for a one-shot reminder. Its fences leave with it.
  LocationReminder markFired() => _copy(fired: true);

  /// The arrival mark, for a repeat reminder: still armed, and the list can
  /// say when it last rang.
  LocationReminder markArrived(DateTime at) =>
      _copy(lastFiredAt: at, fired: false);

  /// The copy an arrival leaves behind: spent when one-shot, marked when
  /// repeating. One owner, so the app and the assistant settle a fire the
  /// same way.
  LocationReminder settle(DateTime at) =>
      repeat ? markArrived(at) : markFired();

  LocationReminder _copy({
    bool? fired,
    DateTime? lastFiredAt,
    List<Shop>? shops,
    double? lat,
    double? lng,
    DateTime? searchedAt,
  }) => LocationReminder(
    id: id,
    title: title,
    note: note,
    placeName: placeName,
    target: target,
    shopKind: shopKind,
    shops: shops ?? this.shops,
    searchedAt: searchedAt ?? this.searchedAt,
    lat: lat ?? this.lat,
    lng: lng ?? this.lng,
    radiusM: radiusM,
    repeat: repeat,
    fired: fired ?? this.fired,
    lastFiredAt: lastFiredAt ?? this.lastFiredAt,
  );
}

/// The device's current fix, best-effort and silent off Android and iOS —
/// null means "unknown", and nothing fails on it.
typedef CurrentFix = Future<(double, double)?> Function();

/// Reads the fix through the `dev.nexus.nexus/location` channel:
/// {ok, lat, lon}, or null when there is no bridge, no permission, or no fix
/// yet.
Future<(double, double)?> deviceFix({MethodChannel? channel}) async {
  try {
    final raw =
        await (channel ?? const MethodChannel('dev.nexus.nexus/location'))
            .invokeMapMethod<String, dynamic>('currentLocation');
    final lat = (raw?['lat'] as num?)?.toDouble();
    final lng =
        (raw?['lon'] as num?)?.toDouble() ?? (raw?['lng'] as num?)?.toDouble();
    if (raw?['ok'] == true && lat != null && lng != null) {
      return (lat, lng);
    }
    return null;
  } catch (_) {
    return null;
  }
}

/// Arms the platform's fences behind every pending reminder, through the
/// `dev.nexus.nexus/location` channel.
///
/// A place reminder is one fence. A task is one fence per shop it found, all
/// posting under one notification id, so three shops give one notification.
/// Sync is idempotent: fencing the same id replaces its fence, and ids that
/// left the pending set are removed, so a deleted or spent reminder cannot
/// ring.
class LocationGeofences {
  LocationGeofences({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('dev.nexus.nexus/location');

  final MethodChannel _channel;

  /// Fence ids synced to the platform.
  final Set<String> _synced = {};

  /// One stable notification id per reminder, shared by every shop fence and
  /// the in-app message — computed in Dart so both sides agree without a
  /// round trip.
  ///
  /// Stable ON PURPOSE (DJB2, not [String.hashCode]): the platform matches
  /// fences by the request code derived from this id, and Dart's hash is
  /// re-seeded every launch. A re-seeded id orphans yesterday's fence — it
  /// keeps firing beside today's, and no removal by id can ever match it
  /// again.
  static int notificationId(String id) {
    var hash = 5381;
    for (final unit in id.codeUnits) {
      hash = ((hash << 5) + hash + unit) & 0x7fffffff;
    }
    return hash;
  }

  /// Hands every pending reminder's fences to the platform and removes fences
  /// whose reminders are gone or done.
  Future<void> sync(Iterable<LocationReminder> reminders) async {
    final pending =
        <String, ({LocationReminder reminder, ReminderFence fence})>{};
    for (final reminder in reminders) {
      if (!reminder.isPending) continue;
      for (final fence in reminder.fences) {
        pending[fence.id] = (reminder: reminder, fence: fence);
      }
    }
    final stale = _synced.where((id) => !pending.containsKey(id)).toList();
    await removeIds(stale);
    if (pending.isEmpty) return;
    _synced.addAll(pending.keys);
    await _call('syncLocationGeofences', {
      'fences': [
        for (final entry in pending.values)
          {
            'id': entry.fence.id,
            'notificationId': notificationId(entry.reminder.id),
            'lat': entry.fence.lat,
            'lng': entry.fence.lng,
            'radiusM': entry.reminder.radiusM,
            'title': entry.reminder.title,
            'message': entry.reminder.message,
            'note': entry.reminder.note,
            'placeName': entry.fence.label,
            'repeat': entry.reminder.repeat,
          },
      ],
    });
  }

  /// Fence ids the platform fired while Dart was not looking. Reading clears
  /// the native set — each fire is collected exactly once.
  Future<List<String>> takeFiredIds() async {
    try {
      final raw = await _channel.invokeMethod<dynamic>('takeFiredLocationIds');
      if (raw is List) return [for (final id in raw) id.toString()];
      return const [];
    } catch (_) {
      return const [];
    }
  }

  /// Drops fences by id — spent ones, deleted ones, and fires the store never
  /// held.
  Future<void> removeIds(List<String> ids) async {
    if (ids.isEmpty) return;
    _synced.removeAll(ids);
    await _call('removeLocationGeofences', {'ids': ids});
  }

  /// Forgets everything without touching the platform: the owner was
  /// disposed and no fence state may linger past it.
  void reset() => _synced.clear();

  Future<void> _call(String method, Map<String, dynamic> args) async {
    try {
      await _channel.invokeMethod<void>(method, args);
    } catch (_) {
      // No bridge, no fence — the reminder stays stored, unfired.
    }
  }
}

/// Adds a reminder from the assistant, behind the capability gate, and
/// answers in one sentence.
///
/// A place needs its coordinates — the app resolves no names over the
/// network. A task needs only its words: the kind of shop is chosen here (or
/// given by the model), the shops are searched around the phone's fix, and the
/// nearest three are fenced. A failed search still persists the task: the
/// screen retries it, and the answer says what happened.
class LocationReminderSetup {
  LocationReminderSetup({
    LocationGeofences? geofences,
    ShopSearch? search,
    CurrentFix? currentFix,
  }) : _geofences = geofences ?? LocationGeofences(),
       _search = search ?? PublicShopSearch(),
       _currentFix = currentFix ?? deviceFix;

  final LocationGeofences _geofences;
  final ShopSearch _search;
  final CurrentFix _currentFix;

  /// A reminder for a place the user named, with coordinates.
  Future<String> register({
    required bool allowed,
    required String title,
    required String place,
    double? lat,
    double? lng,
    String note = '',
    double radiusM = LocationReminder.defaultRadiusM,
    bool repeat = false,
    required void Function(LocationReminder reminder) onPersist,
    required Iterable<LocationReminder> known,
  }) async {
    final task = title.trim();
    if (task.isEmpty) return 'What should I remind you about?';
    final name = place.trim();
    if (name.isEmpty) {
      return 'Which place should remind you to $task? Name it, and I will '
          'need its location too.';
    }
    if (!allowed) return _offMessage;
    if (lat == null || lng == null || lat.isNaN || lng.isNaN) {
      return 'I cannot look up “$name” — place reminders never send anything '
          'to a map. Ask the user to add it on the Location reminders screen, '
          'where they can enter the place.';
    }
    final reminder = LocationReminder.create(
      title: task,
      note: note,
      placeName: name,
      lat: lat,
      lng: lng,
      radiusM: radiusM,
      repeat: repeat,
    );
    onPersist(reminder);
    await _sync([...known, reminder]);
    return 'I will remind you to $task when you arrive at $name.';
  }

  /// A reminder for a kind of shop near the phone: "remind me to buy milk".
  ///
  /// [kind] is the model's choice when it made one; otherwise the words pick
  /// the kind. Either way the answer names the kind, because the user never
  /// chose it.
  Future<String> registerTask({
    required bool allowed,
    required String title,
    String note = '',
    ShopKind? kind,
    double radiusM = LocationReminder.defaultRadiusM,
    bool repeat = false,
    required void Function(LocationReminder reminder) onPersist,
    required Iterable<LocationReminder> known,
  }) async {
    final task = title.trim();
    if (task.isEmpty) return 'What should I remind you about?';
    if (!allowed) return _offMessage;
    final suggestion = kind == null
        ? shopKindForTask(task)
        : ShopKindSuggestion(kind, null);
    final picked = suggestion.kind;
    var reminder = LocationReminder.createTask(
      title: task,
      note: note,
      kind: picked,
      radiusM: radiusM,
      repeat: repeat,
    );

    final fix = await _currentFix();
    if (fix == null) {
      onPersist(reminder);
      await _sync([...known, reminder]);
      return 'I saved “$task” for a ${picked.label.toLowerCase()}, but I do '
          'not know where you are yet. Open the phone once with location on, '
          'and I will find the nearest ones.';
    }

    final found = await _search.search(
      picked,
      lat: fix.$1,
      lng: fix.$2,
      radiusM: LocationReminder.searchRadiusM,
    );
    final pickedLine = 'I picked ${picked.label.toLowerCase()} for it.';
    if (found == null) {
      onPersist(reminder);
      await _sync([...known, reminder]);
      return 'I saved “$task”, but the shop search has no connection right '
          'now, so nothing is armed yet. $pickedLine Open Location reminders '
          'when you have a signal and I will try again.';
    }
    if (found.isEmpty) {
      onPersist(reminder);
      await _sync([...known, reminder]);
      return 'I found no ${picked.label.toLowerCase()} within 2 km, so '
          '“$task” is saved but not armed. $pickedLine';
    }

    reminder = reminder.withShops(found, fix: fix, at: DateTime.now());
    onPersist(reminder);
    await _sync([...known, reminder]);
    final count = reminder.shops.length;
    final shopsWord = count == 1 ? 'shop' : 'shops';
    return 'I will remind you to $task at the nearest $count $shopsWord near '
        'you. $pickedLine';
  }

  static const String _offMessage =
      'Location reminders are off — the user has not turned them on yet. Ask '
      'them to open Settings › Location reminders and add it there.';

  Future<void> _sync(Iterable<LocationReminder> reminders) async {
    // The persisted copy may already sit in the known list: fence by id, so
    // each fence is armed exactly once either way.
    await _geofences.sync(
      {for (final reminder in reminders) reminder.id: reminder}.values,
    );
  }
}
