// A fact, reminder, routine, learned phrase, remembered answer or profile
// rename a paired device shared, waiting for the phone's owner to say yes
// once. Nothing in a [SyncOffer] is adopted until the owner approves it; the
// card shows clean, plain words that match what approval will adopt.
import 'dart:convert';

import 'reminders.dart' show Reminder;
import 'routines.dart' show syncSafeRoutineFromJson;
import 'text_safety.dart';

enum SyncOfferKind { fact, reminder, routine, learned, defaultValue, profile }

class SyncOffer {
  const SyncOffer({
    required this.id,
    required this.kind,
    required this.peerId,
    required this.peerName,
    required this.payload,
    required this.createdAtMs,
  });

  final String id;
  final SyncOfferKind kind;
  final String peerId;
  final String peerName;
  final String payload;
  final int createdAtMs;

  static const int _previewLimit = 180;

  /// Removes line breaks, control characters, bidi marks/overrides,
  /// zero-width and private-use characters and orphan combining marks,
  /// collapses spaces and bounds the result on grapheme boundaries so a
  /// hostile name or preview cannot forge a second line, hide what comes after
  /// it, flip the text direction or cut an emoji/combining mark in half.
  static String cleanText(String value, {int max = _previewLimit}) =>
      cleanDisplayText(value, max: max);

  static String _shown(String value) {
    final String clean = cleanText(value);
    return clean.isEmpty ? 'No preview' : clean;
  }

  String get title {
    switch (kind) {
      case SyncOfferKind.fact:
        return 'Fact';
      case SyncOfferKind.reminder:
        return 'Reminder';
      case SyncOfferKind.routine:
        return 'Routine';
      case SyncOfferKind.learned:
        return 'Learned phrase';
      case SyncOfferKind.defaultValue:
        return 'Remembered answer';
      case SyncOfferKind.profile:
        return 'Profile rename';
    }
  }

  /// The peer name as safe display text.
  String get displayPeerName {
    final String clean = cleanText(peerName, max: 60);
    return clean.isEmpty ? 'Paired device' : clean;
  }

  /// A short, stable device code shown with the peer name so a peer that
  /// copies another device's name cannot pass for it on the Add card.
  String get displayPeerId => cleanText(peerId, max: 16);

  static String _dueLabel(DateTime dueAt) {
    final DateTime local = dueAt.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.year.toString().padLeft(4, '0')}-${two(local.month)}-'
        '${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
  }

  String get preview {
    switch (kind) {
      case SyncOfferKind.fact:
        return _shown(payload);
      case SyncOfferKind.reminder:
        final Reminder? reminder = Reminder.fromJsonLine(payload);
        if (reminder != null) {
          return _shown('${_dueLabel(reminder.dueAt)} — ${reminder.text}');
        }
        return _shown(payload);
      case SyncOfferKind.routine:
        try {
          final Object? raw = jsonDecode(payload);
          final routine = syncSafeRoutineFromJson(raw);
          if (routine != null) {
            final List<String> actions = <String>[];
            for (final step in routine.steps) {
              if (!actions.contains(step.action)) actions.add(step.action);
            }
            return _shown(
              '${routine.name} — ${routine.steps.length} steps: '
              '${actions.join(', ')}',
            );
          }
          if (raw is Map) {
            final String cleanName = cleanText(
              raw['name']?.toString() ?? '',
              max: 120,
            );
            return cleanName.isEmpty
                ? 'Invalid routine'
                : _shown('$cleanName — invalid routine');
          }
        } catch (_) {}
        return _shown(payload);
      case SyncOfferKind.learned:
        try {
          final Object? raw = jsonDecode(payload);
          if (raw is Map) {
            final String phrase = raw['phrase']?.toString() ?? '';
            final String meaning = raw['meaning']?.toString() ?? '';
            if (phrase.trim().isNotEmpty || meaning.trim().isNotEmpty) {
              return _shown('$phrase -> $meaning');
            }
          }
        } catch (_) {}
        return _shown(payload);
      case SyncOfferKind.defaultValue:
        try {
          final Object? raw = jsonDecode(payload);
          if (raw is Map) {
            final String key = raw['key']?.toString() ?? '';
            final Object? value = raw['value'];
            final String shown = value is String ? value : jsonEncode(value);
            if (key.trim().isNotEmpty) return _shown('$key: $shown');
          }
        } catch (_) {}
        return _shown(payload);
      case SyncOfferKind.profile:
        try {
          final Object? raw = jsonDecode(payload);
          if (raw is Map) {
            final List<String> parts = <String>[];
            final Object? user = raw['userName'];
            final Object? assistant = raw['assistantName'];
            if (user is String && user.trim().isNotEmpty) {
              parts.add('Your name: ${user.trim()}');
            }
            if (assistant is String && assistant.trim().isNotEmpty) {
              parts.add('Assistant name: ${assistant.trim()}');
            }
            if (parts.isNotEmpty) return _shown(parts.join(' · '));
          }
        } catch (_) {}
        return _shown(payload);
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'kind': kind.name,
    'peerId': peerId,
    'peerName': redactUrlsInText(peerName),
    'payload': redactUrlsInPayload(payload),
    'createdAtMs': createdAtMs,
  };

  /// A pending offer is stored before approval, so a URL inside a fact,
  /// reminder or other payload must not sit in state.json either. Structured
  /// JSON payloads are redacted field by field; plain text falls back to token
  /// redaction.
  static String redactUrlsInPayload(String value) {
    try {
      final Object? decoded = jsonDecode(value);
      if (decoded is Map || decoded is List) {
        return jsonEncode(redactUrlsInValue(decoded));
      }
    } catch (_) {}
    return redactUrlsInText(value);
  }

  static SyncOffer? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String id = raw['id']?.toString().trim() ?? '';
    final String kindName = raw['kind']?.toString() ?? '';
    final String peerId = raw['peerId']?.toString().trim() ?? '';
    final String peerName = raw['peerName']?.toString().trim() ?? '';
    final String payload = raw['payload']?.toString() ?? '';
    final Object? createdRaw = raw['createdAtMs'];
    final int created = createdRaw is num
        ? createdRaw.toInt()
        : int.tryParse(createdRaw?.toString() ?? '') ?? 0;
    if (id.isEmpty ||
        id.length > 200 ||
        peerId.isEmpty ||
        peerId.length > 200 ||
        peerName.length > 200 ||
        payload.isEmpty ||
        payload.length > 32 * 1024) {
      return null;
    }
    SyncOfferKind? kind;
    for (final SyncOfferKind value in SyncOfferKind.values) {
      if (value.name == kindName) {
        kind = value;
        break;
      }
    }
    if (kind == null) return null;
    return SyncOffer(
      id: id,
      kind: kind,
      peerId: peerId,
      peerName: peerName.isEmpty
          ? redactUrlsInText(peerId)
          : redactUrlsInText(peerName),
      payload: redactUrlsInPayload(payload),
      createdAtMs: created,
    );
  }
}
