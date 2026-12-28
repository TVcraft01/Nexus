// Shared display-text safety for text that comes from a peer (sync offers,
// shared routines, cards and notices). Nothing unreadable, hidden or able to
// flip the text direction may reach the screen.
import 'dart:convert';

import 'package:characters/characters.dart';

/// Controls, line/paragraph separators, bidi marks and overrides, zero-width
/// characters, invisible operators, tags and private-use code points.
bool isHiddenOrControlRune(int r) {
  if (r < 0x20 || (r >= 0x7f && r <= 0x9f)) return true;
  if (r == 0x00ad || r == 0x061c || r == 0x180e) return true;
  if (r == 0x115f || r == 0x1160 || r == 0x3164 || r == 0xffa0) return true;
  if (r >= 0x200b && r <= 0x200f) return true;
  if (r >= 0x2028 && r <= 0x202e) return true;
  if (r >= 0x2060 && r <= 0x206f) return true;
  if (r == 0xfeff || (r >= 0xfff9 && r <= 0xfffb)) return true;
  // Private-use areas (unreadable "tofu" boxes).
  if (r >= 0xe000 && r <= 0xf8ff) return true;
  if (r >= 0xf0000 && r <= 0xffffd) return true;
  if (r >= 0x100000 && r <= 0x10fffd) return true;
  // Tag characters can carry invisible ASCII behind emoji.
  if (r >= 0xe0000 && r <= 0xe007f) return true;
  return false;
}

