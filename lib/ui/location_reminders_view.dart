import 'dart:async';

import 'package:flutter/cupertino.dart'
    show
        CupertinoNavigationBar,
        CupertinoPageRoute,
        CupertinoPageScaffold,
        CupertinoSlider;
import 'package:flutter/material.dart';

import '../core/location_access.dart';
import '../core/location_reminders.dart';
import '../core/shop_kinds.dart';
import '../core/shop_search.dart';
import '../core/task_shops.dart';
import '../mesh/mesh_service.dart';
import 'components/nexus_ui.dart';
import 'theme.dart';

/// Location reminders: the list, and the way to add one.
///
/// Two kinds of reminder live here. A **place** is a spot the user typed, with
/// a circle around it. A **task** is a job with no place — "buy milk" — which
/// searches OpenStreetMap for the nearest supermarkets and fences the closest
/// three. Both kinds are stored on this phone and fenced on this phone; the
/// task search is the only network call, and it needs no account and no key.
///
/// The in-app check covers what a fence cannot report: a reminder saved while
/// the user is already standing inside its circle, and a task whose shop list
/// has gone stale because the phone moved.
class LocationRemindersView extends StatefulWidget {
  const LocationRemindersView({
    super.key,
    required this.mesh,
    this.shopSearch,
    this.currentFix,
  });

  final MeshService mesh;

  /// The shop search, injected by tests. The product uses the public
  /// Overpass servers, then Nominatim.
  final ShopSearch? shopSearch;

  /// The fix reader, injected by tests. The product reads the platform.
  final CurrentFix? currentFix;

  /// Opens the screen from Settings, in iOS chrome.
  static Future<void> open(BuildContext context, MeshService mesh) {
    return Navigator.of(context).push(
      CupertinoPageRoute<void>(
        builder: (_) => LocationRemindersView(mesh: mesh),
      ),
    );
  }

  @override
  State<LocationRemindersView> createState() => _LocationRemindersViewState();
}

class _LocationRemindersViewState extends State<LocationRemindersView> {
  final List<LocationReminder> _reminders = [];
  final LocationGeofences _geofences = LocationGeofences();

  /// Whether the last position check put a reminder inside one of its
  /// circles. The check needs this to fire on the edge only, never every tick.
  final Map<String, bool> _inside = {};

  /// The shop search and the cache rule, shared with the assistant: a task is
  /// searched again when the phone moved 500 m or the answer is a day old.
  late final TaskShopRefresher _refresher = TaskShopRefresher(
    search: widget.shopSearch,
    currentFix: widget.currentFix,
  );

  /// The in-app check, while the screen is open. Twenty seconds is the same
  /// cadence the assistant polls the platform's fired list with; the fence
  /// covers everything that happens with the screen closed.
  Timer? _poll;
  bool _checking = false;

  /// The last in-app arrival, said on the page. The system notification is
  /// the fence's job; a second one while this screen is open would be noise.
  String? _arrival;

  /// What the shop map said when it could not answer. Cleared by a search
  /// that works.
  String? _searchError;

  MeshService get mesh => widget.mesh;

  @override
  void initState() {
    super.initState();
    _reminders.addAll(
      mesh.store.placeReminders
          .map(LocationReminder.fromJson)
          .whereType<LocationReminder>(),
    );
    unawaited(_tick());
    _poll = Timer.periodic(
      const Duration(seconds: 20),
      (_) => unawaited(_tick()),
    );
  }

  @override
  void dispose() {
    _poll?.cancel();
    _geofences.reset();
    super.dispose();
  }

  Future<void> _tick() async {
    await _refreshTaskShops();
    await _checkArrivals();
  }

  /// Refreshes the shop list of every task that needs it: none found yet, the
  /// phone moved more than 500 m, or the answer is over a day old.
  ///
  /// A search that cannot reach the map changes nothing. The fences already
  /// armed stay armed, and the screen says why nothing new was found.
  Future<void> _refreshTaskShops() async {
    if (_reminders.every((r) => !r.isTask || !r.isPending)) return;
    final outcome = await _refresher.refresh(_reminders);
    if (!mounted) return;
    if (outcome.changed) {
      _reminders
        ..clear()
        ..addAll(outcome.reminders);
      for (final reminder in outcome.reminders) {
        mesh.store.updatePlaceReminder(reminder.toJson());
      }
      await mesh.store.save();
      await _geofences.sync(_reminders);
    }
    if (outcome.message != null) {
      setState(() => _searchError = outcome.message);
    } else if (outcome.changed) {
      setState(() => _searchError = null);
    }
  }

