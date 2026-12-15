// The instant rule-based reader for Jev commands.
//
// It is the fallback when a Laya runtime is not present (Android, iOS,
// Windows, Mac, or a PC without `laya-serve`), and it also fills slots for
// Laya's answers: Laya chooses the intent label, the same parsing code pulls
// out the time, item, shop kind, app name and device.
//
// Pure Dart, no I/O. One sentence in, one intent label plus [JevSlots] out,
// or null when the sentence carries no command.
library;

import 'jev_catalog.dart';
import 'jev_slots.dart';

/// A matched command before confidence and routing are applied.
class JevRuleMatch {
  const JevRuleMatch({required this.intent, required this.slots});

  final String intent;
  final JevSlots slots;
}

/// Reads Jev commands with regular expressions and a small reminder parser.
class JevRuleEngine {
  const JevRuleEngine();

  /// Compiled patterns, keyed by source. Static so every const engine shares
  /// them: compiling 38 patterns on every sentence was most of the cost.
  static final Map<String, RegExp> _compiled = <String, RegExp>{};
  static RegExp _re(String pattern) =>
      _compiled.putIfAbsent(pattern, () => RegExp(pattern));

  /// Match [sentence] against the catalog, in catalog order.
  ///
  /// [now] pins reminder times so tests do not race the clock.
  JevRuleMatch? match(String sentence, {DateTime? now}) {
    final String norm = jevNormalize(sentence);
    if (norm.isEmpty) return null;
    final DateTime at = now ?? DateTime.now();
    final (String rawCore, String? device) = jevStripDevice(norm);
    final String core = _stripPoliteness(rawCore);
    if (core.isEmpty) return null;

    // "remind me ..." is one family whose kind (time, place, task) comes from
    // the slots the sentence carries, not from a different opening word.
    final JevRuleMatch? reminder = _matchReminder(core, at, device);
    if (reminder != null) return reminder;

    for (final JevCommand command in kJevCommands) {
      if (command.id.startsWith('reminder.')) continue;
      for (final String pattern in command.patterns) {
        final RegExpMatch? m = _re(pattern).firstMatch(core);
        if (m == null) continue;
        final JevSlots? slots = _slotsFor(command.id, core, m, at, device);
        if (slots == null) continue;
        return JevRuleMatch(intent: command.id, slots: slots);
      }
    }
    // A bare length of time ("5min", "half an hour", "1h30") is a timer
    // request even without the word "timer". A bare plain number is not:
    // "5" could be an answer to a question, so only unit words or "half"
    // trigger this fallback.
    final bool lengthWords = RegExp(
      r'\d\s*(?:hours?|hrs?|h|minutes?|mins?|min|m|seconds?|secs?|sec|s)(?:\b|\d)|\bhalf\b|^(?:a|an)\s+(?:hour|minute|second)\b',
    ).hasMatch(core);
    if (lengthWords) {
      final int? seconds = jevParseDuration(core);
      if (seconds != null) {
        return JevRuleMatch(
          intent: 'timer.set',
          slots: JevSlots(time: core, seconds: seconds, device: device),
        );
      }
    }
    return null;
  }

  /// Slots for an intent chosen elsewhere (Laya), read from [sentence].
  ///
  /// Returns the slots the sentence actually carries, so "open musify on my
  /// phone" gives Laya's `app.open` the app name and the device even though
  /// the rules did not choose the label.
  JevSlots slotsFor(String intent, String sentence, {DateTime? now}) {
    final String norm = jevNormalize(sentence);
    if (norm.isEmpty) return const JevSlots();
    final DateTime at = now ?? DateTime.now();
    final (String rawCore, String? device) = jevStripDevice(norm);
    final String core = _stripPoliteness(rawCore);
    if (core.isEmpty) return const JevSlots();
    if (intent.startsWith('reminder.')) {
      final JevRuleMatch? parsed = _matchReminder(core, at, device);
      if (parsed != null) return parsed.slots;
      // A reminder opener whose body parsed differently: still hand over the
      // generic slots below rather than nothing.
    }
    for (final JevCommand command in kJevCommands) {
      if (command.id != intent) continue;
      for (final String pattern in command.patterns) {
        final RegExpMatch? m = _re(pattern).firstMatch(core);
        if (m == null) continue;
        final JevSlots? slots = _slotsFor(command.id, core, m, at, device);
        if (slots != null) return slots;
      }
    }
    if (intent == 'timer.set') {
      final int? seconds = jevParseDuration(core);
      if (seconds != null) {
        return JevSlots(time: core, seconds: seconds, device: device);
      }
    }
    return _fallbackSlots(core, device);
  }