/// Combining marks (the main blocks used for stacked accents and signs).
/// They stay attached to their base grapheme; a cluster with no base is dropped.
bool isCombiningMarkRune(int r) {
  return (r >= 0x0300 && r <= 0x036f) ||
      (r >= 0x0483 && r <= 0x0489) ||
      (r >= 0x0591 && r <= 0x05bd) ||
      r == 0x05bf ||
      (r >= 0x05c1 && r <= 0x05c2) ||
      (r >= 0x05c4 && r <= 0x05c5) ||
      r == 0x05c7 ||
      (r >= 0x0610 && r <= 0x061a) ||
      (r >= 0x064b && r <= 0x065f) ||
      r == 0x0670 ||
      (r >= 0x06d6 && r <= 0x06ed) ||
      r == 0x0711 ||
      (r >= 0x0730 && r <= 0x074a) ||
      (r >= 0x07a6 && r <= 0x07b0) ||
      (r >= 0x07eb && r <= 0x07f3) ||
      (r >= 0x0816 && r <= 0x082d) ||
      (r >= 0x0859 && r <= 0x085b) ||
      (r >= 0x08d3 && r <= 0x0902) ||
      (r >= 0x093a && r <= 0x094d) ||
      (r >= 0x0951 && r <= 0x0957) ||
      (r >= 0x0962 && r <= 0x0963) ||
      (r >= 0x0981 && r <= 0x0981) ||
      (r >= 0x09bc && r <= 0x09bc) ||
      (r >= 0x09c1 && r <= 0x09c4) ||
      (r >= 0x09cd && r <= 0x09cd) ||
      (r >= 0x0a01 && r <= 0x0a03) ||
      (r >= 0x0a3c && r <= 0x0a3c) ||
      (r >= 0x0a41 && r <= 0x0a51) ||
      (r >= 0x0a70 && r <= 0x0a71) ||
      (r >= 0x0a75 && r <= 0x0a75) ||
      (r >= 0x0abc && r <= 0x0abc) ||
      (r >= 0x0ac1 && r <= 0x0ac8) ||
      (r >= 0x0acd && r <= 0x0acd) ||
      (r >= 0x0b01 && r <= 0x0b01) ||
      (r >= 0x0b3c && r <= 0x0b3c) ||
      (r >= 0x0b3f && r <= 0x0b3f) ||
      (r >= 0x0b41 && r <= 0x0b44) ||
      (r >= 0x0b4d && r <= 0x0b4d) ||
      (r >= 0x0bc0 && r <= 0x0bc0) ||
      (r >= 0x0bcd && r <= 0x0bcd) ||
      (r >= 0x0c3e && r <= 0x0c40) ||
      (r >= 0x0c46 && r <= 0x0c56) ||
      (r >= 0x0cbc && r <= 0x0cbc) ||
      (r >= 0x0cbf && r <= 0x0cc6) ||
      (r >= 0x0ccc && r <= 0x0ccd) ||
      (r >= 0x0d41 && r <= 0x0d44) ||
      (r >= 0x0d4d && r <= 0x0d4d) ||
      (r >= 0x0dca && r <= 0x0dca) ||
      (r >= 0x0dd2 && r <= 0x0dd6) ||
      (r >= 0x0e31 && r <= 0x0e31) ||
      (r >= 0x0e34 && r <= 0x0e3a) ||
      (r >= 0x0e47 && r <= 0x0e4e) ||
      (r >= 0x0eb1 && r <= 0x0eb1) ||
      (r >= 0x0eb4 && r <= 0x0eb9) ||
      (r >= 0x0ebb && r <= 0x0ebc) ||
      (r >= 0x0ec8 && r <= 0x0ecd) ||
      (r >= 0x0f18 && r <= 0x0f19) ||
      (r >= 0x0f35 && r <= 0x0f35) ||
      (r >= 0x0f37 && r <= 0x0f37) ||
      (r >= 0x0f39 && r <= 0x0f39) ||
      (r >= 0x0f71 && r <= 0x0f7e) ||
      (r >= 0x0f80 && r <= 0x0f84) ||
      (r >= 0x0f86 && r <= 0x0f87) ||
      (r >= 0x0f8d && r <= 0x0fbc) ||
      (r >= 0x0fc6 && r <= 0x0fc6) ||
      (r >= 0x102d && r <= 0x1030) ||
      (r >= 0x1032 && r <= 0x1037) ||
      (r >= 0x1039 && r <= 0x103a) ||
      (r >= 0x1058 && r <= 0x1059) ||
      (r >= 0x135d && r <= 0x135f) ||
      (r >= 0x1712 && r <= 0x1714) ||
      (r >= 0x1732 && r <= 0x1734) ||
      (r >= 0x1752 && r <= 0x1753) ||
      (r >= 0x1772 && r <= 0x1773) ||
      (r >= 0x17b4 && r <= 0x17b5) ||
      (r >= 0x17b7 && r <= 0x17bd) ||
      (r >= 0x17c6 && r <= 0x17c6) ||
      (r >= 0x17c9 && r <= 0x17d3) ||
      (r >= 0x17dd && r <= 0x17dd) ||
      (r >= 0x180b && r <= 0x180d) ||
      (r >= 0x1885 && r <= 0x1886) ||
      (r >= 0x18a9 && r <= 0x18a9) ||
      (r >= 0x1920 && r <= 0x1922) ||
      (r >= 0x1927 && r <= 0x1928) ||
      (r >= 0x1932 && r <= 0x1932) ||
      (r >= 0x1939 && r <= 0x193b) ||
      (r >= 0x1a17 && r <= 0x1a18) ||
      (r >= 0x1a1b && r <= 0x1a1b) ||
      (r >= 0x1a56 && r <= 0x1a56) ||
      (r >= 0x1a58 && r <= 0x1a60) ||
      (r >= 0x1a62 && r <= 0x1a62) ||
      (r >= 0x1a65 && r <= 0x1a6c) ||
      (r >= 0x1a73 && r <= 0x1a7c) ||
      (r >= 0x1a7f && r <= 0x1a7f) ||
      (r >= 0x1ab0 && r <= 0x1aff) ||
      (r >= 0x1b00 && r <= 0x1b03) ||
      (r >= 0x1b34 && r <= 0x1b34) ||
      (r >= 0x1b36 && r <= 0x1b3a) ||
      (r >= 0x1b3c && r <= 0x1b3c) ||
      (r >= 0x1b42 && r <= 0x1b42) ||
      (r >= 0x1b6b && r <= 0x1b73) ||
      (r >= 0x1b80 && r <= 0x1b81) ||
      (r >= 0x1ba2 && r <= 0x1ba5) ||
      (r >= 0x1ba8 && r <= 0x1ba9) ||
      (r >= 0x1bab && r <= 0x1bad) ||
      (r >= 0x1be6 && r <= 0x1be6) ||
      (r >= 0x1be8 && r <= 0x1be9) ||
      (r >= 0x1bed && r <= 0x1bed) ||
      (r >= 0x1bef && r <= 0x1bf1) ||
      (r >= 0x1c2c && r <= 0x1c33) ||
      (r >= 0x1c36 && r <= 0x1c37) ||
      (r >= 0x1cd0 && r <= 0x1cd2) ||
      (r >= 0x1cd4 && r <= 0x1ce0) ||
      (r >= 0x1ce2 && r <= 0x1ce8) ||
      (r >= 0x1ced && r <= 0x1ced) ||
      (r >= 0x1dc0 && r <= 0x1dff) ||
      (r >= 0x20d0 && r <= 0x20ff) ||
      (r >= 0x2cef && r <= 0x2cf1) ||
      (r >= 0x2d7f && r <= 0x2d7f) ||
      (r >= 0x2de0 && r <= 0x2dff) ||
      (r >= 0x302a && r <= 0x302f) ||
      (r >= 0x3099 && r <= 0x309a) ||
      (r >= 0xa66f && r <= 0xa672) ||
      (r >= 0xa674 && r <= 0xa67d) ||
      (r >= 0xa69e && r <= 0xa69f) ||
      (r >= 0xa6f0 && r <= 0xa6f1) ||
      (r >= 0xa802 && r <= 0xa802) ||
      (r >= 0xa806 && r <= 0xa806) ||
      (r >= 0xa80b && r <= 0xa80b) ||
      (r >= 0xa825 && r <= 0xa826) ||
      (r >= 0xa8c4 && r <= 0xa8c5) ||
      (r >= 0xa8e0 && r <= 0xa8f1) ||
      (r >= 0xa926 && r <= 0xa92d) ||
      (r >= 0xa947 && r <= 0xa951) ||
      (r >= 0xa980 && r <= 0xa982) ||
      (r >= 0xa9b3 && r <= 0xa9b3) ||
      (r >= 0xa9b6 && r <= 0xa9b9) ||
      (r >= 0xa9bc && r <= 0xa9bc) ||
      (r >= 0xa9e5 && r <= 0xa9e5) ||
      (r >= 0xaa29 && r <= 0xaa2e) ||
      (r >= 0xaa31 && r <= 0xaa32) ||
      (r >= 0xaa35 && r <= 0xaa36) ||
      (r >= 0xaa43 && r <= 0xaa43) ||
      (r >= 0xaa4c && r <= 0xaa4c) ||
      (r >= 0xaa7c && r <= 0xaa7c) ||
      (r >= 0xaab0 && r <= 0xaab0) ||
      (r >= 0xaab2 && r <= 0xaab4) ||
      (r >= 0xaab7 && r <= 0xaab8) ||
      (r >= 0xaabe && r <= 0xaabf) ||
      (r >= 0xaac1 && r <= 0xaac1) ||
      (r >= 0xaaec && r <= 0xaaed) ||
      (r >= 0xaaf6 && r <= 0xaaf6) ||
      (r >= 0xabe5 && r <= 0xabe5) ||
      (r >= 0xabe8 && r <= 0xabe8) ||
      (r >= 0xabed && r <= 0xabed) ||
      (r >= 0xfb1e && r <= 0xfb1e) ||
      (r >= 0xfe00 && r <= 0xfe0f) ||
      (r >= 0xfe20 && r <= 0xfe2f) ||
      (r >= 0xff9e && r <= 0xff9f) ||
      (r >= 0x1d165 && r <= 0x1d169) ||
      (r >= 0x1d16d && r <= 0x1d172) ||
      (r >= 0x1d17b && r <= 0x1d182) ||
      (r >= 0x1d185 && r <= 0x1d18b) ||
      (r >= 0x1d1aa && r <= 0x1d1ad) ||
      (r >= 0x1d242 && r <= 0x1d244) ||
      (r >= 0x1da00 && r <= 0x1da36) ||
      (r >= 0x1da3b && r <= 0x1da6c) ||
      (r >= 0x1da75 && r <= 0x1da75) ||
      (r >= 0x1da84 && r <= 0x1da84) ||
      (r >= 0x1da9b && r <= 0x1da9f) ||
      (r >= 0x1daa1 && r <= 0x1daaf) ||
      (r >= 0x1e000 && r <= 0x1e02a) ||
      (r >= 0x1e8d0 && r <= 0x1e8d6) ||
      (r >= 0x1e944 && r <= 0x1e94a) ||
      (r >= 0xe0100 && r <= 0xe01ef);
}