  /// Checks the phone's own position against every pending circle.
  ///
  /// A fire here marks the reminder the same way a platform fire does, and
  /// says it on screen because the user is looking at the app. The system
  /// notification is the fence's job; posting a second one while this screen
  /// is open would be noise.
  Future<void> _checkArrivals() async {
    if (_checking || _reminders.isEmpty) return;
    _checking = true;
    try {
      final fix = await (widget.currentFix ?? deviceFix)();
      if (fix == null || !mounted) return;
      var changed = false;
      final announced = <String>[];
      for (var i = 0; i < _reminders.length; i++) {
        final reminder = _reminders[i];
        final check = checkArrival(
          reminder,
          lat: fix.$1,
          lng: fix.$2,
          wasInside: _inside[reminder.id] ?? false,
        );
        _inside[reminder.id] = check.inside;
        if (!check.fire) continue;
        final settled = reminder.settle(DateTime.now());
        _reminders[i] = settled;
        if (settled.repeat) {
          mesh.store.markPlaceReminderArrived(settled.id, DateTime.now());
        } else {
          mesh.store.markPlaceReminderFired(settled.id);
        }
        announced.add(reminder.message);
        changed = true;
      }
      if (!changed) return;
      await mesh.store.save();
      await _geofences.sync(_reminders);
      if (!mounted) return;
      setState(() => _arrival = announced.join(' '));
    } finally {
      _checking = false;
    }
  }

  Future<void> _add() async {
    final first = _reminders.isEmpty;
    final reminder = await Navigator.of(context).push<LocationReminder>(
      CupertinoPageRoute(
        builder: (_) => _AddLocationReminderPage(
          askPermission: first ? ReminderLocation.requestAlways : null,
        ),
      ),
    );
    if (reminder == null || !mounted) return;
    setState(() => _reminders.add(reminder));
    mesh.store.addPlaceReminder(reminder.toJson());
    // A reminder saved is the capability in use: the assistant's tool reads
    // this switch, and the user has already granted the permission to save.
    mesh.store.locationReminders = true;
    // The search starts before the store write is awaited: a task with no
    // shops is useless, and the write is not what makes it work. Both run in
    // the background, in that order.
    unawaited(_tick());
    unawaited(mesh.store.save());
    unawaited(_geofences.sync(_reminders));
  }

