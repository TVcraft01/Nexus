// The conversation, saved between launches.
//
// A chat that forgets is not an assistant, it is a search box: the user's
// second question is usually about the first answer, and an app that opens on
// the welcome screen every morning throws the thing they were working on away.
// So the thread lives on disk, and this file is the one place that knows how it
// gets there and what it is made of.
//
// The app now keeps more than one thread. A [ChatSession] is one conversation
// with its own title and timestamps; [ChatLog] is the list of them and one
// active id. The old single-thread storage format is still read — it becomes
// one session, so an update never loses the conversation somebody was already
// having. The API the screen uses (`entries`, `save`, `clear`) still speaks
// about the active session, which is why the composer did not have to learn
// about sessions at all.
//
// Deliberately a *store of lines* rather than the screen's message type: a
// bubble is a drawing decision (this one is mine, that one is still being
// written), and a file that carried it would be a file that has to be migrated
// every time the shell changes how it paints. [ChatEntry] is the smallest thing
// that can be read back into a bubble — who said it, what they said, and whether
// it was the shell admitting it could not answer.
library;

import 'private_file.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io'
    show
        Directory,
        File,
        FileMode,
        FileSystemException,
        FileSystemEntity,
        FileSystemEntityType,
        Platform,
        Process,
        ProcessResult;

import 'package:flutter/foundation.dart'
    show
        ChangeNotifier,
        VoidCallback,
        debugPrint,
        immutable,
        listEquals,
        visibleForTesting;
import 'package:path_provider/path_provider.dart'
    show getApplicationDocumentsDirectory;
import 'package:shared_preferences/shared_preferences.dart';

import 'file_path_limits.dart' show kMaxEntryNameChars;
import 'text_safety.dart' show redactUrlsInText;
import 'thought.dart'
    show NexusThoughtSplit, splitNexusThought, stripControlTags;

/// What a stored answer is replaced with when it is one of the old
/// key-value hallucinations.
///
/// A model asked to name a song sometimes answered as a record instead of a
/// sentence — `song: Yesterday, artist: The Beatles` — and those lines were
/// saved like any other answer. They are not a description of anything the app
/// did, and leaving them in the thread is leaving a lie in the user's history.
/// The text is named here so the migration and its test cannot disagree about
/// what the replacement says.
const String kOldHallucinationText = '[Old hallucination removed]';

/// What an old "my vision module is not installed" answer becomes now that
/// the module is active.
///
/// The sentence was true when it was written and is a lie in the user's
/// history now. It is replaced as a line of its own so the old refusal does not
/// sit next to the photo it was about as though the app still could not see it.
const String kVisionActiveText = '[Vision module now active]';

/// Resource limits for stored conversations. A restored or synced file is not
/// trusted to be small: these caps keep a huge row or a huge store from taking
/// the app down on launch while ordinary conversations stay far below them.
const int kMaxChatEntryTextChars = 20000;
const int kMaxChatReasoningChars = 8000;
const int kMaxChatTitleChars = 120;
const int kMaxChatEntriesPerSession = 500;
const int kMaxChatSessions = 100;
const int kMaxChatStoreBytes = 8 * 1024 * 1024;

/// True only for an existing regular file that is not a symlink, hardlink,
/// sparse placeholder, device or FIFO. Storage paths are checked before any
/// read or write, so a crafted or swapped path can never reach another file.
bool _isStrictRegularFileSync(String path) {
  final FileSystemEntityType type = FileSystemEntity.typeSync(
    path,
    followLinks: false,
  );
  if (type != FileSystemEntityType.file) return false;
  if (Platform.isLinux || Platform.isMacOS) {
    try {
      final ProcessResult result = Process.runSync(
        'stat',
        Platform.isMacOS
            ? <String>['-f', '%l', '--', path]
            : <String>['-c', '%h', '--', path],
      );
      if (result.exitCode != 0) return false;
      if ((result.stdout as String).trim() != '1') return false;
    } on Object {
      return false;
    }
  }
  return true;
}

/// A Nexus chat folder must be a real directory (or not exist yet). It must
/// not be a symlink, device or file that could redirect writes elsewhere.
bool _isSafeDirectoryPathSync(String path) {
  final FileSystemEntityType type = FileSystemEntity.typeSync(
    path,
    followLinks: false,
  );
  return type == FileSystemEntityType.directory ||
      type == FileSystemEntityType.notFound;
}

/// Session ids stored on disk are not allowed to look like paths or carry
/// control characters. The generated ids are plain ASCII tokens.
bool _isSafeStoredSessionId(String id) {
  if (id.isEmpty || id.length > 128) return false;
  if (id == '.' || id == '..') return false;
  for (final int code in id.codeUnits) {
    if (code < 0x20 || code == 0x7f || code == 0x2f || code == 0x5c) {
      return false;
    }
  }
  return true;
}

/// A peer-supplied display name is metadata, never a path. Strip folder parts
/// and control characters, reject `..`, and keep only a short basename.
String? _safeAttachmentName(Object? raw) {
  if (raw is! String) return null;
  String name = raw.trim();
  if (name.isEmpty) return null;
  final int slash = name.lastIndexOf('/');
  final int backslash = name.lastIndexOf('\\');
  final int cut = slash > backslash ? slash : backslash;
  if (cut >= 0) name = name.substring(cut + 1);
  final StringBuffer cleaned = StringBuffer();
  for (final int code in name.codeUnits) {
    if (code < 0x20 || code == 0x7f) continue;
    cleaned.writeCharCode(code);
  }
  name = cleaned.toString().trim();
  if (name.isEmpty || name == '.' || name == '..') return null;
  return redactUrlsInText(_clipStored(name, kMaxEntryNameChars));
}

String? _safeEntryId(Object? raw) {
  if (raw is! String) return null;
  final String id = raw.trim();
  if (id.isEmpty || id.length > 128) return null;
  for (final int code in id.codeUnits) {
    if (code < 0x20 || code == 0x7f) return null;
  }
  return id;
}