bool isEmojiModifierRune(int r) => r >= 0x1f3fb && r <= 0x1f3ff;

String _plainText(String value) {
  final StringBuffer buffer = StringBuffer();
  for (final int r in value.runes) {
    buffer.write(isHiddenOrControlRune(r) ? ' ' : String.fromCharCode(r));
  }
  String text = buffer.toString();
  // Drop combining marks that have no visible base in the current word (at
  // the start, after a space/hidden character, or after a line break). This
  // must run before grapheme grouping, because a mark after a space would
  // otherwise form a space+mark cluster and survive as an unreadable mark.
  final StringBuffer marked = StringBuffer();
  var hasBase = false;
  for (final int r in text.runes) {
    if (r == 0x20 || r == 0x09 || r == 0x0a || r == 0x0d) {
      marked.write(' ');
      hasBase = false;
      continue;
    }
    if (isCombiningMarkRune(r) || isEmojiModifierRune(r)) {
      if (hasBase) marked.writeCharCode(r);
      continue;
    }
    hasBase = true;
    marked.writeCharCode(r);
  }
  text = marked.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
  if (text.isEmpty) return '';
  return text;
}

/// True when [value] has a control, line break, bidi control, zero-width
/// character, private-use character, tag or another hidden code point.
bool hasHiddenChars(String value) => value.runes.any(isHiddenOrControlRune);

