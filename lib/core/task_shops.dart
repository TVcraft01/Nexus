// Keeping a task reminder's shop list fresh.
//
// The rule lives in one place because two owners need it: the Location
// reminders screen (while it is open) and the assistant's own poll. A task is
// searched again when it has no shops, when the phone has moved more than
// 500 m from where the last search was made, or when the answer is over a day
// old. A failed search keeps every fence already armed; the retry gap stops a
// screen left open from knocking on a public service every twenty seconds.
import 'location_reminders.dart';
import 'shop_search.dart';

/// What one refresh pass did.
class TaskShopRefresh {
  const TaskShopRefresh({
    required this.reminders,
    required this.searched,
    this.message,
  });

  /// The reminders, with the ones that were searched replaced. Same ids.
  final List<LocationReminder> reminders;

  /// How many task reminders got a new shop list.
  final int searched;

  /// The one line the screen shows when a search could not be made, or found
  /// nothing. Null when everything that needed a search worked.
  final String? message;

  bool get changed => searched > 0;
}

class TaskShopRefresher {
  TaskShopRefresher({ShopSearch? search, CurrentFix? currentFix})
    : _search = search ?? OverpassShopSearch(),
      _currentFix = currentFix ?? deviceFix;

  final ShopSearch _search;
  final CurrentFix _currentFix;

  /// When each task last asked. In memory on purpose: a relaunch is a new
  /// chance to reach the network, and nothing about an attempt needs saving.
  final Map<String, DateTime> _lastAttempt = {};

  /// How long a failed search waits before asking again.
  static const Duration retryGap = Duration(minutes: 5);

  /// Refreshes every task that needs it, and leaves the rest untouched.
  ///
  /// One fix is read for the whole pass: the phone has not moved between two
  /// loops of the same tick. A search that fails stops the pass — the network
  /// is down, and the next task would only wait for the same timeout.
  Future<TaskShopRefresh> refresh(
    Iterable<LocationReminder> reminders, {
    DateTime? at,
  }) async {
    final now = at ?? DateTime.now();
    final byId = {for (final reminder in reminders) reminder.id: reminder};
    final wanted = [
      for (final reminder in reminders)
        if (reminder.isTask && reminder.isPending) reminder,
    ];
    if (wanted.isEmpty) {
      return TaskShopRefresh(reminders: byId.values.toList(), searched: 0);
    }

    final fix = await _currentFix();
    var searched = 0;
    String? message;

    for (final reminder in wanted) {
      if (!reminder.needsShopSearch(fix: fix, now: now)) continue;
      final attempt = _lastAttempt[reminder.id];
      if (attempt != null && now.difference(attempt) < retryGap) continue;
      if (fix == null) {
        message =
            'Nexus does not know where you are yet, so it could not look for '
            'shops. The shops already saved stay armed.';
        break;
      }
      _lastAttempt[reminder.id] = now;
      final found = await _search.search(
        reminder.shopKind!,
        lat: fix.$1,
        lng: fix.$2,
        radiusM: LocationReminder.searchRadiusM,
      );
      if (found == null) {
        message =
            'No connection to the shop map. Nothing new was searched; the '
            'shops already saved stay armed.';
        break;
      }
      if (found.isEmpty) {
        message =
            'No ${reminder.shopKind!.label.toLowerCase()} within 2 km. Nexus '
            'will look again when you move.';
        continue;
      }
      byId[reminder.id] = reminder.withShops(found, fix: fix, at: now);
      searched++;
      message = null;
    }

    return TaskShopRefresh(
      reminders: byId.values.toList(),
      searched: searched,
      message: message,
    );
  }
}