/// Small deterministic 32-bit FNV-1a hash. Used only to name conflict copies
/// so two devices that see the same conflict choose the same winner and id.
String _stableHash(String input) {
  int hash = 0x811c9dc5;
  for (final int code in input.codeUnits) {
    hash ^= code;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}

String _entryContentFingerprint(ChatEntry entry) {
  final Map<String, Object?> row = Map<String, Object?>.of(entry.toJson())
    ..remove('id')
    ..remove('at');
  return _stableHash(jsonEncode(row));
}

String _clipStored(String text, int max) {
  if (text.length <= max) return text;
  if (max <= 1) return '…';
  return '${text.substring(0, max - 1)}…';
}

/// The keys the old invented answers used, at the start of a line.
///
/// Anchored to a line rather than to the whole message so a record inside a
/// longer answer is caught too, and deliberately limited to the fields those
/// answers invented. A sentence that merely mentions a title — "the title is on
/// the cover" — does not have a colon after the word and is left alone.
final RegExp _oldKeyValueLine = RegExp(
  r'(^|\n)\s*(?:song|title|artist|album)\s*:\s*\S',
  caseSensitive: false,
);

/// The same record written inline, inside a sentence, as two known fields
/// separated by a comma: "Here it is: song: Yesterday, artist: The Beatles".
/// Two known keys — not one — so ordinary prose that happens to mention a
/// title is still left alone.
final RegExp _oldKeyValuePair = RegExp(
  r'\b(?:song|title|artist|album)\s*:\s*[^\n,]+,\s*'
  r'(?:song|title|artist|album)\s*:',
  caseSensitive: false,
);

/// Whether [text] is one of the old key-value hallucinations.
bool looksLikeOldHallucination(String text) =>
    _oldKeyValueLine.hasMatch(text) || _oldKeyValuePair.hasMatch(text);

/// The sentence the app used before ML Kit was installed. Matched anywhere in
/// the line, because it was written as one sentence and may have been quoted.
final RegExp _oldVisionNotice = RegExp(
  r'vision module is not installed',
  caseSensitive: false,
);

/// Whether [text] is the old "no vision module" notice.
bool looksLikeOldVisionNotice(String text) => _oldVisionNotice.hasMatch(text);

/// One line of the conversation, as it is stored.
///
/// [thinking] is deliberately absent: a placeholder is the screen saying "an
/// answer is on its way", and a placeholder read back after a crash would be a
/// promise with nobody left to keep it.
@immutable
class ChatEntry {
  const ChatEntry(
    this.text, {
    this.mine = false,
    this.failed = false,
    this.system = false,
    this.ok = true,
    this.imagePath,
    this.imagePaths = const <String>[],
    this.filePath,
    this.attachmentName,
    this.visionText,
    this.visionLabels = const <String>[],
    this.reasoning,
    this.sourceLabel,
    this.id,
    this.at,
  });

  /// What was said, exactly as it was said. Never empty on the way in: an empty
  /// line is not a turn, it is a gap.
  final String text;

  /// True for the user's own side of the thread.
  final bool mine;

  /// True for a red notice where an answer would have been — the shell talking
  /// about itself, not the assistant answering. Kept, because a user who comes
  /// back to a conversation wants to see that their question went unanswered.
  final bool failed;

  /// True for a line the shell *did* something to make: "Flashlight on." It is
  /// not the assistant speaking, so it is never handed to the model as history,
  /// and it is stored because a resumed conversation with the action missing
  /// would read as though nothing had happened.
  final bool system;

  /// Whether a [system] line reports a success ([true], the default and the
  /// only value for any other kind of line) or a refusal. Drives the icon, and
  /// nothing else.
  final bool ok;

  /// Where an attached photo or screenshot lives, if this line carries one.
  /// [text] is its caption ("Photo attached"), so an attachment is stored as an
  /// ordinary line plus one path — no second kind of entry, and a thread read
  /// by a build that predates attachments loses the picture, not the line.
  final String? imagePath;

  /// Every picture this line carries. Empty for a line without one; a single
  /// [imagePath] is kept beside it because every older build and every piece of
  /// history written before multi-image turns reads that field.
  final List<String> imagePaths;

  /// Where a picked document lives, if this line carries one. Separate from
  /// [imagePath] because a document is not decoded as a picture — the thread
  /// draws a file chip from its name — and a build that predates it loses the
  /// chip, not the line.
  final String? filePath;

  /// The document's original name, when it is not recoverable from the caption
  /// (the stored copy is renamed with a timestamp). Optional so every file
  /// written before this field still reads.
  final String? attachmentName;

  /// What ML Kit read in the attached picture, if anything. Kept beside the
  /// picture rather than inside its caption so the bubble can show the evidence
  /// under the image and still keep "Photo attached" as the line the brain and
  /// the transcript see.
  final String? visionText;

  /// The object labels ML Kit found, best first. Empty for a line without an
  /// image, or for an image where nothing was recognised.
  final List<String> visionLabels;

  /// The model's `<thought>` text, kept so a reopened answer still has the
  /// collapsible reasoning bubble above it. It is never sent back to the model
  /// as conversation history — see `_historyBefore` in `main_ui.dart`.
  final String? reasoning;

  /// The paired device that answered, when the reply came over the mesh.
  /// Null for a local answer and for every line written before phase A.
  final String? sourceLabel;

  /// Stable identity across devices for chat sync. Older files have none;
  /// [ChatLog.attach] stamps them once so two devices agree on the same line.
  final String? id;

  /// When this line was added, in microseconds since the epoch. Gives every
  /// device the same order even when two devices wrote while offline.
  final int? at;

  /// A copy with sync identity attached; every spoken word and flag is kept.
  ChatEntry withSyncMeta({required String id, required int at}) => ChatEntry(
    text,
    mine: mine,
    failed: failed,
    system: system,
    ok: ok,
    imagePath: imagePath,
    imagePaths: imagePaths,
    filePath: filePath,
    attachmentName: attachmentName,
    visionText: visionText,
    visionLabels: visionLabels,
    reasoning: reasoning,
    sourceLabel: sourceLabel,
    id: id,
    at: at,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'text': redactUrlsInText(text),
    'mine': mine,
    'failed': failed,
    // Omitted when false/untrue so the stored shape of a plain turn is exactly
    // what earlier builds wrote.
    if (system) 'system': true,
    if (!ok) 'ok': false,
    if (imagePath != null) 'image': imagePath,
    if (imagePaths.length > 1) 'images': imagePaths,
    if (filePath != null) 'file': filePath,
    if (_safeAttachmentName(attachmentName) != null)
      'attachmentName': _safeAttachmentName(attachmentName),
    // OCR text is never written to disk or sent to a paired device. It is
    // evidence about what was on screen, not conversation to keep.
    if (visionLabels.isNotEmpty)
      'visionLabels': <String>[
        for (final String label in visionLabels) redactUrlsInText(label),
      ],
    if (reasoning != null && reasoning!.trim().isNotEmpty)
      'reasoning': redactUrlsInText(reasoning!),
    if (sourceLabel != null && sourceLabel!.trim().isNotEmpty)
      'sourceLabel': redactUrlsInText(sourceLabel!),
    if (id != null && id!.isNotEmpty) 'id': id,
    if (at != null) 'at': at,
  };

  /// The copy that travels to paired devices: words, side, flags, answer
  /// source and reasoning. Local file paths never leave the device that has
  /// the picture or document.
  Map<String, Object?> toSyncJson() => <String, Object?>{
    'text': redactUrlsInText(text),
    'mine': mine,
    if (failed) 'failed': true,
    if (system) 'system': true,
    if (!ok) 'ok': false,
    if (_safeAttachmentName(attachmentName) != null)
      'attachmentName': _safeAttachmentName(attachmentName),
    // OCR text is never written to disk or sent to a paired device. It is
    // evidence about what was on screen, not conversation to keep.
    if (visionLabels.isNotEmpty)
      'visionLabels': <String>[
        for (final String label in visionLabels) redactUrlsInText(label),
      ],
    if (reasoning != null && reasoning!.trim().isNotEmpty)
      'reasoning': redactUrlsInText(reasoning!),
    if (sourceLabel != null && sourceLabel!.trim().isNotEmpty)
      'sourceLabel': redactUrlsInText(sourceLabel!),
    if (id != null && id!.isNotEmpty) 'id': id,
    if (at != null) 'at': at,
  };

  /// Every image path, with the legacy single [imagePath] folded in.
  List<String> get allImagePaths => imagePaths.isNotEmpty
      ? imagePaths
      : (imagePath == null ? const <String>[] : <String>[imagePath!]);

  /// Reads one stored line. Null for anything that is not one — a file half
  /// written by a killed process is not a reason to lose the rest of it.
  static ChatEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? text = raw['text'];
    if (text is! String || text.trim().isEmpty) return null;
    final Object? image = raw['image'];
    final Object? images = raw['images'];
    final Object? file = raw['file'];
    final Object? attachmentName = raw['attachmentName'];
    final List<String> imagePaths = <String>[];
    if (images is List) {
      for (final Object? path in images) {
        if (path is String && path.trim().isNotEmpty) {
          if (imagePaths.length >= 20) break;
          imagePaths.add(_clipStored(path.trim(), 4096));
        }
      }
    }
    if (imagePaths.isEmpty && image is String && image.isNotEmpty) {
      imagePaths.add(_clipStored(image, 4096));
    }
    final bool mine = raw['mine'] == true;
    final bool system = raw['system'] == true;
    String loadedText = _clipStored(text, kMaxChatEntryTextChars);
    String? reasoning =
        raw['reasoning'] is String &&
            (raw['reasoning'] as String).trim().isNotEmpty
        ? _clipStored(
            (raw['reasoning'] as String).trim(),
            kMaxChatReasoningChars,
          )
        : null;
    // An answer written before this build stored reasoning separately kept the
    // model's working-out in [text]. Read it back through the same splitter the
    // live screen uses, so a reopened conversation has a collapsed grey bubble
    // instead of the assistant narrating its thoughts. Only the assistant's
    // own lines: the user's words and the shell's notices are never parsed.
    if (!mine && !system) {
      final NexusThoughtSplit split = splitNexusThought(loadedText);
      final String thought = split.reasoning.trim();
      if (reasoning == null && thought.isNotEmpty) {
        reasoning = thought;
      }
      final String answer = split.answer.trim();
      if (answer.isNotEmpty) {
        loadedText = answer;
      } else {
        // A reply that was only control tags has no words left; keep the
        // cleaned (empty) text so no raw tag can survive in the log.
        loadedText = stripControlTags(loadedText).trim();
      }
      if (reasoning != null) {
        final String cleanedReasoning = stripControlTags(reasoning).trim();
        reasoning = cleanedReasoning.isEmpty ? null : cleanedReasoning;
      }
    }
    // Older builds stored OCR text here; it is deliberately not read back, so
    // the next save scrubs it from disk and sync.
    final Object? labels = raw['visionLabels'];
    final List<String> visionLabels = <String>[];
    if (labels is List) {
      for (final Object? label in labels) {
        if (label is String && label.trim().isNotEmpty) {
          if (visionLabels.length >= 20) break;
          visionLabels.add(_clipStored(label.trim(), 200));
        }
      }
    }
    final Object? rawId = raw['id'];
    final Object? rawAt = raw['at'];
    return ChatEntry(
      redactUrlsInText(loadedText),
      mine: mine,
      failed: raw['failed'] == true,
      system: system,
      ok: raw['ok'] != false,
      imagePath: imagePaths.isEmpty ? null : imagePaths.first,
      imagePaths: imagePaths,
      filePath: file is String && file.isNotEmpty
          ? _clipStored(file, 4096)
          : null,
      attachmentName: _safeAttachmentName(attachmentName),
      visionText: null,
      visionLabels: <String>[
        for (final String label in visionLabels) redactUrlsInText(label),
      ],
      reasoning: reasoning == null ? null : redactUrlsInText(reasoning),
      sourceLabel:
          raw['sourceLabel'] is String &&
              (raw['sourceLabel'] as String).trim().isNotEmpty
          ? redactUrlsInText(
              _clipStored((raw['sourceLabel'] as String).trim(), 200),
            )
          : null,
      id: _safeEntryId(rawId),
      at: rawAt is num && rawAt.toInt() > 0 ? rawAt.toInt() : null,
    );
  }

  /// Reads one line that arrived over chat sync. Local paths are stripped so a
  /// peer can never point this device at a file it does not own. System lines
  /// are local-only: a hostile peer must not be able to inject a trusted
  /// "System: approved" notice or fake action sheet into the thread.
  static ChatEntry? fromSyncJson(Object? raw) {
    if (raw is! Map) return null;
    if (raw['system'] == true) return null;
    final Map<String, Object?> clean = <String, Object?>{};
    raw.forEach((Object? key, Object? value) {
      if (key is String &&
          key != 'system' &&
          key != 'image' &&
          key != 'images' &&
          key != 'file' &&
          key != 'imagePath' &&
          key != 'imagePaths' &&
          key != 'filePath') {
        clean[key] = value;
      }
    });
    return ChatEntry.fromJson(clean);
  }

  @override
  String toString() => 'ChatEntry(${mine ? 'me' : 'nexus'}: $text)';
}

/// One conversation: its lines, when it began, and when it was last spoken in.
///
/// [title] is derived rather than stored. A stored title would be a copy of the
/// first user line, and a copy is a thing that can disagree with the line it
/// copied after a migration. The first line the user typed is the title; an
/// empty session is called "New chat".
@immutable
class ChatSession {
  const ChatSession({
    required this.id,
    required this.createdAt,
    required this.updatedAt,
    this.entries = const <ChatEntry>[],
    this.customTitle,
    this.pinned = false,
    this.localOnly = false,
    this.incognito = false,
    this.metaRevision = 0,
  });

  /// Stable across restarts, and never shown. The drawer uses it to say which
  /// row is the one on screen.
  final String id;

  final DateTime createdAt;

  /// The time of the newest line, or the creation time for an empty session.
  /// This is what groups a session under Today, Yesterday, and so on.
  final DateTime updatedAt;

  final List<ChatEntry> entries;

  /// A title the user typed. Null is the common case: the first thing they
  /// said is a better title than anything the app could invent.
  final String? customTitle;

  /// True when the user pinned this conversation to the top of the drawer.
  final bool pinned;

  /// When true this chat never leaves this device: it is not sent to paired
  /// devices, and turning it on removes the copy other devices already have.
  final bool localOnly;

  /// Private chat: never syncs, whichever way [localOnly] is set.
  final bool incognito;

  /// Monotonic counter for title and pin changes. It lets a rename or pin win
  /// on order of edits, not on whichever device's clock looks newer.
  final int metaRevision;