/// True when [value] has a combining/variation/modifier cluster with no base.
bool hasOrphanMarks(String value) {
  var hasBase = false;
  for (final int r in value.runes) {
    if (isHiddenOrControlRune(r) || r == 0x20) {
      hasBase = false;
      continue;
    }
    if (isCombiningMarkRune(r) || isEmojiModifierRune(r)) {
      if (!hasBase) return true;
      continue;
    }
    hasBase = true;
  }
  return false;
}

/// Plain one-line display text: hidden/control/bidi/zero-width/private-use
/// characters become spaces, whitespace collapses, orphan combining marks are
/// dropped, and truncation happens on whole grapheme clusters (never inside an
/// emoji, combining sequence or surrogate pair). Bounded by both graphemes and
/// code points at [max]; when cut, ends with `...`.
String cleanDisplayText(String value, {int max = 180}) {
  final String plain = _plainText(value);
  if (plain.isEmpty || max <= 0) return '';
  if (max <= 3) {
    final StringBuffer short = StringBuffer();
    var runes = 0;
    for (final String cluster in plain.characters) {
      final int n = cluster.runes.length;
      if (runes + n > max) break;
      short.write(cluster);
      runes += n;
    }
    return short.toString().trim();
  }
  final bool tooLong =
      plain.characters.length > max || plain.runes.length > max;
  if (!tooLong) return plain;
  final int budget = max - 3;
  final StringBuffer out = StringBuffer();
  var runes = 0;
  for (final String cluster in plain.characters) {
    final int n = cluster.runes.length;
    if (runes + n > budget) break;
    out.write(cluster);
    runes += n;
  }
  return '${out.toString().trimRight()}...';
}

