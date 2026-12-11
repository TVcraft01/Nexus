// What went wrong on this device, kept where the owner can read it.
//
// The app already knows when something fails — a job that could not run, a
// permission the system refused, a paired device that went away, an exception
// the framework caught — and until now each of those ended in a snack bar that
// was gone in four seconds, or in a `debugPrint` nobody sees on a phone. This
// file is the one record of them: newest first, capped so it cannot grow
// without limit, and written in the user's words rather than a stack trace.
//
// Two rules shape it:
//   * A sentence, not a trace. `sentence` is what the person is told; `detail`
//     is the technical line, and it is only read when they tap for it.
//   * A way out, not a dead end. Every entry says what the person can do next
//     — try again, open the setting that fixes it, or copy the detail to send
//     on. An entry with nothing to offer says `FailureAction.none`.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show ChangeNotifier, visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

import 'frame_safe_notify.dart';
import 'incognito.dart';

/// What the row can offer as its one next step.
enum FailureAction {
  /// The same thing can be tried again, unchanged.
  retry,

  /// A setting or permission stands in the way, and the system page that holds
  /// it can be opened.
  openSettings,

  /// The detail is what a person needs to send on — copied, not retyped.
  copy,

  /// Nothing can be done from here; the sentence says enough.
  none,
}

/// One failure, as the log keeps it.
class FailureEntry {
  const FailureEntry({
    required this.time,
    required this.tool,
    required this.sentence,
    required this.detail,
    this.action = FailureAction.none,
    this.actionLabel,
  });

  /// When it happened, on this device's clock.
  final DateTime time;

  /// The tool or area, in the app's own words: "Clipboard", "Pairing",
  /// "Reminders". Shown as a label, never as an id.
  final String tool;

  /// What happened, in one plain sentence.
  final String sentence;

  /// The technical line — the error's own words. Behind one tap, never on the
  /// face of the row.
  final String detail;

  final FailureAction action;

  /// The text of the action button, when the caller wants its own words.
  final String? actionLabel;

  Map<String, dynamic> toJson() => <String, dynamic>{
    't': time.toIso8601String(),
    'tool': tool,
    'sentence': sentence,
    'detail': detail,
    'action': action.name,
    if (actionLabel != null) 'actionLabel': actionLabel,
  };

  /// Reads one entry back. A stored entry that cannot be read is dropped by the
  /// caller rather than drawn as a half-empty row.
  static FailureEntry? fromJson(Map<String, dynamic> json) {
    final DateTime? time = DateTime.tryParse(json['t']?.toString() ?? '');
    final String tool = json['tool']?.toString() ?? '';
    final String sentence = json['sentence']?.toString() ?? '';
    if (time == null || sentence.isEmpty) return null;
    return FailureEntry(
      time: time,
      tool: tool.isEmpty ? 'Nexus' : tool,
      sentence: sentence,
      detail: json['detail']?.toString() ?? '',
      action: FailureAction.values.firstWhere(
        (FailureAction value) => value.name == json['action'],
        orElse: () => FailureAction.none,
      ),
      actionLabel: json['actionLabel']?.toString(),
    );
  }
}

/// Where the log lives between launches.
///
/// An interface rather than a direct `SharedPreferences` call, for the same
/// reason every other store in this app has one: a test states what is stored
/// instead of writing to the device.
abstract class FailureLogStore {
  Future<List<Map<String, dynamic>>> read();

  Future<void> write(List<Map<String, dynamic>> entries);
}

/// The device's own preferences file — the same one the paired list uses, so
/// the log survives a restart without a second file to keep tidy.
class SharedPrefsFailureLogStore implements FailureLogStore {
  const SharedPrefsFailureLogStore();

  static const String _key = 'nexus.failureLog';

  @override
  Future<List<Map<String, dynamic>>> read() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final String? raw = prefs.getString(_key);
      if (raw == null || raw.isEmpty) return <Map<String, dynamic>>[];
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return <Map<String, dynamic>>[];
      return <Map<String, dynamic>>[
        for (final Object? item in decoded)
          if (item is Map) Map<String, dynamic>.from(item),
      ];
    } catch (_) {
      // A log that cannot be read is empty, not a crash: this screen exists to
      // show failures, so it must not become one.
      return <Map<String, dynamic>>[];
    }
  }

  @override
  Future<void> write(List<Map<String, dynamic>> entries) async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setString(_key, jsonEncode(entries));
    } catch (_) {
      // Best effort, like every other write in the app. Losing a log line is
      // not a reason to fail the thing that was being logged.
    }
  }
}