  /// The sentence a drawer row shows.
  String get title {
    final String? named = customTitle?.trim();
    if (named != null && named.isNotEmpty) {
      return named.length <= 42 ? named : '${named.substring(0, 41)}…';
    }
    for (final ChatEntry entry in entries) {
      final String text = entry.text.trim();
      if (entry.mine && !entry.system && text.isNotEmpty) {
        final String line = text.replaceAll(RegExp(r'\s+'), ' ');
        return line.length <= 42 ? line : '${line.substring(0, 41)}…';
      }
    }
    return 'New chat';
  }

  /// True when there is nothing to reopen.
  bool get isEmpty => entries.isEmpty;

  ChatSession copyWith({
    DateTime? updatedAt,
    List<ChatEntry>? entries,
    String? customTitle,
    bool? pinned,
    bool? localOnly,
    bool? incognito,
    int? metaRevision,
  }) => ChatSession(
    id: id,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    entries: entries ?? this.entries,
    customTitle: customTitle ?? this.customTitle,
    pinned: pinned ?? this.pinned,
    localOnly: localOnly ?? this.localOnly,
    incognito: incognito ?? this.incognito,
    metaRevision: metaRevision ?? this.metaRevision,
  );

  /// True when this chat may be sent to paired devices at all.
  bool get syncable => !localOnly && !incognito;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'createdAt': createdAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
    if (customTitle != null) 'title': redactUrlsInText(customTitle!),
    if (pinned) 'pinned': true,
    if (localOnly) 'localOnly': true,
    if (incognito) 'incognito': true,
    if (metaRevision > 0) 'metaRevision': metaRevision,
    'entries': <Map<String, Object?>>[
      for (final ChatEntry entry in entries) entry.toJson(),
    ],
  };

  /// The copy that travels to paired devices. Filters are local choices: a
  /// syncable session never carries them, and only the newest lines are sent
  /// so one huge conversation cannot exceed the mesh frame.
  Map<String, Object?> toSyncJson({int maxEntries = 200}) {
    final List<ChatEntry> rows = entries.length > maxEntries
        ? entries.sublist(entries.length - maxEntries)
        : entries;
    return <String, Object?>{
      'id': id,
      'createdAt': createdAt.toIso8601String(),
      'updatedAt': updatedAt.toIso8601String(),
      if (customTitle != null) 'title': redactUrlsInText(customTitle!),
      if (pinned) 'pinned': true,
      if (metaRevision > 0) 'metaRevision': metaRevision,
      'entries': <Map<String, Object?>>[
        for (final ChatEntry entry in rows)
          if (!entry.system) entry.toSyncJson(),
      ],
    };
  }

  /// Reads one stored session. Null when there is no usable id or date — a
  /// session with no id cannot be selected, and one with no date cannot be
  /// grouped without inventing a time.
  static ChatSession? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String id = (raw['id'] as String?)?.trim() ?? '';
    if (id.isEmpty || id.length > 128) return null;
    if (!_isSafeStoredSessionId(id)) return null;
    final DateTime? created = DateTime.tryParse(
      (raw['createdAt'] as String?) ?? '',
    );
    final DateTime? updated = DateTime.tryParse(
      (raw['updatedAt'] as String?) ?? '',
    );
    if (created == null || updated == null) return null;
    final List<ChatEntry> entries = <ChatEntry>[];
    final Object? rows = raw['entries'];
    if (rows is List) {
      final Iterable<Object?> keptRows = rows.length > kMaxChatEntriesPerSession
          ? rows.sublist(rows.length - kMaxChatEntriesPerSession)
          : rows;
      for (final Object? row in keptRows) {
        final ChatEntry? entry = ChatEntry.fromJson(row);
        if (entry != null) entries.add(entry);
      }
    }
    final String? title = (raw['title'] as String?)?.trim();
    final Object? rawMeta = raw['metaRevision'];
    final int metaRevision =
        rawMeta is int && rawMeta > 0 && rawMeta <= 1000000000 ? rawMeta : 0;
    return ChatSession(
      id: id,
      createdAt: created,
      updatedAt: updated,
      entries: entries,
      customTitle: title == null || title.isEmpty
          ? null
          : redactUrlsInText(_clipStored(title, kMaxChatTitleChars)),
      pinned: raw['pinned'] == true,
      localOnly: raw['localOnly'] == true,
      incognito: raw['incognito'] == true,
      metaRevision: metaRevision,
    );
  }

  /// Reads one session that arrived over chat sync. Remote sessions are always
  /// syncable; any entry without identity gets a deterministic fallback so two
  /// devices still merge without duplicating it.
  static ChatSession? fromSyncJson(Object? raw) {
    if (raw is! Map) return null;
    final String id = (raw['id'] as String?)?.trim() ?? '';
    if (id.isEmpty || id.length > 128) return null;
    if (!_isSafeStoredSessionId(id)) return null;
    final DateTime? created = DateTime.tryParse(
      (raw['createdAt'] as String?) ?? '',
    );
    final DateTime? updated = DateTime.tryParse(
      (raw['updatedAt'] as String?) ?? '',
    );
    if (created == null || updated == null) return null;
    final List<ChatEntry> entries = <ChatEntry>[];
    final Object? rows = raw['entries'];
    if (rows is List) {
      int index = 0;
      final Iterable<Object?> keptRows =
          rows.length > kMaxChatEntriesPerSession
          ? rows.sublist(rows.length - kMaxChatEntriesPerSession)
          : rows;
      for (final Object? row in keptRows) {
        final ChatEntry? entry = ChatEntry.fromSyncJson(row);
        if (entry == null) continue;
        final String? entryId = entry.id;
        final int? entryAt = entry.at;
        entries.add(
          (entryId == null || entryAt == null)
              ? entry.withSyncMeta(
                  id: '$id-e${entryId ?? index}',
                  at: updated.microsecondsSinceEpoch + index,
                )
              : entry,
        );
        index++;
      }
    }
    final String? title = (raw['title'] as String?)?.trim();
    final Object? rawMeta = raw['metaRevision'];
    final int metaRevision =
        rawMeta is int && rawMeta > 0 && rawMeta <= 1000000000 ? rawMeta : 0;
    return ChatSession(
      id: id,
      createdAt: created,
      updatedAt: updated,
      entries: entries,
      customTitle: title == null || title.isEmpty
          ? null
          : redactUrlsInText(_clipStored(title, kMaxChatTitleChars)),
      pinned: raw['pinned'] == true,
      metaRevision: metaRevision,
    );
  }

  @override
  String toString() => 'ChatSession($id, "$title", ${entries.length})';
}

/// The heading a drawer puts a conversation under, from the day it was last
/// used. The boundaries are calendar days rather than 24-hour periods: a chat
/// from 11:50 last night is "Yesterday" at 00:10, not "Today" because only
/// twenty minutes have passed.
String chatDateGroup(DateTime updatedAt, DateTime now) {
  final DateTime day = DateTime(now.year, now.month, now.day);
  final DateTime then = DateTime(
    updatedAt.year,
    updatedAt.month,
    updatedAt.day,
  );
  final int days = day.difference(then).inDays;
  if (days <= 0) return 'Today';
  if (days == 1) return 'Yesterday';
  if (days <= 7) return 'Previous 7 Days';
  return 'Older';
}

/// Storage behind the conversation: injectable so a test lives in memory and a
/// phone persists across restarts.
abstract class ChatLogStore {
  Future<List<ChatEntry>?> read();

  Future<void> write(List<ChatEntry> entries);
}

/// In-memory implementation for tests.
class MemoryChatLogStore implements ChatLogStore {
  MemoryChatLogStore([List<ChatEntry>? initial])
    : _entries = initial == null ? null : List<ChatEntry>.of(initial);

  /// Null means "nothing has ever been written", which is a different answer
  /// from an empty list — see [ChatLog.attach].
  List<ChatEntry>? _entries;

  @override
  Future<List<ChatEntry>?> read() async =>
      _entries == null ? null : List<ChatEntry>.of(_entries!);

  @override
  Future<void> write(List<ChatEntry> entries) async {
    _entries = List<ChatEntry>.of(entries);
  }
}

/// Everything the session list needs, read and written together so the active
/// id cannot point at a session a half-finished write forgot.
@immutable
class ChatSessionData {
  const ChatSessionData({
    required this.sessions,
    this.activeId,
    this.deletedAt = const <String, int>{},
  });

  final List<ChatSession> sessions;
  final String? activeId;

  /// Session ids deleted here, and when. Kept so a device that was offline
  /// still deletes the conversation when it comes back.
  final Map<String, int> deletedAt;
}

/// The envelope both stores write. One function so the file in documents and
/// the legacy preference cannot disagree about the format.
String encodeStoredSessions(
  List<ChatSession> sessions,
  String? activeId, {
  Map<String, int> deleted = const <String, int>{},
}) => jsonEncode(<String, Object?>{
  'version': 2,
  'active': activeId,
  if (deleted.isNotEmpty) 'deleted': deleted,
  'sessions': <Map<String, Object?>>[
    for (final ChatSession session in sessions) session.toJson(),
  ],
});

/// Reads [encodeStoredSessions]'s output, or null when it is missing or not
/// the shape this build writes.
ChatSessionData? decodeStoredSessions(String? raw) {
  if (raw == null) return null;
  if (raw.length > kMaxChatStoreBytes) return null;
  Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } catch (_) {
    debugPrint('CHAT: the stored sessions could not be read');
    return null;
  }
  if (decoded is! Map) return null;
  final Object? rows = decoded['sessions'];
  if (rows is! List) return null;
  final List<ChatSession> sessions = <ChatSession>[];
  for (final Object? row in rows) {
    if (sessions.length >= kMaxChatSessions) break;
    final ChatSession? session = ChatSession.fromJson(row);
    if (session != null) sessions.add(session);
  }
  final Map<String, int> deleted = <String, int>{};
  final Object? rawDeleted = decoded['deleted'];
  if (rawDeleted is Map) {
    rawDeleted.forEach((Object? key, Object? value) {
      if (deleted.length >= 400) return;
      if (key is String && key.isNotEmpty && key.length <= 128 && value is num && value > 0) {
        deleted[key] = value.toInt();
      }
    });
  }
  final String? active = decoded['active'] as String?;
  return ChatSessionData(
    sessions: sessions,
    activeId: active,
    deletedAt: deleted,
  );
}

/// The old single-thread format: a bare JSON list of lines.
String encodeStoredEntries(List<ChatEntry> entries) => jsonEncode(
  <Map<String, Object?>>[for (final ChatEntry entry in entries) entry.toJson()],
);