final RegExp _plainUrlPattern = RegExp(
  r'''\b(?:https?://|www\.)[^\s"'<>)]+''',
  caseSensitive: false,
);

// JSON escapes slashes as `\/` and may spell them `\u002f`; either spelling
// of a URL is still a URL.
final RegExp _escapedUrlPattern = RegExp(
  r'''\b(?:https?|ftp):(?:\\u002[fF]|\\?/){2}[^\s"'<>)\]]+''',
  caseSensitive: false,
);

final RegExp _urlTokenPattern = RegExp(r'''[^\s"'<>]+''');
final RegExp _base64TokenPattern = RegExp(
  r'''(?<![A-Za-z0-9+/_-])([A-Za-z0-9+/_-]{12,}={0,2})(?![A-Za-z0-9+/_=-])''',
);

bool _hasPlainOrEscapedUrl(String text) =>
    _plainUrlPattern.hasMatch(text) || _escapedUrlPattern.hasMatch(text);

String? _decodePercentFully(String token) {
  if (!token.contains('%')) return null;
  var out = token;
  for (var i = 0; i < 3; i++) {
    try {
      final String next = Uri.decodeComponent(out);
      if (next == out) break;
      out = next;
    } catch (_) {
      return null;
    }
  }
  return out;
}

String? _decodeBase64Text(String token) {
  if (token.length < 12) return null;
  var normalized = token.replaceAll('-', '+').replaceAll('_', '/');
  while (normalized.length % 4 != 0) {
    normalized += '=';
  }
  try {
    final List<int> bytes = base64.decode(normalized);
    return utf8.decode(bytes, allowMalformed: false);
  } catch (_) {
    return null;
  }
}

bool _isUrlContainerKey(String key) {
  final String lower = key.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
  if (lower.isEmpty) return false;
  return lower == 'url' ||
      lower == 'urls' ||
      lower == 'uri' ||
      lower == 'href' ||
      lower == 'link' ||
      lower == 'links' ||
      lower == 'endpoint' ||
      lower == 'website' ||
      lower == 'webhook' ||
      lower == 'redirect' ||
      lower.startsWith('url') ||
      lower.endsWith('url') ||
      lower.endsWith('uri') ||
      lower.endsWith('href') ||
      lower.endsWith('link');
}

bool _isUrlPartTriggerKey(String key) {
  final String lower = key.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
  return lower == 'scheme' ||
      lower == 'protocol' ||
      lower == 'host' ||
      lower == 'hostname' ||
      lower == 'authority' ||
      lower == 'urlparts' ||
      lower == 'urlbase' ||
      lower == 'baseurl';
}

bool _isUrlPartKey(String key) {
  final String lower = key.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
  return _isUrlPartTriggerKey(key) ||
      lower == 'path' ||
      lower == 'query' ||
      lower == 'querystring' ||
      lower == 'search' ||
      lower == 'fragment' ||
      lower == 'port';
}

Object? _redactAllStringsToUrl(Object? value) {
  if (value is String) return value.trim().isEmpty ? value : '[url]';
  if (value is Map) {
    return <Object?, Object?>{
      for (final MapEntry<Object?, Object?> entry in value.entries)
        entry.key: _redactAllStringsToUrl(entry.value),
    };
  }
  if (value is List) {
    return <Object?>[for (final Object? item in value) _redactAllStringsToUrl(item)];
  }
  return value;
}