/// A store that keeps nothing: a widget test with no preferences plugin, and a
/// page opened before the device store is ready.
class MemoryFailureLogStore implements FailureLogStore {
  List<Map<String, dynamic>> _entries = <Map<String, dynamic>>[];

  @override
  Future<List<Map<String, dynamic>>> read() async => _entries;

  @override
  Future<void> write(List<Map<String, dynamic>> entries) async {
    _entries = List<Map<String, dynamic>>.of(entries);
  }
}

/// The failures this device has had, newest first.
class FailureLog extends ChangeNotifier {
  FailureLog({FailureLogStore? store}) : _store = store ?? MemoryFailureLogStore();

  /// The app's one log. Lazily made, like every other singleton here, so a
  /// test that never touches it costs nothing.
  static FailureLog? _instance;

  static FailureLog get instance => _instance ??= FailureLog(
    store: const SharedPrefsFailureLogStore(),
  );

  /// A test seam in the same shape as the other singletons: state the log
  /// instead of reading the device's.
  @visibleForTesting
  static set instance(FailureLog? value) => _instance = value;

  /// The cap. Fifty is enough to see a pattern in a session and small enough
  /// that the file stays a few kilobytes: a log that grows without limit is a
  /// disk leak with a friendly name.
  static const int kLimit = 50;

  final FailureLogStore _store;
  final List<FailureEntry> _entries = <FailureEntry>[];
  bool _loaded = false;

  int get limit => kLimit;

  /// Newest first: the row a person opens this screen for is at the top.
  List<FailureEntry> get entries => List<FailureEntry>.unmodifiable(_entries);

  bool get isEmpty => _entries.isEmpty;

  /// Reads what the device kept. Safe to call more than once; the second call
  /// does nothing.
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    // Anything already in memory is newer than the file: a failure recorded
    // before the page opened must not be read back a second time.
    if (_entries.isNotEmpty) return;
    final List<Map<String, dynamic>> stored = await _store.read();
    bool changed = false;
    for (final Map<String, dynamic> raw in stored) {
      final FailureEntry? entry = FailureEntry.fromJson(raw);
      if (entry == null) continue;
      _entries.add(entry);
    }
    if (_entries.length > kLimit) {
      _entries.removeRange(kLimit, _entries.length);
      changed = true;
    }
    if (changed) unawaited(_persist());
    notifySafely(notifyListeners);
  }

  /// Adds one failure. The oldest is dropped when the cap is reached.
  void record({
    required String tool,
    required String sentence,
    String detail = '',
    FailureAction action = FailureAction.none,
    String? actionLabel,
    DateTime? time,
  }) {
    // Incognito shuts the log's mouth without hiding that something failed:
    // the row is still made, so no gap appears in the log, but the technical
    // line is where another tool's raw words end up and it is not kept while
    // the switch is on. The sentence is the app's own wording, not the user's.
    final String keptDetail = Incognito.instance.isOn ? '' : detail;
    _entries.insert(
      0,
      FailureEntry(
        time: time ?? DateTime.now(),
        tool: tool,
        sentence: sentence,
        detail: keptDetail,
        action: action,
        actionLabel: actionLabel,
      ),
    );
    if (_entries.length > kLimit) {
      _entries.removeRange(kLimit, _entries.length);
    }
    notifySafely(notifyListeners);
    unawaited(_persist());
  }

  /// Forgets everything, and says so to anyone drawing the list.
  void clear() {
    if (_entries.isEmpty) return;
    _entries.clear();
    notifySafely(notifyListeners);
    unawaited(_persist());
  }

  Future<void> _persist() =>
      _store.write(<Map<String, dynamic>>[
        for (final FailureEntry entry in _entries) entry.toJson(),
      ]);
}

/// "Today, 14:32", "Yesterday, 18:20", "9 Dec, 14:32" — short enough for a row
/// and precise enough to place a failure in a session. The day comes first
/// because that is how a person says it; "14:32 today" read as a typo.
String errorLogWhen(DateTime time, {DateTime? now}) {
  final DateTime today = now ?? DateTime.now();
  final DateTime day = DateTime(time.year, time.month, time.day);
  final DateTime todayDay = DateTime(today.year, today.month, today.day);
  final int days = todayDay.difference(day).inDays;
  final String clock =
      '${time.hour.toString().padLeft(2, '0')}:'
      '${time.minute.toString().padLeft(2, '0')}';
  if (days == 0) return 'Today, $clock';
  if (days == 1) return 'Yesterday, $clock';
  const List<String> months = <String>[
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  final String date =
      time.year == today.year
      ? '${time.day} ${months[time.month - 1]}'
      : '${time.day} ${months[time.month - 1]} ${time.year}';
  return '$date, $clock';
}