  /// Drops a polite lead-in ("please", "can you") so "can you turn on
  /// Wi-Fi" reaches the same rules as "turn on Wi-Fi".
  static String _stripPoliteness(String core) {
    var s = core.trim();
    for (int i = 0; i < 2; i++) {
      final String before = s;
      s = s.replaceFirst(RegExp(r'^(?:please|pls)\s+'), '');
      s = s.replaceFirst(
        RegExp(r'^(?:can|could|would|will)\s+you(?:\s+please)?\s+'),
        '',
      );
      if (s == before) break;
    }
    return s.trim();
  }

  /// Generic slots read without a pattern match: device, app name, and one
  /// recognizable time phrase. Used for Laya answers whose wording differs
  /// from our patterns.
  JevSlots _fallbackSlots(String core, String? device) {
    final RegExpMatch? open = RegExp(
      r'^(?:open|launch|start)\s+(?:the\s+|my\s+)?(.+)$',
    ).firstMatch(core);
    if (open != null) {
      final String app = _cleanAppName(open.group(1)!);
      if (app.isNotEmpty) {
        return JevSlots(appName: app, device: device);
      }
    }
    return JevSlots(device: device);
  }

  JevSlots? _slotsFor(
    String id,
    String core,
    RegExpMatch m,
    DateTime now,
    String? device,
  ) {
    switch (id) {
      case 'timer.set':
        final String raw = m.group(1)?.trim() ?? '';
        final int? seconds = jevParseDuration(raw);
        if (seconds == null) return null;
        return JevSlots(
          time: jevNormalize(raw),
          seconds: seconds,
          device: device,
        );
      case 'timer.cancel':
        final bool all =
            core.contains(' all ') ||
            core.endsWith('all timers') ||
            RegExp(r'\btimers\b').hasMatch(core);
        return JevSlots(scope: all ? 'all' : 'next', device: device);
      case 'timer.status':
        return JevSlots(device: device);
      case 'alarm.set':
        final String raw = m.group(1)?.trim() ?? '';
        final (int, int)? clock = jevParseClock(raw);
        if (clock == null) return null;
        return JevSlots(
          time: jevNormalize(raw),
          hour: clock.$1,
          minute: clock.$2,
          device: device,
        );
      case 'alarm.cancel':
        final bool all =
            core.contains(' all ') ||
            core.endsWith('alarms') ||
            RegExp(r'\ball alarms\b').hasMatch(core);
        return JevSlots(scope: all ? 'all' : 'next', device: device);
      case 'flashlight.on':
        return JevSlots(state: 'on', device: device);
      case 'flashlight.off':
        return JevSlots(state: 'off', device: device);
      case 'app.open':
        final String raw = m.group(1)?.trim() ?? '';
        final String app = _cleanAppName(raw);
        if (!_isAppTarget(app)) return null;
        return JevSlots(appName: app, device: device);
      case 'music.play':
      case 'music.pause':
      case 'music.next':
      case 'music.previous':
        return JevSlots(device: device);
      case 'volume.up':
        return JevSlots(state: 'up', device: device);
      case 'volume.down':
        return JevSlots(state: 'down', device: device);
      case 'wifi.on':
        return JevSlots(state: 'on', device: device);
      case 'wifi.off':
        return JevSlots(state: 'off', device: device);
      case 'bluetooth.on':
        return JevSlots(state: 'on', device: device);
      case 'bluetooth.off':
        return JevSlots(state: 'off', device: device);
      case 'airplane.on':
        return JevSlots(state: 'on', device: device);
      case 'airplane.off':
        return JevSlots(state: 'off', device: device);
      case 'ringer.silent':
        return JevSlots(state: 'silent', device: device);
      case 'ringer.normal':
        return JevSlots(state: 'normal', device: device);
      case 'dnd.on':
        return JevSlots(state: 'on', device: device);
      case 'dnd.off':
        return JevSlots(state: 'off', device: device);
      case 'brightness.up':
        return JevSlots(state: 'up', device: device);
      case 'brightness.down':
        return JevSlots(state: 'down', device: device);
      case 'brightness.set':
        final int? level = int.tryParse(m.group(1) ?? '');
        if (level == null || level < 1 || level > 100) return null;
        return JevSlots(level: level, state: 'set', device: device);
      case 'question.time':
      case 'question.date':
      case 'question.battery':
      case 'question.list':
      case 'smalltalk.hello':
      case 'smalltalk.thanks':
      case 'smalltalk.how_are_you':
      case 'smalltalk.bye':
      case 'smalltalk.stop':
      case 'smalltalk.cancel':
        return JevSlots(device: device);
      default:
        return JevSlots(device: device);
    }
  }