/// Replaces any URL-looking token in [value] with `[url]`. Used on local
/// logs, history, notifications and stored chat so a link opened from a peer
/// or typed locally is never copied into a file as a side effect.
String redactUrlsInText(String value) {
  var out = value;
  // A JSON document can split a URL across scheme/host/path keys, or carry it
  // inside a nested string. Parse it, redact the structure and write it back
  // only when something was removed.
  final String trimmed = out.trim();
  if (trimmed.length >= 2 &&
      ((trimmed.startsWith('{') && trimmed.endsWith('}')) ||
          (trimmed.startsWith('[') && trimmed.endsWith(']')))) {
    try {
      final Object? decoded = jsonDecode(trimmed);
      if (decoded is Map || decoded is List) {
        final Object? clean = redactUrlsInValue(decoded);
        if (jsonEncode(clean) != jsonEncode(decoded)) {
          return jsonEncode(clean);
        }
      }
    } catch (_) {
      // Not JSON: fall through to token redaction on the raw text.
    }
  }
  out = out.replaceAll(_plainUrlPattern, '[url]');
  out = out.replaceAll(_escapedUrlPattern, '[url]');
  // Percent-encoded URLs (including double encoding) are still links.
  out = out.replaceAllMapped(_urlTokenPattern, (Match m) {
    final String token = m.group(0)!;
    final String? decoded = _decodePercentFully(token);
    if (decoded != null && _hasPlainOrEscapedUrl(decoded)) return '[url]';
    return token;
  });
  // A base64-looking token whose decoded text is a URL is a link too.
  out = out.replaceAllMapped(_base64TokenPattern, (Match m) {
    final String token = m.group(0)!;
    final String? decoded = _decodeBase64Text(token);
    if (decoded != null &&
        (_hasPlainOrEscapedUrl(decoded) ||
            redactUrlsInText(decoded) != decoded)) {
      return '[url]';
    }
    return token;
  });
  return out;
}

/// The same URL redaction over arbitrary JSON-like data. Keys that name a URL
/// or a URL part are redacted whole, even when the URL was split across
/// several fields.
Object? redactUrlsInValue(Object? value) {
  if (value is String) return redactUrlsInText(value);
  if (value is Map) {
    final bool hasUrlParts = value.keys.any(
      (Object? key) => key != null && _isUrlPartTriggerKey(key.toString()),
    );
    final Map<Object?, Object?> out = <Object?, Object?>{};
    value.forEach((Object? key, Object? item) {
      final String keyText = key?.toString() ?? '';
      if (_isUrlContainerKey(keyText) ||
          (hasUrlParts && _isUrlPartKey(keyText))) {
        out[key] = _redactAllStringsToUrl(item);
      } else {
        out[key] = redactUrlsInValue(item);
      }
    });
    if (value is Map<String, dynamic>) {
      return <String, dynamic>{
        for (final MapEntry<Object?, Object?> entry in out.entries)
          entry.key.toString(): entry.value,
      };
    }
    return out;
  }
  if (value is List) {
    return <Object?>[for (final Object? item in value) redactUrlsInValue(item)];
  }
  return value;
}

/// True when [value] carries a URL-looking string or a structured URL field.
bool containsUrlInValue(Object? value) {
  if (value is String) return redactUrlsInText(value) != value;
  if (value is Map) {
    final String? firstNonEmpty = value.entries
        .where((MapEntry<Object?, Object?> e) =>
            e.key != null && _isUrlContainerKey(e.key.toString()))
        .map((MapEntry<Object?, Object?> e) => e.value?.toString() ?? '')
        .cast<String?>()
        .firstWhere((String? text) => text != null && text.trim().isNotEmpty,
            orElse: () => null);
    if (firstNonEmpty != null) return true;
    if (value.keys.any((Object? key) =>
        key != null && _isUrlPartTriggerKey(key.toString()))) {
      return true;
    }
    for (final Object? item in value.values) {
      if (containsUrlInValue(item)) return true;
    }
    return false;
  }
  if (value is List) {
    for (final Object? item in value) {
      if (containsUrlInValue(item)) return true;
    }
  }
  return false;
}
