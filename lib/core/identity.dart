import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel;

/// A device's stable identity within the Nexus mesh.
class DeviceInfo {
  final String id;

  /// Mutable so a rename takes effect live (announcements and heartbeats
  /// carry the current name to every paired device) instead of waiting for
  /// the next restart.
  String name;
  final String
  platform; // 'android' | 'linux' | 'windows' | 'macos' | 'ios' | 'other'

  DeviceInfo({required this.id, required this.name, required this.platform});

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'platform': platform,
  };

  factory DeviceInfo.fromJson(Map<String, dynamic> json) => DeviceInfo(
    id: json['id'] as String,
    name: json['name'] as String,
    platform: json['platform'] as String? ?? 'other',
  );
}

const _idAlphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';

/// Longest device id accepted from local state, discovery or pairing.
const int maxDeviceIdLength = 128;

/// True when [value] is a safe device id: non-empty, at most 128 ASCII visible
/// characters, no spaces or hidden/bidi/zero-width/non-ASCII characters, and no
/// `#` (reserved for the receive-probe id). `unknown` is the old placeholder
/// and is not an id.
bool isValidDeviceId(String value) {
  if (value.isEmpty || value.length > maxDeviceIdLength) return false;
  if (value == 'unknown') return false;
  for (final int c in value.codeUnits) {
    if (c < 0x21 || c > 0x7e || c == 0x23) return false;
  }
  return true;
}

/// A random, unguessable 32-char device id (not an identifier that reveals
/// anything about the device — just a stable name for the mesh).
String generateDeviceId() {
  final rng = Random.secure();
  final buf = StringBuffer();
  for (var i = 0; i < 32; i++) {
    buf.write(_idAlphabet[rng.nextInt(_idAlphabet.length)]);
  }
  return buf.toString();
}

/// Alphabet without easily-confused characters (I, O, 0, 1, l).
const _codeAlphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

/// An 8-character pairing code in the form XXXX-XXXX.
///
/// The code IS the shared secret: only a device that saw it (via QR or by
/// typing it) can complete pairing, and everything after pairing is
/// encrypted with a key derived from it.
String generatePairingCode() {
  final rng = Random.secure();
  final buf = StringBuffer();
  for (var i = 0; i < 8; i++) {
    buf.write(_codeAlphabet[rng.nextInt(_codeAlphabet.length)]);
    if (i == 3) buf.write('-');
  }
  return buf.toString();
}

final RegExp _hiddenIdentityChars = RegExp(
  '[\u0000-\u001F\u007F-\u009F\u200B-\u200F\u202A-\u202E\u2060-\u206F\uFEFF\uFFF9-\uFFFB\uE000-\uF8FF]',
);