  Future<void> _delete(LocationReminder reminder) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete reminder?'),
        content: Text(
          '“${reminder.title}” will stop reminding you. This cannot be '
          'undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _reminders.removeWhere((r) => r.id == reminder.id);
      _inside.remove(reminder.id);
    });
    mesh.store.removePlaceReminder(reminder.id);
    await mesh.store.save();
    // A task has one fence per shop, so the list is synced rather than one id
    // removed: whatever left the pending set leaves the platform.
    await _geofences.sync(_reminders);
  }

  @override
  Widget build(BuildContext context) {
    final palette = NexusPalette.of(context);
    return CupertinoPageScaffold(
      backgroundColor: palette.bg,
      navigationBar: CupertinoNavigationBar(
        backgroundColor: palette.surface.withValues(alpha: 0.82),
        border: Border(
          bottom: BorderSide(color: palette.separator, width: 0.5),
        ),
        middle: const Text('Location reminders'),
      ),
      // The page holds buttons and fields, which paint on a Material surface;
      // the scaffold above is Cupertino's, so the one transparent Material
      // here is what gives them ink without drawing a second background.
      child: Material(
        type: MaterialType.transparency,
        child: NexusPage(
          pinnedBottom: SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _add,
              icon: const Icon(Icons.add_location_alt_outlined, size: 20),
              label: const Text('Add reminder'),
            ),
          ),
          children: [
            const NexusPageHeader(
              title: 'Location reminders',
              subtitle: 'A place you pick, or the shops near you.',
            ),
            if (_arrival != null) ...[
              NexusGroup(
                highlighted: true,
                children: [
                  NexusRow(
                    title: 'Arrived',
                    subtitle: _arrival,
                    leading: Icon(
                      Icons.check_circle_outline_rounded,
                      size: 20,
                      color: palette.success,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: NexusSpace.md),
            ],
            if (_searchError != null) ...[
              NexusGroup(
                children: [
                  NexusRow(
                    title: 'Shops not updated',
                    subtitle: _searchError,
                    leading: Icon(
                      Icons.cloud_off_outlined,
                      size: 20,
                      color: palette.warning,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: NexusSpace.md),
            ],
            if (_reminders.isEmpty)
              NexusEmptyState(
                icon: Icons.place_outlined,
                title: 'No place reminders yet',
                message:
                    'Add a place you will walk into, or a task like "buy milk" '
                    'and let Nexus find the shops.',
              )
            else
              NexusGroup(
                children: [
                  for (final reminder in _reminders)
                    NexusRow(
                      title: reminder.title,
                      subtitle: _subtitle(reminder),
                      semanticLabel:
                          '${reminder.title}. ${_subtitle(reminder)}',
                      leading: Icon(
                        _leadingIcon(reminder),
                        size: 20,
                        color: reminder.isDone
                            ? palette.success
                            : palette.textSecondary,
                      ),
                      trailing: IconButton(
                        tooltip: 'Delete ${reminder.title}',
                        onPressed: () => _delete(reminder),
                        icon: Icon(
                          Icons.delete_outline_rounded,
                          size: 20,
                          color: palette.textSecondary,
                        ),
                      ),
                    ),
                ],
              ),
            const SizedBox(height: NexusSpace.md),
            Text(
              'Places stay on this phone. A task asks OpenStreetMap for the '
              'nearest shops; there is no account and no key.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }

  IconData _leadingIcon(LocationReminder reminder) {
    if (reminder.isDone) return Icons.check_circle_outline_rounded;
    return reminder.isTask ? Icons.shopping_bag_outlined : Icons.place_outlined;
  }

  String _subtitle(LocationReminder reminder) {
    final parts = <String>[];
    if (reminder.isTask) {
      parts.add(reminder.shopKind?.label ?? 'Shop');
      parts.add(
        reminder.shops.isEmpty
            ? 'No shops yet'
            : reminder.shops.map((shop) => shop.name).join(', '),
      );
    } else {
      parts.add(reminder.placeName);
    }
    parts.add('${reminder.radiusM.round()} m');
    parts.add(reminder.isDone ? 'Done' : reminder.repeatLabel);
    if (reminder.hasNote) parts.add(reminder.note);
    return parts.join(' · ');
  }
}

/// The form behind the screen's one button.
///
/// A pushed page, not a sheet: the fields need the keyboard and the page has
/// room for the shop-kind picker. Save is the pinned action; the reason for
/// the permission is stated above the fields, before the system dialog can
/// appear.
class _AddLocationReminderPage extends StatefulWidget {
  const _AddLocationReminderPage({this.askPermission});

  /// The one-time permission ask, supplied when this is the first reminder.
  /// Null once location has already been allowed: asking again would be a
  /// dialog the user has already answered.
  final Future<LocationPermissionResult> Function()? askPermission;

  @override
  State<_AddLocationReminderPage> createState() =>
      _AddLocationReminderPageState();
}

class _AddLocationReminderPageState extends State<_AddLocationReminderPage> {
  final _title = TextEditingController();
  final _note = TextEditingController();
  final _place = TextEditingController();
  final _lat = TextEditingController();
  final _lng = TextEditingController();

  ReminderTarget _target = ReminderTarget.shop;
  ShopKind _kind = kShopKinds.first;
  double _radiusM = LocationReminder.defaultRadiusM;
  bool _repeat = false;
  bool _saving = false;
  String? _error;
  String? _permissionMessage;

  @override
  void dispose() {
    for (final controller in [_title, _note, _place, _lat, _lng]) {
      controller.dispose();
    }
    super.dispose();
  }

  /// Saves, but only after the phone may watch for the arrival.
  ///
  /// The first save asks once. A denial keeps the form filled in and shows
  /// why, with the system settings page one tap away; nothing is stored that
  /// could never fire.
  Future<void> _save() async {
    if (_saving) return;
    final title = _title.text.trim();
    final place = _place.text.trim();
    final lat = double.tryParse(_lat.text.trim().replaceAll(',', '.'));
    final lng = double.tryParse(_lng.text.trim().replaceAll(',', '.'));
    final problem = _validate(title: title, place: place, lat: lat, lng: lng);
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    setState(() {
      _error = null;
      _saving = true;
    });
    final ask = widget.askPermission;
    if (ask != null) {
      final result = await ask();
      if (!mounted) return;
      if (!result.granted) {
        setState(() {
          _saving = false;
          _permissionMessage = result.message;
        });
        return;
      }
    }
    if (!mounted) return;
    Navigator.pop(
      context,
      _target == ReminderTarget.shop
          ? LocationReminder.createTask(
              title: title,
              note: _note.text,
              kind: _kind,
              radiusM: _radiusM,
              repeat: _repeat,
            )
          : LocationReminder.create(
              title: title,
              note: _note.text,
              placeName: place,
              lat: lat!,
              lng: lng!,
              radiusM: _radiusM,
              repeat: _repeat,
            ),
    );
  }

  String? _validate({
    required String title,
    required String place,
    required double? lat,
    required double? lng,
  }) {
    if (title.isEmpty) return 'Give the reminder a title.';
    if (_target == ReminderTarget.shop) return null;
    if (place.isEmpty) return 'Name the place, so the reminder says where.';
    if (lat == null || lat < -90 || lat > 90) {
      return 'Latitude must be a number between -90 and 90.';
    }
    if (lng == null || lng < -180 || lng > 180) {
      return 'Longitude must be a number between -180 and 180.';
    }
    return null;
  }

  Future<void> _chooseKind() async {
    final chosen = await showNexusSheet<ShopKind>(
      context: context,
      builder: (context, controller) {
        final palette = NexusPalette.of(context);
        return ListView(
          controller: controller,
          padding: const EdgeInsets.all(NexusSpace.lg),
          children: [
            Text(
              'Kind of shop',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: NexusSpace.xs),
            Text(
              'Nexus finds the nearest ones when you save.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: NexusSpace.md),
            NexusGroup(
              children: [
                for (final kind in kShopKinds)
                  NexusRow(
                    title: kind.label,
                    trailing: kind.id == _kind.id
                        ? Icon(
                            Icons.check_rounded,
                            size: 20,
                            color: palette.accent,
                          )
                        : null,
                    onTap: () => Navigator.pop(context, kind),
                  ),
              ],
            ),
          ],
        );
      },
    );
    if (chosen != null && mounted) setState(() => _kind = chosen);
  }

  @override
  Widget build(BuildContext context) {
    final palette = NexusPalette.of(context);
    final theme = Theme.of(context);
    final isTask = _target == ReminderTarget.shop;
    return CupertinoPageScaffold(
      backgroundColor: palette.bg,
      navigationBar: CupertinoNavigationBar(
        backgroundColor: palette.surface.withValues(alpha: 0.82),
        border: Border(
          bottom: BorderSide(color: palette.separator, width: 0.5),
        ),
        middle: const Text('New reminder'),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: NexusPage(
          pinnedBottom: SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: _saving ? null : _save,
              child: Text(_saving ? 'Saving…' : 'Save reminder'),
            ),
          ),
          children: [
            const NexusPageHeader(
              title: 'New reminder',
              subtitle: 'A place, or a kind of shop near you.',
            ),
            // The reason the next dialog will appear, said before it does.
            Padding(
              padding: const EdgeInsets.only(bottom: NexusSpace.lg),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.location_on_outlined,
                    size: 18,
                    color: palette.textSecondary,
                  ),
                  const SizedBox(width: NexusSpace.sm),
                  Expanded(
                    child: Text(
                      ReminderLocation.reason,
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                ],
              ),
            ),
            NexusGroup(
              children: [
                NexusRow(
                  title: 'Shops near me',
                  subtitle: 'Say what to buy; Nexus finds the shops.',
                  trailing: !isTask
                      ? null
                      : Icon(
                          Icons.check_rounded,
                          size: 20,
                          color: palette.accent,
                        ),
                  onTap: () => setState(() => _target = ReminderTarget.shop),
                ),
                NexusRow(
                  title: 'A place I pick',
                  subtitle: 'A spot with a circle around it.',
                  trailing: isTask
                      ? null
                      : Icon(
                          Icons.check_rounded,
                          size: 20,
                          color: palette.accent,
                        ),
                  onTap: () => setState(() => _target = ReminderTarget.place),
                ),
              ],
            ),
            const SizedBox(height: NexusSpace.md),
            _field(
              controller: _title,
              label: 'Title',
              hint: isTask ? 'Buy milk' : 'Pick up milk',
              textInputAction: TextInputAction.next,
            ),
            const SizedBox(height: NexusSpace.md),
            _field(
              controller: _note,
              label: 'Note (optional)',
              hint: 'The one on the corner',
              textInputAction: TextInputAction.next,
            ),
            if (isTask) ...[
              const SizedBox(height: NexusSpace.md),
              NexusGroup(
                children: [
                  NexusRow(
                    title: 'Kind of shop',
                    subtitle: _kind.label,
                    chevron: true,
                    onTap: _chooseKind,
                  ),
                ],
              ),
              const SizedBox(height: NexusSpace.sm),
              Text(
                'Nexus asks OpenStreetMap for the nearest ${_kind.label.toLowerCase()} '
                'shops within 2 km, and keeps the closest three.',
                style: theme.textTheme.bodySmall,
              ),
            ] else ...[
              const SizedBox(height: NexusSpace.md),
              _field(
                controller: _place,
                label: 'Place',
                hint: 'Corner shop, High Street',
                textInputAction: TextInputAction.next,
              ),
              const SizedBox(height: NexusSpace.md),
              Row(
                children: [
                  Expanded(
                    child: _field(
                      controller: _lat,
                      label: 'Latitude',
                      hint: '51.5074',
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                        signed: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: NexusSpace.md),
                  Expanded(
                    child: _field(
                      controller: _lng,
                      label: 'Longitude',
                      hint: '-0.1278',
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                        signed: true,
                      ),
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: NexusSpace.lg),
            Text(
              isTask ? 'Circle around each shop' : 'Circle around the place',
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: NexusSpace.xxs),
            Text(
              '${_radiusM.round()} m. Nexus tells you when you cross into it.',
              style: theme.textTheme.bodySmall,
            ),
            CupertinoSlider(
              value: _radiusM,
              min: LocationReminder.minRadiusM,
              max: LocationReminder.maxRadiusM,
              divisions: 99,
              activeColor: palette.accent,
              onChanged: (value) => setState(() => _radiusM = value),
            ),
            const SizedBox(height: NexusSpace.md),
            NexusGroup(
              children: [
                NexusSwitchRow(
                  title: 'Every arrival',
                  subtitle:
                      'On repeats each time you get there. Off rings once.',
                  value: _repeat,
                  onChanged: (value) => setState(() => _repeat = value),
                ),
              ],
            ),
            if (_permissionMessage != null) ...[
              const SizedBox(height: NexusSpace.lg),
              Container(
                padding: const EdgeInsets.all(NexusSpace.lg),
                decoration: BoxDecoration(
                  color: palette.surface,
                  borderRadius: NexusRadius.card,
                  border: Border.all(color: palette.separator),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(_permissionMessage!, style: theme.textTheme.bodySmall),
                    const SizedBox(height: NexusSpace.md),
                    OutlinedButton(
                      onPressed: ReminderLocation.openAppSettings,
                      child: const Text('Open settings'),
                    ),
                  ],
                ),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: NexusSpace.lg),
              Text(
                _error!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: palette.danger,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _field({
    required TextEditingController controller,
    required String label,
    required String hint,
    TextInputType? keyboardType,
    TextInputAction? textInputAction,
  }) {
    return TextField(
      controller: controller,
      keyboardType: keyboardType,
      textInputAction: textInputAction,
      style: Theme.of(context).textTheme.bodyLarge,
      decoration: InputDecoration(labelText: label, hintText: hint),
    );
  }
}