  static String _cleanAppName(String raw) {
    var s = raw.trim();
    s = s.replaceFirst(RegExp(r'^(?:the|my)\s+'), '');
    s = s.replaceFirst(RegExp(r'\s+app$'), '');
    return s.trim();
  }

  static bool _isAppTarget(String app) {
    if (app.isEmpty) return false;
    if (RegExp(r'[./]').hasMatch(app)) return false;
    if (app.startsWith('www ') ||
        app.contains(' com') ||
        app.contains(' org') ||
        app.contains(' net') ||
        app.contains(' http')) {
      return false;
    }
    if (app.split(' ').length > 4) return false;
    // Lists the clock app owns; the interpreter opens these on their own page.
    const Set<String> notApps = <String>{
      'timer',
      'timers',
      'alarm',
      'alarms',
      'the door',
      'door',
      'window',
      'windows',
      'it',
      'that',
      'this',
      'them',
      'file',
      'folder',
    };
    if (notApps.contains(app)) return false;
    // "open source" is a phrase, not an app request in this product.
    if (app == 'source') return false;
    return true;
  }

  // --- Reminders -----------------------------------------------------------

  JevRuleMatch? _matchReminder(String core, DateTime now, String? device) {
    final RegExpMatch? open = RegExp(
      r'^(?:remind me|set (?:a |the )?reminder|set reminder|remember to|reminder(?:\s+to)?)\b\s*(.*)$',
    ).firstMatch(core);
    if (open == null) return null;
    var body = open.group(1)?.trim() ?? '';
    // "reminder: call mom" leaves a stray colon handled by normalisation, and
    // "remind me to X" leaves "to X".
    body = body.replaceFirst(RegExp(r'^to\s+'), '').trim();
    if (body.isEmpty) return null;

    // 1. "in 10 minutes to stretch" / "in 5 minutes".
    final RegExpMatch? rel = RegExp(
      r'^in\s+(.+?)(?:\s+to\s+(.+))?$',
    ).firstMatch(body);
    if (rel != null) {
      final int? secs = jevParseDuration('in ${rel.group(1)!}');
      if (secs != null && secs > 0) {
        final String timeRaw = jevNormalize(rel.group(1)!);
        final String? item = rel.group(2)?.trim();
        if (item == null || item.isEmpty) {
          // "remind me in 10 minutes" has always been a timer in Nexus.
          return JevRuleMatch(
            intent: 'timer.set',
            slots: JevSlots(
              time: timeRaw,
              seconds: secs,
              device: device,
            ),
          );
        }
        return JevRuleMatch(
          intent: 'reminder.time',
          slots: JevSlots(
            time: timeRaw,
            seconds: secs,
            dueAt: now.add(Duration(seconds: secs)),
            item: item,
            device: device,
          ),
        );
      }
    }

    // 2. "at 8pm to take out the trash" — time first.
    final RegExpMatch? timeFirst = RegExp(
      r'^(?:at|by|around)\s+(.+?)\s+to\s+(.+)$',
    ).firstMatch(body);
    if (timeFirst != null) {
      final DateTime? due = jevParseWhen(timeFirst.group(1)!, now);
      if (due != null) {
        return JevRuleMatch(
          intent: 'reminder.time',
          slots: JevSlots(
            time: jevNormalize(timeFirst.group(1)!),
            dueAt: due,
            hour: due.hour,
            minute: due.minute,
            item: timeFirst.group(2)!.trim(),
            device: device,
          ),
        );
      }
    }

    // 3. "take out the trash at 8pm" / "buy milk tomorrow at 9" — time last.
    final RegExpMatch? timeLast = RegExp(
      r'^(.+?)\s+(?:at|by|around)\s+(.+)$',
    ).firstMatch(body);
    if (timeLast != null) {
      final String head = timeLast.group(1)!.trim();
      final String tail = timeLast.group(2)!.trim();
      final DateTime? due = jevParseWhen(tail, now);
      if (due != null) {
        return JevRuleMatch(
          intent: 'reminder.time',
          slots: JevSlots(
            time: jevNormalize(tail),
            dueAt: due,
            hour: due.hour,
            minute: due.minute,
            item: head,
            device: device,
          ),
        );
      }
    }

    // 3b. "stretch in 10 minutes" — a trailing relative time.
    final RegExpMatch? relLast = RegExp(r'^(.+?)\s+in\s+(.+)$').firstMatch(body);
    if (relLast != null) {
      final int? secs = jevParseDuration('in ${relLast.group(2)!}');
      if (secs != null && secs > 0) {
        return JevRuleMatch(
          intent: 'reminder.time',
          slots: JevSlots(
            time: jevNormalize(relLast.group(2)!),
            seconds: secs,
            dueAt: now.add(Duration(seconds: secs)),
            item: relLast.group(1)!.trim(),
            device: device,
          ),
        );
      }
    }

    // 4. Place: "buy milk at the store", "call mom when I get to work",
    //    "at the pharmacy to pick up pills".
    final RegExpMatch? whenArrive = RegExp(
      r'^(.+?)\s+when i\s+(?:get to|arrive at|reach|am at)\s+(.+)$',
    ).firstMatch(body);
    if (whenArrive != null) {
      final String place = whenArrive.group(2)!.trim();
      return JevRuleMatch(
        intent: 'reminder.place',
        slots: JevSlots(
          item: whenArrive.group(1)!.trim(),
          place: place,
          shopKind: jevShopKind(place),
          device: device,
        ),
      );
    }
    final RegExpMatch? placeFirst = RegExp(
      r'^(?:at|near|in)\s+(.+?)\s+to\s+(.+)$',
    ).firstMatch(body);
    if (placeFirst != null) {
      final String place = placeFirst.group(1)!.trim();
      if (jevLooksLikePlace(place)) {
        return JevRuleMatch(
          intent: 'reminder.place',
          slots: JevSlots(
            item: placeFirst.group(2)!.trim(),
            place: place,
            shopKind: jevShopKind(place),
            device: device,
          ),
        );
      }
    }
    final RegExpMatch? placeLast = RegExp(
      r'^(.+?)\s+(?:at|near|in)\s+(.+)$',
    ).firstMatch(body);
    if (placeLast != null) {
      final String place = placeLast.group(2)!.trim();
      if (jevLooksLikePlace(place)) {
        return JevRuleMatch(
          intent: 'reminder.place',
          slots: JevSlots(
            item: placeLast.group(1)!.trim(),
            place: place,
            shopKind: jevShopKind(place),
            device: device,
          ),
        );
      }
    }

    // 5. A task with no time or place: "remind me to call mom".
    return JevRuleMatch(
      intent: 'reminder.task',
      slots: JevSlots(item: body, device: device),
    );
  }
}