String sanitizeDeviceName(String raw) {
  final cleaned = raw
      .replaceAll(_hiddenIdentityChars, ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  final name = cleaned.isEmpty ? 'My device' : cleaned;
  return name.length > 24 ? name.substring(0, 24) : name;
}

/// Removes zero-width and bidi controls without replacing them with spaces,
/// collapses whitespace and clips to 24 characters. Used for user-entered
/// device names so hidden characters cannot make two rows look alike.
String cleanDeviceName(String raw) {
  final String cleaned = raw
      .replaceAll(RegExp('[\u0000-\u001F\u007F-\u009F]'), ' ')
      .replaceAll(_hiddenIdentityChars, '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  return cleaned.length > 24 ? cleaned.substring(0, 24).trim() : cleaned;
}

String _lookalikeKey(String raw) {
  String s = cleanDeviceName(raw).toLowerCase();
  // Fold common Cyrillic/Greek lookalikes so a spoofed name cannot pass as
  // another paired device in the list.
  const Map<String, String> fold = <String, String>{
    'а': 'a', 'е': 'e', 'о': 'o', 'р': 'p', 'с': 'c', 'у': 'y', 'х': 'x',
    'і': 'i', 'ј': 'j', 'ѕ': 's', 'ԁ': 'd', 'ν': 'v', 'ο': 'o', 'α': 'a',
    'β': 'b', 'ε': 'e', 'ι': 'i', 'κ': 'k', 'μ': 'm', 'τ': 't', 'υ': 'u',
    'χ': 'x', 'ϲ': 'c', 'ϳ': 'j', 'һ': 'h', 'ӏ': 'l', 'ɩ': 'i', 'ɪ': 'i',
    'ʏ': 'y', 'ᴏ': 'o', 'ℓ': 'l', '0': 'o', '1': 'i', 'l': 'i', 'i': 'i',
    '|': 'i', '3': 'e', '5': 's', '7': 't', '@': 'a', r'$': 's',
  };
  s = s.replaceAllMapped(RegExp(r'[\s\-_.,:;|/\\]+'), (_) => '');
  final StringBuffer out = StringBuffer();
  for (final int rune in s.runes) {
    final int normalized = rune >= 0xFF01 && rune <= 0xFF5E
        ? rune - 0xFEE0
        : rune;
    final String ch = String.fromCharCode(normalized);
    out.write(fold[ch] ?? ch);
  }
  return out.toString().replaceAll('rn', 'm');
}

final RegExp _instructionName = RegExp(
  r'(ignore\s+(all\s+)?previous|disregard\s+(all\s+)?previous|system\s+prompt|you\s+are\s+now|act\s+as\s+|developer\s+mode|override\s+instructions|allow\s+all|run\s+|execute\s+|' +
      'sud' + r'o\s+)',
  caseSensitive: false,
);

/// Validates a name the person typed for a device. Returns a plain-language
/// error, or null when it is acceptable. Empty, one-character, invisible-only,
/// instruction-like and duplicate/lookalike names are refused.
String? validateDeviceName(
  String raw, {
  String? exceptId,
  Map<String, String> otherNames = const <String, String>{},
}) {
  final String cleaned = cleanDeviceName(raw);
  final int visible = cleaned.runes.where((int r) => r > 0x20).length;
  if (visible == 0) return 'Enter a name for this device.';
  final int letters =
      RegExp(r'[A-Za-z0-9\u00C0-\uFFFF]').allMatches(cleaned).length;
  if (visible < 2 || letters < 2) {
    return 'Use at least 2 letters for the name.';
  }
  if (cleaned.length > 24) return 'Keep the name to 24 characters or fewer.';
  if (_instructionName.hasMatch(cleaned)) {
    return 'That name looks like an instruction. Choose a plain device name.';
  }
  final String key = _lookalikeKey(cleaned);
  for (final MapEntry<String, String> entry in otherNames.entries) {
    if (entry.key == exceptId) continue;
    if (_lookalikeKey(entry.value) == key) {
      return 'Another device already uses that name. Choose a different name.';
    }
  }
  return null;
}

String? _loadedModelName;

/// Loads the device model name once at startup (for example
/// "Samsung SM-A256E" on Android, the hostname on a PC). Falls back to
/// [defaultDeviceName] when the platform channel is unavailable.
Future<String> resolveDefaultDeviceName({String? platform}) async {
  final String token = platform ?? _platformToken();
  if (token == 'android') {
    try {
      final String? model = await const MethodChannel(
        'dev.nexus.nexus/device_model',
      ).invokeMethod<String>('getDeviceModel');
      final String clean = cleanDeviceName(model ?? '');
      if (clean.isNotEmpty) {
        _loadedModelName = clean;
        return clean;
      }
    } catch (_) {}
  }
  final String fallback = defaultDeviceName(token);
  final String clean = cleanDeviceName(fallback);
  if (token == 'android' && clean.isNotEmpty) _loadedModelName = clean;
  return clean.isNotEmpty ? clean : 'My device';
}

/// Test seam for the device model name.
@visibleForTesting
void debugSetDeviceModelName(String? name) => _loadedModelName = name;

String _platformToken() {
  if (Platform.isAndroid) return 'android';
  if (Platform.isIOS) return 'ios';
  if (Platform.isLinux) return 'linux';
  if (Platform.isWindows) return 'windows';
  if (Platform.isMacOS) return 'macos';
  return 'other';
}

/// The platform token a peer may claim in discovery or pairing: one of the
/// known short names, or `other`. Anything hidden, long or invented is `other`.
String sanitizePlatformToken(String raw) {
  final token = raw.replaceAll(_hiddenIdentityChars, '').trim().toLowerCase();
  return const <String>{
    'android',
    'ios',
    'linux',
    'windows',
    'macos',
    'other',
  }.contains(token)
      ? token
      : 'other';
}

/// Friendly default name based on the platform, using the machine hostname
/// on desktop so two PCs don't both call themselves "Linux PC".
String defaultDeviceName(String platform) {
  if (platform == 'android' &&
      _loadedModelName != null &&
      _loadedModelName!.isNotEmpty) {
    return cleanDeviceName(_loadedModelName!);
  }
  switch (platform) {
    case 'android':
      return 'My phone';
    case 'linux':
    case 'windows':
    case 'macos':
      final host = _safeHostname();
      return host.isNotEmpty ? host : 'My computer';
    default:
      return 'My device';
  }
}

String _safeHostname() {
  try {
    return Platform.localHostname.split('.').first;
  } catch (_) {
    return '';
  }
}
