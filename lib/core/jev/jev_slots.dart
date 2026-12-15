// Slots the Jev decider reads out of one sentence.
//
// A command is more than its label: "set a timer for 10 minutes" and "remind
// me to buy milk at the store" carry different facts. The decider fills a
// small immutable record (time, item, shop kind, app name, device, plus the
// parsed lengths) and the router turns those facts into an action call or a
// reminder without reading the sentence again.
//
// Everything here is pure Dart: no widgets, no I/O, no timers. That keeps the
// rule path instant and lets the tests pin "now" instead of racing the clock.
library;

import '../command_interpreter.dart' show CommandInterpreter;
import '../agent_tools.dart' show parseReminderWhen;

/// A sentence normalised for matching: lower case, no apostrophes or hyphens,
/// colon kept only inside a clock time, punctuation turned into spaces.
String jevNormalize(String input) {
  var s = input.toLowerCase().trim();
  // Apostrophes close up: "what's" -> "whats", "don't" -> "dont".
  s = s.replaceAll(RegExp("[\u2019']"), '');
  // Hyphens close up too: "wi-fi" -> "wifi".
  s = s.replaceAll('-', '');
  // A colon that is not part of a clock time ("reminder: call") is a pause.
  s = s.replaceAll(RegExp(r'(?<!\d):|:(?!\d)'), ' ');
  // Everything else that is not a letter, digit, percent or colon is a gap.
  s = s.replaceAll(RegExp(r'[^a-z0-9:%\s]'), ' ');
  // "7 p m" -> "7 pm", "7:30 a m" -> "7:30 am".
  s = s.replaceAllMapped(RegExp(r'\b([ap])\s+m\b'), (m) => '${m[1]}m');
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return s;
}

/// Facts the decider got out of the sentence.
///
/// Only the slots the command actually carries are present; [toMap] omits
/// nulls so logs and tests read as "what it got", not a wall of nulls.
class JevSlots {
  const JevSlots({
    this.time,
    this.seconds,
    this.hour,
    this.minute,
    this.dueAt,
    this.item,
    this.shopKind,
    this.appName,
    this.device,
    this.place,
    this.state,
    this.level,
    this.scope,
  });

  /// The time words as spoken or normalised: "10 minutes", "7am", "8".
  final String? time;

  /// Length in seconds for timers and relative reminders.
  final int? seconds;

  /// Clock hour/minute for alarms and clock reminders.
  final int? hour;
  final int? minute;

  /// Absolute time a reminder is due (resolved against "now").
  final DateTime? dueAt;

  /// The task: "take out the trash", "buy milk", "stretch".
  final String? item;

  /// Coarse kind of shop the place names: grocery, pharmacy, bakery...
  final String? shopKind;

  /// App name for "open musify" / "open my music".
  final String? appName;

  /// Target device token the user named: "phone", "pc", "laptop"...
  final String? device;

  /// Place words for a place reminder: "the store", "work".
  final String? place;

  /// On/off/silent/normal for device switches.
  final String? state;

  /// Brightness or volume percentage when one was named.
  final int? level;

  /// "all" or "next" for cancel commands.
  final String? scope;

  bool get isEmpty =>
      time == null &&
      seconds == null &&
      hour == null &&
      minute == null &&
      dueAt == null &&
      item == null &&
      shopKind == null &&
      appName == null &&
      device == null &&
      place == null &&
      state == null &&
      level == null &&
      scope == null;

  Map<String, Object?> toMap() => <String, Object?>{
    if (time != null) 'time': time,
    if (seconds != null) 'seconds': seconds,
    if (hour != null) 'hour': hour,
    if (minute != null) 'minute': minute,
    if (dueAt != null) 'due_at': dueAt!.toIso8601String(),
    if (item != null) 'item': item,
    if (shopKind != null) 'shop_kind': shopKind,
    if (appName != null) 'app_name': appName,
    if (device != null) 'device': device,
    if (place != null) 'place': place,
    if (state != null) 'state': state,
    if (level != null) 'level': level,
    if (scope != null) 'scope': scope,
  };