List<ChatEntry>? decodeStoredEntries(String? raw) {
  if (raw == null) return null;
  if (raw.length > kMaxChatStoreBytes) return null;
  Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } catch (_) {
    debugPrint('CHAT: the stored conversation could not be read');
    return null;
  }
  if (decoded is! List) return null;
  final List<ChatEntry> entries = <ChatEntry>[];
  final List<Object?> rows = decoded.length > kMaxChatEntriesPerSession
      ? decoded.sublist(decoded.length - kMaxChatEntriesPerSession)
      : decoded;
  for (final Object? row in rows) {
    final ChatEntry? entry = ChatEntry.fromJson(row);
    if (entry != null) entries.add(entry);
  }
  return entries;
}

/// Storage behind the list of conversations. Separate from [ChatLogStore] on
/// purpose: the old interface is what every existing test and the old storage
/// key still speak, and a store that cannot do sessions simply keeps working as
/// one thread.
abstract class ChatSessionStore {
  /// Null means nothing has ever been written — not an empty list.
  Future<ChatSessionData?> readSessions();

  Future<void> writeSessions(
    List<ChatSession> sessions,
    String? activeId, {
    Map<String, int> deleted,
  });

  /// Removes both the session list and the old single-thread key.
  Future<void> wipeSessions();
}

/// SharedPreferences-backed store used in production: one JSON envelope under
/// [sessionsKey], plus the old [key] read for conversations written before
/// sessions existed.
class SharedPrefsChatLogStore implements ChatLogStore, ChatSessionStore {
  /// The legacy key: one JSON list, which is what earlier builds wrote.
  static const String key = 'chat_log';

  /// The session envelope. Kept apart from [key] so a downgrade still finds
  /// the old thread and a fresh install never has to read a missing key.
  static const String sessionsKey = 'chat_sessions';

  SharedPreferences? _prefs;

  Future<SharedPreferences?> _instance() async {
    try {
      return _prefs ??= await SharedPreferences.getInstance();
    } catch (error) {
      debugPrint('CHAT: no preferences store (${error.runtimeType})');
      return null;
    }
  }

  /// Reads the old single-thread list, or the active thread of a session
  /// envelope. Answers null when neither has ever been written.
  @override
  Future<List<ChatEntry>?> read() async {
    final SharedPreferences? prefs = await _instance();
    if (prefs == null) return null;
    final ChatSessionData? sessions = decodeStoredSessions(
      prefs.getString(sessionsKey),
    );
    if (sessions != null && sessions.sessions.isNotEmpty) {
      final String? id = sessions.activeId;
      for (final ChatSession session in sessions.sessions) {
        if (session.id == id) return session.entries;
      }
      return sessions.sessions.first.entries;
    }
    return decodeStoredEntries(prefs.getString(key));
  }

  @override
  Future<void> write(List<ChatEntry> entries) async {
    final SharedPreferences? prefs = await _instance();
    if (prefs == null) return;
    final ChatSessionData? sessions = decodeStoredSessions(
      prefs.getString(sessionsKey),
    );
    if (sessions != null && sessions.sessions.isNotEmpty) {
      final String active = sessions.activeId ?? sessions.sessions.first.id;
      final List<ChatSession> updated = <ChatSession>[
        for (final ChatSession session in sessions.sessions)
          if (session.id == active)
            session.copyWith(entries: entries, updatedAt: DateTime.now())
          else
            session,
      ];
      await prefs.setString(
        sessionsKey,
        encodeStoredSessions(updated, active, deleted: sessions.deletedAt),
      );
      return;
    }
    await prefs.setString(key, encodeStoredEntries(entries));
  }

  @override
  Future<ChatSessionData?> readSessions() async {
    final SharedPreferences? prefs = await _instance();
    if (prefs == null) return null;
    return decodeStoredSessions(prefs.getString(sessionsKey));
  }

  @override
  Future<void> writeSessions(
    List<ChatSession> sessions,
    String? activeId, {
    Map<String, int> deleted = const <String, int>{},
  }) async {
    final SharedPreferences? prefs = await _instance();
    if (prefs == null) return;
    await prefs.setString(
      sessionsKey,
      encodeStoredSessions(sessions, activeId, deleted: deleted),
    );
  }

  @override
  Future<void> wipeSessions() async {
    final SharedPreferences? prefs = await _instance();
    if (prefs == null) return;
    await prefs.remove(sessionsKey);
    await prefs.remove(key);
  }
}

/// The production store: every conversation in one JSON file under the app's
/// private documents directory.
///
/// The legacy SharedPreferences store is kept as the migration source and as
/// the fallback on a platform where the documents folder cannot be reached. The
/// file is the app's own folder, so uninstalling Nexus removes it with the app —
/// there is no cache, no external storage and no backup copy.
const String kChatSessionsFileName = 'nexus_chats.json';
const String kLegacyChatFileName = 'nexus_chat_log.json';

class DocumentsChatLogStore implements ChatLogStore, ChatSessionStore {
  DocumentsChatLogStore({
    Future<Directory?> Function()? directory,
    SharedPrefsChatLogStore? legacy,
  }) : _directory = directory ?? _defaultDirectory,
       _legacy = legacy ?? SharedPrefsChatLogStore();

  final Future<Directory?> Function() _directory;
  final SharedPrefsChatLogStore _legacy;

  /// Saves run one at a time. Two calls that overlap get unique temp paths and
  /// rename whole, so a second save never finds its source gone.
  Future<void> _writeQueue = Future<void>.value();
  int _pendingWrites = 0;
  static int _tempSequence = 0;

