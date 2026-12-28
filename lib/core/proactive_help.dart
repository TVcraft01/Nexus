// Proactive help state and log entries shared between the PC and the phone.
//
// The setting and the log live on the PC. The phone only shows what the PC
// answers over the encrypted mesh channel, so these types are plain snapshots
// with no storage of their own. Everything that arrives from a peer is
// untrusted display text: it is cleaned, bounded and can never become a
// command or an action.

/// Largest number of log entries the phone will keep from one PC answer.
const int kProactiveMaxEntries = 200;

/// Removes control characters, direction overrides, zero-width and other
/// invisible characters from one peer-supplied field and caps its length.
String proactiveSafeText(Object? raw, int maxChars) {
  if (raw == null || maxChars <= 0) return '';
  final String text = raw.toString();
  final StringBuffer out = StringBuffer();
  bool lastSpace = true;
  for (final int rune in text.runes) {
    final bool hidden =
        rune < 0x20 ||
        (rune >= 0x7f && rune <= 0x9f) ||
        rune == 0x00ad ||
        (rune >= 0x200b && rune <= 0x200f) ||
        (rune >= 0x202a && rune <= 0x202e) ||
        (rune >= 0x2060 && rune <= 0x2064) ||
        (rune >= 0x2066 && rune <= 0x2069) ||
        rune == 0xfeff ||
        rune == 0xfff9 ||
        rune == 0xfffa ||
        rune == 0xfffb;
    if (hidden) {
      if (!lastSpace && out.isNotEmpty) {
        out.write(' ');
        lastSpace = true;
      }
      continue;
    }
    final bool space =
        rune == 0x20 || rune == 0x09 || rune == 0x0a || rune == 0x0d;
    if (space) {
      if (!lastSpace && out.isNotEmpty) {
        out.write(' ');
        lastSpace = true;
      }
      continue;
    }
    out.writeCharCode(rune);
    lastSpace = false;
  }
  String result = out.toString().trim();
  if (result.runes.length > maxChars) {
    result = String.fromCharCodes(result.runes.take(maxChars)).trimRight();
  }
  if (result.length > maxChars) result = result.substring(0, maxChars);
  return result;
}

int _safeInt(Object? raw, int fallback) {
  if (raw is! num || !raw.isFinite) return fallback;
  return raw.toInt();
}

/// One entry from the PC's `proactive_help.log`.
class ProactiveLogEntry {
  const ProactiveLogEntry({
    required this.at,
    required this.epoch,
    required this.event,
    required this.reason,
    required this.detail,
    required this.said,
    required this.line,
  });

  /// Local PC time, formatted as `YYYY-MM-DD HH:MM:SS`.
  final String at;
  final int epoch;

  /// `offer`, `yes`, `no` or `skip`.
  final String event;

  /// Why the offer happened or was skipped, e.g. `loud_question`.
  final String reason;

  /// The trigger or action detail.
  final String detail;

  /// What was heard, or the offered line for an offer.
  final String said;

  /// The PC's own display line, kept for parity and tests.
  final String line;

  factory ProactiveLogEntry.fromJson(Map<String, dynamic> json) {
    final String event = proactiveSafeText(json['event'], 24).toLowerCase();
    final String safeEvent = const <String>{'offer', 'yes', 'no', 'skip'}
            .contains(event)
        ? event
        : 'skip';
    final int rawEpoch = _safeInt(json['epoch'], 0);
    return ProactiveLogEntry(
      at: proactiveSafeText(json['at'], 32),
      epoch: rawEpoch < 0 ? 0 : (rawEpoch > 4102444800 ? 4102444800 : rawEpoch),
      event: safeEvent,
      reason: proactiveSafeText(json['reason'], 64),
      detail: proactiveSafeText(json['detail'], 256),
      said: proactiveSafeText(json['said'], 256),
      line: proactiveSafeText(json['line'], 512),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'at': proactiveSafeText(at, 32),
    'epoch': epoch < 0 ? 0 : epoch,
    'event': const <String>{'offer', 'yes', 'no', 'skip'}.contains(event)
        ? event
        : 'skip',
    'reason': proactiveSafeText(reason, 64),
    'detail': proactiveSafeText(detail, 256),
    'said': proactiveSafeText(said, 256),
    'line': proactiveSafeText(line, 512),
  };
}

/// What the PC says about proactive help right now.
class ProactiveSnapshot {
  const ProactiveSnapshot({
    required this.enabled,
    required this.quietStart,
    required this.quietEnd,
    required this.entries,
  });

  final bool enabled;
  final int quietStart;
  final int quietEnd;
  final List<ProactiveLogEntry> entries;

  static const int defaultQuietStart = 23;
  static const int defaultQuietEnd = 8;

  /// The safe defaults: proactive help off, quiet hours 23:00 to 08:00.
  factory ProactiveSnapshot.defaults() => const ProactiveSnapshot(
    enabled: false,
    quietStart: defaultQuietStart,
    quietEnd: defaultQuietEnd,
    entries: <ProactiveLogEntry>[],
  );

  factory ProactiveSnapshot.fromJson(Map<String, dynamic> json) {
    final Object? rawEntries = json['entries'];
    final List<ProactiveLogEntry> entries = <ProactiveLogEntry>[];
    if (rawEntries is List) {
      // Only the newest bounded slice is kept; a hostile PC cannot force a
      // huge list into memory or onto the settings page.
      final int start = rawEntries.length > kProactiveMaxEntries
          ? rawEntries.length - kProactiveMaxEntries
          : 0;
      for (int i = start; i < rawEntries.length; i++) {
        final Object? raw = rawEntries[i];
        if (raw is Map) {
          entries.add(
            ProactiveLogEntry.fromJson(Map<String, dynamic>.from(raw)),
          );
        }
      }
    }
    final int start = _safeInt(json['quietStart'], defaultQuietStart).clamp(0, 23);
    final int end = _safeInt(json['quietEnd'], defaultQuietEnd).clamp(0, 23);
    return ProactiveSnapshot(
      enabled: json['enabled'] == true,
      quietStart: start,
      quietEnd: end,
      entries: List<ProactiveLogEntry>.unmodifiable(entries),
    );
  }

  String get quietHoursText =>
      '${quietStart.toString().padLeft(2, '0')}:00 to '
      '${quietEnd.toString().padLeft(2, '0')}:00';
}

/// One answer to a proactive request, or the reason there was none.
class ProactiveHelpReply {
  const ProactiveHelpReply({this.state, this.error, this.ok = false});

  final ProactiveSnapshot? state;
  final String? error;
  final bool ok;
}