  @override
  String toString() => 'JevSlots(${toMap()})';
}

/// Device words that name a paired device. Kept to generic kinds the user
/// says out loud; a recognised paired device by name is matched separately.
const Set<String> kDeviceTokens = <String>{
  'phone',
  'pc',
  'computer',
  'laptop',
  'desktop',
  'tablet',
  'tv',
  'television',
  'mac',
  'iphone',
  'android',
  'device',
  'speaker',
};

/// The trailing "on my phone" / "on the pc" a command may carry.
///
/// Returns the sentence without that tail and the device token, or the
/// sentence unchanged and null when no device was named. Only the tail is
/// read so "play on my phone" never loses a word in the middle.
(String, String?) jevStripDevice(String norm) {
  final m = RegExp(
    r'\s+(?:on|for|to)\s+(?:my|the|your)?\s*([a-z]+)\s*$',
  ).firstMatch(norm);
  if (m == null) return (norm, null);
  final word = m.group(1)!;
  if (!kDeviceTokens.contains(word)) return (norm, null);
  return (norm.substring(0, m.start).trim(), word);
}

const Map<String, String> _wordNumbers = <String, String>{
  'one': '1',
  'two': '2',
  'three': '3',
  'four': '4',
  'five': '5',
  'six': '6',
  'seven': '7',
  'eight': '8',
  'nine': '9',
  'ten': '10',
  'eleven': '11',
  'twelve': '12',
  'thirteen': '13',
  'fourteen': '14',
  'fifteen': '15',
  'sixteen': '16',
  'seventeen': '17',
  'eighteen': '18',
  'nineteen': '19',
  'twenty': '20',
  'thirty': '30',
  'forty': '40',
  'fifty': '50',
  'sixty': '60',
  'ninety': '90',
};

String _replaceWordsWithDigits(String s) {
  var out = s
      .replaceAll(RegExp(r'\bhalf an hour\b'), '30 minutes')
      .replaceAll(RegExp(r'\bhalf hour\b'), '30 minutes')
      .replaceAllMapped(
        RegExp(r'\b(?:a|an)\s+(hours?|minutes?|mins?|seconds?|secs?)\b'),
        (m) => '1 ${m.group(1)}',
      );
  for (final entry in _wordNumbers.entries) {
    out = out.replaceAll(RegExp('\\b${entry.key}\\b'), entry.value);
  }
  return out;
}