  /// Removes temp files a killed or failed save left behind. Only called while
  /// nothing is being written, so a live save's temp is never touched.
  Future<void> _deleteStaleTmp(String name) async {
    if (_pendingWrites > 0) return;
    File? file;
    try {
      file = await _file(name);
    } catch (_) {
      return;
    }
    if (file == null) return;
    final Directory parent = file.parent;
    if (!_isSafeDirectoryPathSync(parent.path)) return;
    try {
      if (FileSystemEntity.typeSync(parent.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        return;
      }
      for (final FileSystemEntity entity in parent.listSync(
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final String base = entity.uri.pathSegments.last;
        final bool oldTmp = base == '$name.tmp';
        final bool newTmp =
            base.startsWith('$name.') && base.endsWith('.tmp');
        if (!oldTmp && !newTmp) continue;
        if (!_isStrictRegularFileSync(entity.path)) continue;
        try {
          await entity.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  static Future<Directory?> _defaultDirectory() async {
    try {
      final Directory documents = await getApplicationDocumentsDirectory();
      final Directory dir = await Directory(
        '${documents.path}${Platform.pathSeparator}nexus',
      ).create(recursive: true);
      makePrivatePath(dir.path, mode: '700');
      return dir;
    } catch (error) {
      debugPrint('CHAT: no documents folder (${error.runtimeType})');
      return null;
    }
  }

  Future<File?> _file(String name) async {
    final Directory? dir = await _directory();
    if (dir == null) return null;
    if (!_isSafeDirectoryPathSync(dir.path)) {
      throw FileSystemException('chat folder is not a private directory');
    }
    return File('${dir.path}${Platform.pathSeparator}$name');
  }

  /// Writes one whole file through a private temp name created exclusively,
  /// then renames it over the target. An existing symlink, hard link, device,
  /// FIFO or directory at the target is refused rather than followed. On any
  /// failure the old target stays intact and the temp file is removed.
  Future<void> _writeAtomicText(File file, String text) async {
    final Directory parent = file.parent;
    final FileSystemEntityType dirType = FileSystemEntity.typeSync(
      parent.path,
      followLinks: false,
    );
    if (dirType != FileSystemEntityType.directory &&
        dirType != FileSystemEntityType.notFound) {
      throw FileSystemException('chat folder is not a private directory');
    }
    final FileSystemEntityType targetType = FileSystemEntity.typeSync(
      file.path,
      followLinks: false,
    );
    if (targetType != FileSystemEntityType.notFound &&
        (targetType != FileSystemEntityType.file ||
            !_isStrictRegularFileSync(file.path))) {
      throw FileSystemException('chat file target is not a regular file');
    }
    if (dirType == FileSystemEntityType.notFound) {
      await parent.create(recursive: true);
      makePrivatePath(parent.path, mode: '700');
    }
    final int stamp = DateTime.now().microsecondsSinceEpoch;
    final File tmp = File(
      '${file.path}.$stamp.${_tempSequence++}.tmp',
    );
    bool renamed = false;
    try {
      await tmp.create(exclusive: true);
      final random = await tmp.open(mode: FileMode.writeOnly);
      try {
        await random.writeString(text);
        await random.flush();
      } finally {
        await random.close();
      }
      makePrivatePath(tmp.path);
      await tmp.rename(file.path);
      renamed = true;
      makePrivatePath(file.path);
    } finally {
      if (!renamed) {
        try {
          if (FileSystemEntity.typeSync(tmp.path, followLinks: false) !=
              FileSystemEntityType.notFound) {
            await tmp.delete();
          }
        } catch (_) {}
      }
    }
  }

  Future<ChatSessionData?> _readSessionsFile(File file) async {
    final FileSystemEntityType type = FileSystemEntity.typeSync(
      file.path,
      followLinks: false,
    );
    if (type != FileSystemEntityType.file ||
        !_isStrictRegularFileSync(file.path)) {
      debugPrint('CHAT: refusing an unsafe chat file');
      return null;
    }
    try {
      if (await file.length() > kMaxChatStoreBytes) {
        debugPrint('CHAT: chat file is too large');
        return null;
      }
      final String raw = await file.readAsString();
      return decodeStoredSessions(raw);
    } catch (error) {
      debugPrint('CHAT: could not read the chat file (${error.runtimeType})');
      return null;
    }
  }

  @override
  Future<List<ChatEntry>?> read() async {
    final ChatSessionData? data = await readSessions();
    if (data != null && data.sessions.isNotEmpty) {
      final String? id = data.activeId;
      for (final ChatSession session in data.sessions) {
        if (session.id == id) return session.entries;
      }
      return data.sessions.first.entries;
    }
    File? main;
    try {
      main = await _file(kChatSessionsFileName);
    } catch (_) {
      return null;
    }
    // A main file that exists is authoritative even when it is empty, huge or
    // corrupt. Falling back to old preferences would bring back a stale copy.
    if (main != null &&
        FileSystemEntity.typeSync(main.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
      return null;
    }
    File? legacyFile;
    try {
      legacyFile = await _file(kLegacyChatFileName);
    } catch (_) {
      return null;
    }
    if (legacyFile != null &&
        FileSystemEntity.typeSync(legacyFile.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
      if (!_isStrictRegularFileSync(legacyFile.path)) return null;
      try {
        if (await legacyFile.length() > kMaxChatStoreBytes) return null;
        return decodeStoredEntries(await legacyFile.readAsString());
      } catch (error) {
        debugPrint('CHAT: could not read the legacy file (${error.runtimeType})');
      }
      return null;
    }
    return _legacy.read();
  }

  @override
  Future<void> write(List<ChatEntry> entries) async {
    File? file;
    try {
      file = await _file(kLegacyChatFileName);
    } catch (error) {
      debugPrint('CHAT: could not write the legacy file (${error.runtimeType})');
      return;
    }
    if (file == null) {
      await _legacy.write(entries);
      return;
    }
    try {
      await _writeAtomicText(file, encodeStoredEntries(entries));
    } catch (error) {
      debugPrint('CHAT: could not write the legacy file (${error.runtimeType})');
    }
  }

  @override
  Future<ChatSessionData?> readSessions() async {
    // Startup runs before any writer, so a leftover temp file is from a
    // crash or a failed save and must not stay on disk.
    await _deleteStaleTmp(kChatSessionsFileName);
    await _deleteStaleTmp(kLegacyChatFileName);
    File? file;
    try {
      file = await _file(kChatSessionsFileName);
    } catch (error) {
      debugPrint('CHAT: refusing unsafe chat folder (${error.runtimeType})');
      return null;
    }
    if (file == null) return null;
    final FileSystemEntityType type = FileSystemEntity.typeSync(
      file.path,
      followLinks: false,
    );
    if (type != FileSystemEntityType.notFound) {
      return _readSessionsFile(file);
    }
    // A conversation written by a build that kept its sessions in preferences
    // moves into the file the first time this build opens. The copy is written
    // before the old keys are removed, so a crash between the two leaves the
    // conversation in preferences rather than nowhere.
    final ChatSessionData? legacy = await _legacy.readSessions();
    if (legacy == null) return null;
    await writeSessions(
      legacy.sessions,
      legacy.activeId,
      deleted: legacy.deletedAt,
    );
    return legacy;
  }

  /// Waits for every queued save to finish. The app never needs this before
  /// closing; tests use it before removing their temporary folder so a late
  /// write cannot collide with cleanup.
  Future<void> flush() => _writeQueue;

  @override
  Future<void> writeSessions(
    List<ChatSession> sessions,
    String? activeId, {
    Map<String, int> deleted = const <String, int>{},
  }) {
    _pendingWrites++;
    final Future<void> next = _writeQueue.then(
      (_) => _writeSessions(sessions, activeId, deleted),
    );
    // The queue must keep draining after a failure, or one bad write would
    // freeze every save that follows it.
    _writeQueue = next.catchError((Object _) {}).whenComplete(() {
      _pendingWrites--;
    });
    return next;
  }

  Future<void> _writeSessions(
    List<ChatSession> sessions,
    String? activeId,
    Map<String, int> deleted,
  ) async {
    try {
      final File? file = await _file(kChatSessionsFileName);
      if (file == null) {
        await _legacy.writeSessions(sessions, activeId, deleted: deleted);
        return;
      }
      await _writeAtomicText(
        file,
        encodeStoredSessions(sessions, activeId, deleted: deleted),
      );
      // The file is now the only copy. Removing the legacy keys keeps the same
      // conversation from existing twice on disk.
      await _legacy.wipeSessions();
    } catch (error) {
      debugPrint('CHAT: could not write the chat file (${error.runtimeType})');
    }
  }

  @override
  Future<void> wipeSessions() {
    // Chain behind any save already queued: a wipe that ran first would be
    // followed by the queued write putting the old conversation back.
    _pendingWrites++;
    final Future<void> next = _writeQueue.then((_) => _wipeSessions());
    _writeQueue = next.catchError((Object _) {}).whenComplete(() {
      _pendingWrites--;
    });
    return next;
  }

  Future<void> _wipeSessions() async {
    await _deleteFile(kChatSessionsFileName);
    await _deleteFile(kLegacyChatFileName);
    await _legacy.wipeSessions();
  }

  Future<void> _deleteFile(String name) async {
    File? file;
    try {
      file = await _file(name);
    } catch (_) {
      return;
    }
    if (file == null) return;
    try {
      final FileSystemEntityType type = FileSystemEntity.typeSync(
        file.path,
        followLinks: false,
      );
      if (type == FileSystemEntityType.file ||
          type == FileSystemEntityType.link) {
        await file.delete();
      }
    } catch (error) {
      debugPrint('CHAT: could not delete $name (${error.runtimeType})');
    }
  }
}

/// Whether two entries say the same thing, ignoring their sync identity.
bool _sameEntryContent(ChatEntry a, ChatEntry b) =>
    a.text == b.text &&
    a.mine == b.mine &&
    a.failed == b.failed &&
    a.system == b.system &&
    a.ok == b.ok &&
    a.imagePath == b.imagePath &&
    listEquals(a.imagePaths, b.imagePaths) &&
    a.filePath == b.filePath &&
    a.attachmentName == b.attachmentName &&
    a.visionText == b.visionText &&
    listEquals(a.visionLabels, b.visionLabels) &&
    a.reasoning == b.reasoning &&
    a.sourceLabel == b.sourceLabel;

bool _sameEntry(ChatEntry a, ChatEntry b) =>
    _sameEntryContent(a, b) && a.id == b.id && a.at == b.at;

bool _sameSession(ChatSession a, ChatSession b) {
  if (a.id != b.id ||
      a.createdAt != b.createdAt ||
      a.updatedAt != b.updatedAt ||
      a.customTitle != b.customTitle ||
      a.pinned != b.pinned ||
      a.localOnly != b.localOnly ||
      a.incognito != b.incognito ||
      a.metaRevision != b.metaRevision ||
      a.entries.length != b.entries.length) {
    return false;
  }
  for (int i = 0; i < a.entries.length; i++) {
    if (!_sameEntry(a.entries[i], b.entries[i])) return false;
  }
  return true;
}

/// A copy of [entry] with [text] in place of its words and every other field —
/// side, flags, picture, and the vision evidence — carried over unchanged.
ChatEntry _rewritten(ChatEntry entry, String text) => ChatEntry(
  text,
  mine: entry.mine,
  failed: entry.failed,
  system: entry.system,
  ok: entry.ok,
  imagePath: entry.imagePath,
  imagePaths: entry.imagePaths,
  filePath: entry.filePath,
  attachmentName: entry.attachmentName,
  visionText: entry.visionText,
  visionLabels: entry.visionLabels,
  reasoning: entry.reasoning,
  sourceLabel: entry.sourceLabel,
);

/// Applies the one-time history cleanups to [entries], returning the cleaned
/// list and whether anything changed.
List<ChatEntry> _scrubEntries(
  List<ChatEntry> entries,
  void Function(bool changed) changed,
) {
  final List<ChatEntry> cleaned = <ChatEntry>[];
  for (final ChatEntry entry in entries) {
    final bool answer = !entry.mine && !entry.system && !entry.failed;
    if (answer && looksLikeOldVisionNotice(entry.text)) {
      cleaned.add(_rewritten(entry, kVisionActiveText));
      changed(true);
    } else if (answer && looksLikeOldHallucination(entry.text)) {
      cleaned.add(_rewritten(entry, kOldHallucinationText));
      changed(true);
    } else {
      cleaned.add(entry);
    }
  }
  return cleaned;
}

String _conflictEntryId(String id, String fingerprint) {
  final String base = id.length > 48 ? id.substring(0, 48) : id;
  return '$base-c-$fingerprint';
}

String _conflictSessionId(String id, String losingTitle) {
  final String base = id.length > 48 ? id.substring(0, 48) : id;
  return '$base-x-${_stableHash(losingTitle)}';
}

class _MergedSession {
  const _MergedSession(this.session, {this.titleConflict});

  final ChatSession session;
  final ChatSession? titleConflict;
}

/// The app's conversation, as one object both ends of it listen to.
///
/// The thread screen owns what is on screen; this owns what is remembered. They
/// are kept in step by two calls — [save] when the thread changes, and a listen
/// for the changes the thread does not make itself, [clear] from Settings and a
/// session selected in the drawer.
class ChatLog extends ChangeNotifier {
  ChatLog({ChatLogStore? store, ChatSessionStore? sessions}) {
    final ChatLogStore actual = store ?? DocumentsChatLogStore();
    _store = actual;
    _sessionsStore =
        sessions ??
        (actual is ChatSessionStore ? actual as ChatSessionStore : null);
  }

  /// Test seam, in the same shape as [PairedDevices.override]: a widget test
  /// states where the conversation is kept instead of touching the preferences
  /// plugin. The app never sets it.
  @visibleForTesting
  static ChatLog Function()? override;

  static ChatLog? _instance;

  /// The app-wide log. Built once: two of these would be two answers to "what
  /// did I say a minute ago", and the Settings row would count the wrong one.
  static ChatLog get instance => override?.call() ?? (_instance ??= ChatLog());

  /// Forgets the app-wide instance. Tests use it; the app never does.
  @visibleForTesting
  static void debugReset() => _instance = null;

  late final ChatLogStore _store;
  late final ChatSessionStore? _sessionsStore;

  List<ChatSession> _sessions = const <ChatSession>[];
  String? _activeId;
  bool _attached = false;
  int _sessionSequence = 0;
  int _entrySequence = 0;

  /// Session ids deleted here, and when, so a deletion reaches devices that
  /// were offline and is not undone by a copy they still hold.
  final Map<String, int> _deleted = <String, int>{};

  /// Bumped on every local change that should travel to paired devices.
  int _syncRevision = 0;

  final StreamController<String> _localChanges =
      StreamController<String>.broadcast(sync: true);

  /// Fires the id of the conversation changed by a local edit, delete or
  /// filter change. The mesh bridge listens and pushes only that named
  /// conversation; remote merges do not fire it, so two devices cannot bounce
  /// the same conversation back and forth.
  Stream<String> get localChanges => _localChanges.stream;

  /// A copy of the deletion tombstones, for tests and diagnostics.
  Map<String, int> get deletedSessions =>
      Map<String, int>.unmodifiable(_deleted);

  /// Increments whenever this device changes something syncable.
  int get syncRevision => _syncRevision;

  void _noteLocalChange(String sessionId) {
    if (sessionId.isEmpty) return;
    _syncRevision++;
    if (!_localChanges.isClosed) _localChanges.add(sessionId);
  }

  String _newEntryId() =>
      'e-${DateTime.now().microsecondsSinceEpoch}-${_entrySequence++}';

  /// Gives every entry a stable id and timestamp. Entries that already have
  /// both are kept exactly, so a save from the thread does not change identity
  /// or order; legacy entries are matched by content to the stored line they
  /// came from and stamped once.
  List<ChatEntry> _stampEntries(
    List<ChatEntry> oldEntries,
    List<ChatEntry> incoming, {
    VoidCallback? onStamped,
  }) {
    final Set<int> used = <int>{};
    final List<ChatEntry> out = <ChatEntry>[];
    int lastAt = 0;
    for (final ChatEntry entry in oldEntries) {
      final int? at = entry.at;
      if (entry.id != null &&
          entry.id!.isNotEmpty &&
          at != null &&
          at > lastAt) {
        lastAt = at;
      }
    }
    final int nowMicros = DateTime.now().microsecondsSinceEpoch;
    for (int i = 0; i < incoming.length; i++) {
      final ChatEntry entry = incoming[i];
      if (entry.id != null &&
          entry.id!.isNotEmpty &&
          entry.at != null &&
          entry.at! > 0) {
        out.add(entry);
        if (entry.at! > lastAt) lastAt = entry.at!;
        continue;
      }
      int match = -1;
      if (i < oldEntries.length &&
          !used.contains(i) &&
          _sameEntryContent(oldEntries[i], entry)) {
        match = i;
      }
      if (match < 0) {
        for (int j = 0; j < oldEntries.length; j++) {
          if (!used.contains(j) && _sameEntryContent(oldEntries[j], entry)) {
            match = j;
            break;
          }
        }
      }
      if (match >= 0) {
        used.add(match);
        out.add(oldEntries[match]);
        continue;
      }
      final int at = nowMicros > lastAt ? nowMicros : lastAt + 1;
      lastAt = at;
      out.add(entry.withSyncMeta(id: _newEntryId(), at: at));
      onStamped?.call();
    }
    return out;
  }

  void _addTombstone(String id, {int? at}) {
    if (id.isEmpty) return;
    final int stamp = at ?? DateTime.now().microsecondsSinceEpoch;
    final int old = _deleted[id] ?? 0;
    _deleted[id] = stamp > old ? stamp : old;
    if (_deleted.length > 400) {
      final List<MapEntry<String, int>> entries = _deleted.entries.toList()
        ..sort(
          (MapEntry<String, int> a, MapEntry<String, int> b) =>
              a.value.compareTo(b.value),
        );
      for (final MapEntry<String, int> entry in entries.take(
        _deleted.length - 350,
      )) {
        _deleted.remove(entry.key);
      }
    }
  }

  /// Every conversation, newest first by the time it was last used. This is
  /// what the drawer groups by date.
  List<ChatSession> get sessions => List<ChatSession>.unmodifiable(_sessions);

  /// The session on screen, or null before the first line has ever been said.
  ChatSession? get activeSession {
    for (final ChatSession session in _sessions) {
      if (session.id == _activeId) return session;
    }
    return _sessions.isEmpty ? null : _sessions.first;
  }

  String? get activeSessionId => activeSession?.id;

  /// The active conversation, oldest first.
  List<ChatEntry> get entries => List<ChatEntry>.unmodifiable(
    activeSession?.entries ?? const <ChatEntry>[],
  );

  /// True when the open conversation has something to come back to — what the
  /// Settings row asks before it offers to delete it.
  bool get hasChat => entries.isNotEmpty;

  /// How many lines are in the open conversation.
  int get length => entries.length;

  /// How many conversations have at least one line.
  int get sessionCount => _sessions
      .where((ChatSession session) => session.entries.isNotEmpty)
      .length;

  ChatSession _newSession() => ChatSession(
    id: 'chat-${DateTime.now().microsecondsSinceEpoch}-${_sessionSequence++}',
    createdAt: DateTime.now(),
    updatedAt: DateTime.now(),
  );

  /// Reads the stored conversations, once. Called when the thread screen comes
  /// up and again by Settings; the second call costs nothing.
  Future<void> attach() async {
    if (_attached) return;
    _attached = true;
    ChatSessionData? data;
    try {
      data = await _sessionsStore?.readSessions();
    } catch (error) {
      debugPrint('CHAT: could not read sessions (${error.runtimeType})');
    }
    bool migrated = false;
    if (data == null) {
      final List<ChatEntry>? legacy;
      try {
        legacy = await _store.read();
      } catch (error) {
        debugPrint('CHAT: could not read the conversation (${error.runtimeType})');
        return;
      }
      if (legacy == null) return;
      final ChatSession session = ChatSession(
        id: 'chat-legacy',
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
        entries: legacy,
      );
      data = ChatSessionData(
        sessions: <ChatSession>[session],
        activeId: session.id,
      );
      migrated = true;
    }
    var scrubbed = false;
    var stamped = false;
    _deleted
      ..clear()
      ..addAll(data.deletedAt);
    final List<ChatSession> cleaned = <ChatSession>[
      for (final ChatSession session in data.sessions)
        session.copyWith(
          entries: _stampEntries(
            const <ChatEntry>[],
            _scrubEntries(session.entries, (bool changed) {
              if (changed) scrubbed = true;
            }),
            onStamped: () => stamped = true,
          ),
        ),
    ];
    _sessions = cleaned;
    final String? active = data.activeId;
    _activeId = cleaned.any((ChatSession session) => session.id == active)
        ? active
        : (cleaned.isEmpty ? null : cleaned.first.id);
    if (migrated || scrubbed || stamped || _activeId != active) {
      _persistSessions();
    }
    notifyListeners();
  }

  /// Replaces the open conversation with [entries] — the thread, as the screen
  /// holds it. Deliberately not awaited by callers: the bubble is already on
  /// screen, and a slow write is not a reason to hold the frame.
  void save(List<ChatEntry> entries) {
    final DateTime now = DateTime.now();
    // Keep the open conversation bounded on disk too: a runaway loop must not
    // turn the chat file into an unbounded write every turn.
    final List<ChatEntry> boundedEntries =
        entries.length > kMaxChatEntriesPerSession
        ? entries.sublist(entries.length - kMaxChatEntriesPerSession)
        : entries;
    ChatSession? session = activeSession;
    if (session == null) {
      session = _newSession();
      _sessions = <ChatSession>[..._sessions, session];
      _activeId = session.id;
    }
    final int index = _sessions.indexWhere(
      (ChatSession item) => item.id == session!.id,
    );
    if (index < 0) return;
    _sessions = List<ChatSession>.of(_sessions)
      ..[index] = session.copyWith(
        entries: _stampEntries(session.entries, boundedEntries),
        updatedAt: now,
      );
    notifyListeners();
    _persist();
    _noteLocalChange(session.id);
  }

  /// Starts a fresh conversation. An already-empty draft of the same kind is
  /// reused rather than adding a second empty row to the drawer. Passing
  /// [incognito] true makes a private chat that never syncs.
  void newChat({bool incognito = false}) {
    final ChatSession? current = activeSession;
    if (current != null && current.entries.isEmpty) {
      if (current.incognito == incognito) {
        _activeId = current.id;
        notifyListeners();
        _persistSessions();
        return;
      }
      if (incognito && !current.incognito) {
        final int index = _sessions.indexWhere(
          (ChatSession item) => item.id == current.id,
        );
        if (index >= 0) {
          _sessions = List<ChatSession>.of(_sessions)
            ..[index] = current.copyWith(
              incognito: true,
              updatedAt: DateTime.now(),
            );
          _activeId = current.id;
          notifyListeners();
          _persistSessions();
          return;
        }
      }
    }
    final ChatSession session = incognito
        ? ChatSession(
            id: _newSession().id,
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
            incognito: true,
          )
        : _newSession();
    _sessions = <ChatSession>[..._sessions, session];
    _activeId = session.id;
    notifyListeners();
    _persistSessions();
  }

  /// Gives [id] the name the user typed. Unknown ids are ignored, and a blank
  /// name is refused rather than stored: a row with no words is a row that
  /// cannot be found again.
  void renameSession(String id, String title) {
    final String cleaned = _clipStored(
      title.trim().replaceAll(RegExp(r'\s+'), ' '),
      kMaxChatTitleChars,
    );
    if (cleaned.isEmpty) return;
    final int index = _sessions.indexWhere((ChatSession item) => item.id == id);
    if (index < 0) return;
    _sessions = List<ChatSession>.of(_sessions)
      ..[index] = _sessions[index].copyWith(
        customTitle: cleaned,
        updatedAt: DateTime.now(),
        metaRevision: _sessions[index].metaRevision + 1,
      );
    notifyListeners();
    _persistSessions();
    _noteLocalChange(id);
  }

  /// Pins [id] to the top of the drawer, or unpins it if it is already there.
  void togglePinned(String id) {
    final int index = _sessions.indexWhere((ChatSession item) => item.id == id);
    if (index < 0) return;
    _sessions = List<ChatSession>.of(_sessions)
      ..[index] = _sessions[index].copyWith(
        pinned: !_sessions[index].pinned,
        updatedAt: DateTime.now(),
        metaRevision: _sessions[index].metaRevision + 1,
      );
    notifyListeners();
    _persistSessions();
    _noteLocalChange(id);
  }

  /// Makes [id] the conversation on screen. Unknown ids are ignored: a drawer
  /// row that was deleted under a tap must not empty the thread.
  void selectSession(String id) {
    if (!_sessions.any((ChatSession session) => session.id == id)) return;
    if (_activeId == id) return;
    _activeId = id;
    notifyListeners();
    _persistSessions();
  }

  /// Forgets the open conversation — on disk first, because the notification is
  /// what makes the thread screen drop its bubbles, and a screen that emptied
  /// itself while the store still held the lines would hand them back on the
  /// next launch.
  void clear() {
    final ChatSession? session = activeSession;
    if (session == null || session.entries.isEmpty) return;
    final int index = _sessions.indexWhere(
      (ChatSession item) => item.id == session.id,
    );
    if (index < 0) return;
    _sessions = List<ChatSession>.of(_sessions)
      ..[index] = session.copyWith(
        entries: const <ChatEntry>[],
        updatedAt: DateTime.now(),
      );
    notifyListeners();
    _persist();
    _noteLocalChange(session.id);
  }

  /// Forgets the conversations in [ids] — the drawer's multi-select delete.
  ///
  /// Deleting the open conversation does not leave an empty screen pointing at
  /// nothing: the next most recent conversation becomes active, or a fresh draft
  /// takes its place when the last one is gone. Unknown ids are ignored, so a
  /// selection that went stale under the dialog is harmless.
  void deleteSessions(Iterable<String> ids) {
    final Set<String> doomed = ids.toSet();
    if (doomed.isEmpty) return;
    final bool activeGone = _activeId != null && doomed.contains(_activeId);
    final List<ChatSession> kept = <ChatSession>[
      for (final ChatSession session in _sessions)
        if (!doomed.contains(session.id)) session,
    ];
    if (kept.length == _sessions.length) return;
    final int nowMicros = DateTime.now().microsecondsSinceEpoch;
    for (final ChatSession session in _sessions) {
      if (doomed.contains(session.id)) {
        // A delete wins over the last edit even if this device's clock is
        // behind the clock that wrote it.
        final int sessionAt = session.updatedAt.microsecondsSinceEpoch;
        _addTombstone(
          session.id,
          at: sessionAt >= nowMicros ? sessionAt + 1 : nowMicros,
        );
      }
    }
    if (kept.isEmpty) {
      final ChatSession fresh = _newSession();
      _sessions = <ChatSession>[fresh];
      _activeId = fresh.id;
    } else {
      _sessions = kept;
      if (activeGone) {
        _sessions = List<ChatSession>.of(kept)
          ..sort(
            (ChatSession a, ChatSession b) =>
                b.updatedAt.compareTo(a.updatedAt),
          );
        _activeId = _sessions.first.id;
      }
    }
    notifyListeners();
    _persistSessions();
    for (final String id in doomed) {
      _noteLocalChange(id);
    }
  }

  /// Forgets every conversation. Used by Settings → Privacy's one destructive
  /// button; the caller also clears the remembered facts and attachments.
  ///
  /// Every removed conversation gets a tombstone, the same as a drawer delete,
  /// so a paired device cannot send the old lines back and a restart keeps the
  /// deletion. Existing tombstones are kept for the same reason.
  Future<void> clearAll() async {
    final int nowMicros = DateTime.now().microsecondsSinceEpoch;
    final Set<String> doomed = <String>{};
    for (final ChatSession session in _sessions) {
      if (session.entries.isEmpty) continue;
      doomed.add(session.id);
      final int sessionAt = session.updatedAt.microsecondsSinceEpoch;
      _addTombstone(
        session.id,
        at: sessionAt >= nowMicros ? sessionAt + 1 : nowMicros,
      );
    }
    _sessions = const <ChatSession>[];
    _activeId = null;
    _sessions = <ChatSession>[_newSession()];
    _activeId = _sessions.first.id;
    notifyListeners();
    bool saved = false;
    if (_sessionsStore != null) {
      try {
        // No chat content is kept, but the deletion markers are, so a restart
        // still refuses an old copy from a device that was offline.
        await _sessionsStore!.writeSessions(
          const <ChatSession>[],
          null,
          deleted: Map<String, int>.of(_deleted),
        );
        saved = true;
      } catch (error) {
        debugPrint('CHAT: could not wipe sessions (${error.runtimeType})');
      }
    } else {
      try {
        await _store.write(const <ChatEntry>[]);
      } catch (error) {
        debugPrint('CHAT: could not wipe the conversation (${error.runtimeType})');
      }
    }
    if (!saved && _sessionsStore != null) {
      try {
        await _sessionsStore!.wipeSessions();
      } catch (error) {
        debugPrint('CHAT: could not wipe sessions (${error.runtimeType})');
      }
    }
    for (final String id in doomed) {
      _noteLocalChange(id);
    }
  }

  // ---------------------------------------------------------------------------
  // Chat sync
  // ---------------------------------------------------------------------------

  /// Keeps [id] on this device only, or lets it sync again. Turning it on
  /// leaves a tombstone so copies already on other devices are removed;
  /// turning it off clears that tombstone only when the chat is not private.
  void setLocalOnly(String id, bool value) {
    final int index = _sessions.indexWhere((ChatSession item) => item.id == id);
    if (index < 0) return;
    final ChatSession session = _sessions[index];
    if (session.localOnly == value) return;
    final DateTime now = DateTime.now();
    if (value) {
      _addTombstone(
        id,
        at:
            session.updatedAt.microsecondsSinceEpoch >=
                now.microsecondsSinceEpoch
            ? session.updatedAt.microsecondsSinceEpoch + 1
            : now.microsecondsSinceEpoch,
      );
    } else if (!session.incognito) {
      _deleted.remove(id);
    }
    _sessions = List<ChatSession>.of(_sessions)
      ..[index] = session.copyWith(localOnly: value, updatedAt: now);
    notifyListeners();
    _persistSessions();
    _noteLocalChange(id);
  }

  /// Turns the private flag on or off. An incognito chat never syncs and never
  /// leaves this device, regardless of [localOnly].
  void setIncognito(String id, bool value) {
    final int index = _sessions.indexWhere((ChatSession item) => item.id == id);
    if (index < 0) return;
    final ChatSession session = _sessions[index];
    if (session.incognito == value) return;
    final DateTime now = DateTime.now();
    if (value) {
      _addTombstone(
        id,
        at:
            session.updatedAt.microsecondsSinceEpoch >=
                now.microsecondsSinceEpoch
            ? session.updatedAt.microsecondsSinceEpoch + 1
            : now.microsecondsSinceEpoch,
      );
    } else if (!session.localOnly) {
      _deleted.remove(id);
    }
    _sessions = List<ChatSession>.of(_sessions)
      ..[index] = session.copyWith(incognito: value, updatedAt: now);
    notifyListeners();
    _persistSessions();
    _noteLocalChange(id);
  }

  /// A sync id is a plain ASCII token. Paths, control characters, spaces and
  /// unicode look-alikes are rejected so a crafted frame cannot name one
  /// conversation while carrying another or a filesystem path.
  static bool _isSafeSyncSessionId(String id) {
    if (id.isEmpty || id.length > 128) return false;
    for (final int code in id.codeUnits) {
      final bool ok =
          (code >= 0x30 && code <= 0x39) ||
          (code >= 0x41 && code <= 0x5a) ||
          (code >= 0x61 && code <= 0x7a) ||
          code == 0x5f ||
          code == 0x2d;
      if (!ok) return false;
    }
    return true;
  }

  /// The snapshot for one named conversation only.
  ///
  /// A sync must name its conversation. A wide request (no [sessionId]) gets
  /// an empty snapshot, never every chat on the device. Privacy filters still
  /// apply: local-only and incognito chats export nothing, and a deleted or
  /// newly-private conversation exports only its own tombstone. Size is capped
  /// under the mesh frame limit so one long chat trims its oldest lines.
  Map<String, dynamic> exportSyncState({
    String? sessionId,
    int maxBytes = 460 * 1024,
  }) {
    final String named = sessionId ?? '';
    if (!_isSafeSyncSessionId(named)) {
      return <String, dynamic>{
        'v': 1,
        'rev': _syncRevision,
        'sessionId': null,
        'sessions': <Map<String, Object?>>[],
        'deleted': <String, int>{},
      };
    }
    ChatSession? only;
    for (final ChatSession session in _sessions) {
      if (session.id == named &&
          session.syncable &&
          session.entries.isNotEmpty) {
        only = session;
        break;
      }
    }
    final int? tombstone = _deleted[named];
    Map<String, int> deleted = <String, int>{
      if (only == null && tombstone != null) named: tombstone,
    };
    int maxEntries = 200;
    while (true) {
      final Map<String, dynamic> payload = <String, dynamic>{
        'v': 1,
        'rev': _syncRevision,
        'sessionId': named,
        'sessions': <Map<String, Object?>>[
          if (only != null) only.toSyncJson(maxEntries: maxEntries),
        ],
        'deleted': deleted,
      };
      if (jsonEncode(payload).length <= maxBytes) return payload;
      if (maxEntries > 1) {
        maxEntries = maxEntries ~/ 2;
        if (maxEntries < 1) maxEntries = 1;
        continue;
      }
      if (deleted.isNotEmpty) {
        deleted = <String, int>{};
        continue;
      }
      return <String, dynamic>{
        'v': 1,
        'rev': _syncRevision,
        'sessionId': named,
        'sessions': <Map<String, Object?>>[],
        'deleted': <String, int>{},
      };
    }
  }

  /// Merges a peer's snapshot for the one conversation it names.
  ///
  /// A frame with no `sessionId`, or one carrying another conversation's data,
  /// is refused whole rather than partially applied. Local-only and incognito
  /// sessions are never touched by remote data, and a tombstone removes the
  /// synced copy of the named conversation.
  /// The largest chat sync snapshot any honest device sends (`exportSyncState`
  /// caps at 460 KiB and 200 lines). A larger frame than this, or a frame
  /// carrying several copies of the one named chat, is refused before it can
  /// bloat memory or the saved chat file.
  static const int kMaxSyncPayloadBytes = 460 * 1024;
  static const int kMaxSyncEntries = 200;

  /// Fast, stateless validation of one chat sync frame. Callers use it before
  /// accepting a peer frame so a malformed or oversized frame is dropped
  /// without an echo or a disk write.
  static bool isSafeSyncPayload(Map<String, dynamic> payload) {
    try {
      if (jsonEncode(payload).length > kMaxSyncPayloadBytes) return false;
    } catch (_) {
      return false;
    }
    final Object? rawNamed = payload['sessionId'];
    if (rawNamed is! String) return false;
    final String named = rawNamed;
    if (!_isSafeSyncSessionId(named)) return false;
    final Object? rawDeleted = payload['deleted'];
    if (rawDeleted != null) {
      if (rawDeleted is! Map || rawDeleted.length > 1) return false;
      for (final MapEntry<Object?, Object?> entry in rawDeleted.entries) {
        if (entry.key != named) return false;
        if (entry.value is! int ||
            (entry.value as int) <= 0 ||
            (entry.value as int) > 0x7fffffffffffffff) {
          return false;
        }
      }
    }
    final Object? rawSessions = payload['sessions'];
    if (rawSessions != null) {
      if (rawSessions is! List || rawSessions.length > 1) return false;
      for (final Object? raw in rawSessions) {
        if (raw is! Map || raw['id'] != named) return false;
        final Object? rows = raw['entries'];
        if (rows is List && rows.length > kMaxSyncEntries) return false;
      }
    }
    return true;
  }

  bool applySyncState(Map<String, dynamic> payload) {
    if (!isSafeSyncPayload(payload)) return false;
    final String named = payload['sessionId'] as String;
    final Map<String, int> incomingDeleted = <String, int>{};
    final Object? rawDeleted = payload['deleted'];
    if (rawDeleted is Map) {
      for (final MapEntry<Object?, Object?> entry in rawDeleted.entries) {
        if (entry.key != named) return false;
        if (entry.value is int && (entry.value as int) > 0) {
          incomingDeleted[named] = entry.value as int;
        }
      }
    }
    final List<ChatSession> incomingSessions = <ChatSession>[];
    final Object? rawSessions = payload['sessions'];
    if (rawSessions is List) {
      if (rawSessions.length > 1) return false;
      for (final Object? raw in rawSessions) {
        if (raw is Map && raw['id'] != named) return false;
        if (raw is Map) {
          final Object? rows = raw['entries'];
          if (rows is List && rows.length > kMaxSyncEntries) return false;
        }
        final ChatSession? session = ChatSession.fromSyncJson(raw);
        if (session == null) continue;
        if (session.id != named) return false;
        if (session.entries.length > kMaxSyncEntries) return false;
        if (session.entries.isNotEmpty) incomingSessions.add(session);
      }
    }
    bool changed = false;
    final List<ChatSession> next = List<ChatSession>.of(_sessions);

    // Deletions first: a session deleted on a peer is gone here too, and a
    // stale copy arriving in the same snapshot cannot bring it back.
    for (final MapEntry<String, int> entry in incomingDeleted.entries) {
      final String id = entry.key;
      final int at = entry.value;
      if ((_deleted[id] ?? 0) < at) {
        _deleted[id] = at;
        changed = true;
      }
      final int index = next.indexWhere((ChatSession item) => item.id == id);
      if (index >= 0) {
        final ChatSession local = next[index];
        if (local.syncable) {
          next.removeAt(index);
          changed = true;
        }
      }
    }

    for (final ChatSession incoming in incomingSessions) {
      if (_deleted.containsKey(incoming.id)) continue;
      final int index = next.indexWhere(
        (ChatSession item) => item.id == incoming.id,
      );
      if (index < 0) {
        next.add(incoming);
        changed = true;
        continue;
      }
      final ChatSession local = next[index];
      // A chat this device chose to keep local stays exactly as it is.
      if (!local.syncable) continue;
      final _MergedSession merged = _mergeSession(local, incoming);
      if (!_sameSession(local, merged.session)) {
        next[index] = merged.session;
        changed = true;
      }
      final ChatSession? conflict = merged.titleConflict;
      if (conflict != null &&
          !next.any((ChatSession item) => item.id == conflict.id)) {
        next.add(conflict);
        changed = true;
      }
    }
    if (!changed) return false;
    if (next.isEmpty) {
      final ChatSession fresh = _newSession();
      _sessions = <ChatSession>[fresh];
      _activeId = fresh.id;
    } else {
      _sessions = next;
      if (_activeId == null ||
          !_sessions.any((ChatSession item) => item.id == _activeId)) {
        final List<ChatSession> sorted = List<ChatSession>.of(_sessions)
          ..sort(
            (ChatSession a, ChatSession b) =>
                b.updatedAt.compareTo(a.updatedAt),
          );
        _activeId = sorted.first.id;
      }
    }
    notifyListeners();
    _persistSessions();
    return true;
  }

  ChatEntry _entryWithId(ChatEntry entry, String id, int fallbackAt) =>
      entry.withSyncMeta(id: id, at: entry.at ?? fallbackAt);

  _MergedSession _mergeSession(ChatSession local, ChatSession incoming) {
    final int fallbackAt =
        local.updatedAt.microsecondsSinceEpoch >=
            incoming.updatedAt.microsecondsSinceEpoch
        ? local.updatedAt.microsecondsSinceEpoch
        : incoming.updatedAt.microsecondsSinceEpoch;
    final bool incomingIsNewer =
        incoming.updatedAt.microsecondsSinceEpoch >
        local.updatedAt.microsecondsSinceEpoch;
    final Map<String, ChatEntry> byId = <String, ChatEntry>{};
    void addEntry(ChatEntry entry, {bool fromIncoming = false}) {
      final String? id = entry.id;
      if (id == null || id.isEmpty) return;
      final ChatEntry? existing = byId[id];
      if (existing == null) {
        byId[id] = entry;
        return;
      }
      if (_sameEntryContent(existing, entry)) {
        // Same words and fields: keep the earlier timestamp deterministically
        // so both devices agree on order without trusting a later clock.
        final int a = existing.at ?? fallbackAt;
        final int b = entry.at ?? fallbackAt;
        if (b < a) byId[id] = entry;
        return;
      }
      // A frame that claims to be newer still cannot edit a line already on
      // this device; the local line stays and the changed copy is dropped.
      if (fromIncoming && incomingIsNewer) return;
      // Same id but different content (including a content change that kept the
      // same size and timestamp). Both copies are kept. A deterministic hash
      // picks which one keeps the original id, and the other gets a stable id,
      // so two devices that see the same conflict converge on the same rows.
      final String existingPrint = _entryContentFingerprint(existing);
      final String incomingPrint = _entryContentFingerprint(entry);
      final bool existingWins = existingPrint.compareTo(incomingPrint) <= 0;
      final ChatEntry winner = existingWins ? existing : entry;
      final ChatEntry loser = existingWins ? entry : existing;
      byId[id] = winner;
      final String loserPrint = _entryContentFingerprint(loser);
      String conflictId = _conflictEntryId(id, loserPrint);
      if (byId.containsKey(conflictId)) {
        final ChatEntry? prior = byId[conflictId];
        if (prior != null && _sameEntryContent(prior, loser)) return;
        conflictId =
            '${conflictId.substring(0, conflictId.length.clamp(0, 52))}'
            '-${_stableHash('$conflictId|${_entryContentFingerprint(loser)}')}';
      }
      byId[conflictId] = _entryWithId(loser, conflictId, fallbackAt);
    }

    for (final ChatEntry entry in local.entries) {
      addEntry(entry);
    }
    for (final ChatEntry entry in incoming.entries) {
      addEntry(entry, fromIncoming: true);
    }
    final List<ChatEntry> mergedEntries = byId.values.toList()
      ..sort((ChatEntry a, ChatEntry b) {
        final int byTime = (a.at ?? 0).compareTo(b.at ?? 0);
        if (byTime != 0) return byTime;
        return (a.id ?? '').compareTo(b.id ?? '');
      });
    final DateTime created = local.createdAt.isBefore(incoming.createdAt)
        ? local.createdAt
        : incoming.createdAt;
    int latest = local.updatedAt.microsecondsSinceEpoch;
    if (incoming.updatedAt.microsecondsSinceEpoch > latest) {
      latest = incoming.updatedAt.microsecondsSinceEpoch;
    }
    for (final ChatEntry entry in mergedEntries) {
      final int? at = entry.at;
      if (at != null && at > latest) latest = at;
    }
    final DateTime updated = DateTime.fromMicrosecondsSinceEpoch(latest);
    final String? localTitle = local.customTitle;
    final String? incomingTitle = incoming.customTitle;
    final bool hasLocalTitle =
        localTitle != null && localTitle.trim().isNotEmpty;
    final bool hasIncomingTitle =
        incomingTitle != null && incomingTitle.trim().isNotEmpty;
    final int mergedMetaRevision = local.metaRevision >= incoming.metaRevision
        ? local.metaRevision
        : incoming.metaRevision;
    String? mergedTitle = localTitle ?? incomingTitle;
    String? losingTitle;
    bool mergedPinned;
    if (incoming.metaRevision > local.metaRevision) {
      mergedTitle = hasIncomingTitle ? incomingTitle : localTitle;
      if (hasLocalTitle && hasIncomingTitle && localTitle != incomingTitle) {
        losingTitle = localTitle;
      }
      mergedPinned = incoming.pinned;
    } else if (incoming.metaRevision < local.metaRevision) {
      mergedTitle = hasLocalTitle ? localTitle : incomingTitle;
      if (hasLocalTitle && hasIncomingTitle && localTitle != incomingTitle) {
        losingTitle = incomingTitle;
      }
      mergedPinned = local.pinned;
    } else {
      // Same edit revision: keep the local title so an old file with a changed
      // clock cannot overwrite it. A different incoming title is kept as a
      // conflict copy. Pin conflicts keep the chat pinned.
      if (hasLocalTitle) {
        mergedTitle = localTitle;
        if (hasIncomingTitle && incomingTitle != localTitle) {
          losingTitle = incomingTitle;
        }
      } else {
        mergedTitle = incomingTitle;
      }
      mergedPinned = local.pinned || incoming.pinned;
    }
    ChatSession? titleConflict;
    if (losingTitle != null && losingTitle.trim().isNotEmpty) {
      final String conflictId = _conflictSessionId(local.id, losingTitle);
      titleConflict = ChatSession(
        id: conflictId,
        createdAt: created,
        updatedAt: updated,
        entries: mergedEntries,
        customTitle: losingTitle,
        pinned: mergedPinned,
        metaRevision: mergedMetaRevision,
      );
    }
    return _MergedSession(
      ChatSession(
        id: local.id,
        createdAt: created,
        updatedAt: updated,
        entries: mergedEntries,
        customTitle: mergedTitle,
        pinned: mergedPinned,
        metaRevision: mergedMetaRevision,
      ),
      titleConflict: titleConflict,
    );
  }

  /// Writes the whole session list, including the active id.
  void _persistSessions() {
    final ChatSessionStore? store = _sessionsStore;
    if (store == null) {
      _persist();
      return;
    }
    final List<ChatSession> snapshot = List<ChatSession>.of(_sessions);
    final String? active = _activeId;
    final Map<String, int> deleted = Map<String, int>.of(_deleted);
    store.writeSessions(snapshot, active, deleted: deleted).catchError((
      Object error,
    ) {
      debugPrint('CHAT: could not store sessions (${error.runtimeType})');
    });
  }

  /// Writes the open conversation back. Deliberately not awaited by callers,
  /// and never a failure the user hears about: losing a write costs one
  /// launch's memory, and there is nothing they could do about it.
  void _persist() {
    final ChatSessionStore? sessions = _sessionsStore;
    if (sessions != null) {
      _persistSessions();
      return;
    }
    final List<ChatEntry> snapshot = List<ChatEntry>.of(entries);
    _store.write(snapshot).catchError((Object error) {
      debugPrint('CHAT: could not store the conversation (${error.runtimeType})');
    });
  }
}