/// A duration in seconds read from words like "ten minutes", "1 hour 30
/// minutes", "half an hour" or "45 seconds". Null when the words are not
/// purely a length of time ("10 minutes to stretch" is not a timer length).
int? jevParseDuration(String raw) {
  var s = jevNormalize(raw);
  s = s.replaceFirst(RegExp(r'^(?:for|of|about|in)\s+'), '');
  s = _replaceWordsWithDigits(s);
  if (s.isEmpty) return null;
  final unit = RegExp(r'(\d+)\s*(hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)\b');
  if (!unit.hasMatch(s)) return null;
  var total = 0;
  for (final m in unit.allMatches(s)) {
    final n = int.tryParse(m.group(1)!);
    if (n == null) return null;
    total += switch (m.group(2)![0]) {
      'h' => n * 3600,
      'm' => n * 60,
      _ => n,
    };
  }
  final leftover = s
      .replaceAll(unit, '')
      .replaceAll(RegExp(r'\band\b'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (total <= 0 || leftover.isNotEmpty) return null;
  return total;
}

/// Hour and minute from words like "7", "7am", "7:30 pm", "19:30", "noon".
/// Returns null when the words are not a clock time.
(int, int)? jevParseClock(String raw) {
  var s = jevNormalize(raw)
      .replaceFirst(RegExp(r'^(?:at|for|by)\s+'), '')
      .replaceFirst(RegExp(r'\s+(?:tomorrow|today|tonight)$'), '')
      .replaceAll(RegExp(r'\bo\s*clock\b'), '')
      .trim();
  return CommandInterpreter.parseClockTime(s);
}

/// Resolve a reminder's time words against [now].
///
/// Handles "in 20 minutes", "at 8pm", "8", "tomorrow at 9", "today at 18:30"
/// and "tonight at 8". Null when the words carry no time.
DateTime? jevParseWhen(String raw, DateTime now) {
  var s = jevNormalize(raw)
      .replaceFirst(RegExp(r'^(?:at|by|around|on|for)\s+'), '')
      .trim();
  if (s.isEmpty) return null;
  if (s.startsWith('in ')) {
    final secs = jevParseDuration(s);
    if (secs != null && secs > 0) return now.add(Duration(seconds: secs));
  }
  // "tonight at 8" means the evening; a bare hour after 12 becomes pm.
  if (s.startsWith('tonight at ')) {
    final tail = s.substring('tonight at '.length).trim();
    final clock = jevParseClock(tail);
    if (clock != null) {
      var hour = clock.$1;
      if (hour < 12) hour += 12;
      var due = DateTime(now.year, now.month, now.day, hour, clock.$2);
      if (!due.isAfter(now)) due = due.add(const Duration(days: 1));
      return due;
    }
  }
  return parseReminderWhen(s, now);
}

/// Coarse shop kind a place names, for the "shop kind" slot.
String? jevShopKind(String? placeOrText) {
  if (placeOrText == null) return null;
  final s = jevNormalize(placeOrText);
  if (s.isEmpty) return null;
  bool has(List<String> words) =>
      words.any((w) => RegExp('\\b${RegExp.escape(w)}\\b').hasMatch(s));
  if (has(const ['pharmacy', 'chemist', 'drugstore', 'pharmacie'])) {
    return 'pharmacy';
  }
  if (has(const ['bakery', 'boulangerie', 'patisserie'])) return 'bakery';
  if (has(const ['grocery', 'groceries', 'supermarket', 'store', 'shop',
      'market', 'supermarche', 'epicerie', 'courses'])) {
    return 'grocery';
  }
  if (has(const ['restaurant', 'diner', 'pizzeria', 'bistro', 'cafe',
      'coffee', 'starbucks'])) {
    return has(const ['cafe', 'coffee', 'starbucks']) ? 'cafe' : 'restaurant';
  }
  if (has(const ['bank', 'banque'])) return 'bank';
  if (has(const ['post office', 'poste', 'la poste', 'post'])) {
    return 'post_office';
  }
  if (has(const ['hospital', 'clinic', 'doctor', 'hopital'])) {
    return 'hospital';
  }
  if (has(const ['gas station', 'petrol station', 'fuel', 'essence'])) {
    return 'gas_station';
  }
  if (has(const ['gym', 'fitness', 'salle de sport'])) return 'gym';
  if (has(const ['school', 'university', 'college', 'ecole'])) return 'school';
  if (has(const ['work', 'office', 'bureau'])) return 'work';
  if (has(const ['home', 'house', 'maison'])) return 'home';
  return null;
}

/// Place words that look like a location rather than a time of day.
bool jevLooksLikePlace(String raw) {
  final s = jevNormalize(raw);
  if (s.isEmpty) return false;
  const notPlaces = <String>{
    'morning',
    'afternoon',
    'evening',
    'night',
    'weekend',
    'monday',
    'tuesday',
    'wednesday',
    'thursday',
    'friday',
    'saturday',
    'sunday',
    'noon',
    'midnight',
    'lunch',
    'dinner',
    'breakfast',
  };
  final first = s.split(' ').first;
  if (notPlaces.contains(first)) return false;
  if (jevShopKind(s) != null) return true;
  if (RegExp(
    r'^(?:the|my|a|an)\s+\w+',
  ).hasMatch(s)) {
    return true;
  }
  const placeWords = <String>[
    'home',
    'work',
    'office',
    'school',
    'gym',
    'store',
    'shop',
    'pharmacy',
    'bank',
    'station',
    'airport',
    'hospital',
    'library',
    'park',
    'mall',
    'garage',
    'church',
    'mosque',
    'temple',
    'restaurant',
    'cafe',
  ];
  return placeWords.any(
    (w) => RegExp('\\b${RegExp.escape(w)}\\b').hasMatch(s),
  );
}
