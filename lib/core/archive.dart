// Everything this phone holds, in one file, and the way back in.
//
// An archive is a readable JSON file the owner keeps: their conversations, what
// has failed here, the phrases they taught, the tool switches, and the names of
// the devices they paired. It is theirs to copy, print or delete, and it is the
// one copy of it — the app writes no second one on a server, because there is no
// server.
//
// Two rules shape what goes in it:
//   * A name, never a key. The paired list stores each peer's public key and
//     pairing code, and this file stores neither. A device that was paired needs
//     a new pairing after an import, because a name is not a way in — and the
//     one line the screen shows says so.
//   * A merge, never a duplicate. Importing the same file twice has to leave the
//     phone exactly as it was the first time. Conversation sessions are matched
//     by id and their lines by what was said, failures by time and words,
//     phrases by the phrase, devices by id.
//
// The file is pretty-printed on purpose: a person who opens it in a text editor
// should be able to read it, and a person who sends it on should be able to see
// there is nothing secret in it before they do.
import 'dart:convert';
import 'dart:typed_data' show Uint8List;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'chat_log.dart';
import 'failure_log.dart';
import 'tool_switches.dart';

/// The token that says a file is one of ours. Checked on the way in, so an
/// unrelated JSON file is refused with a sentence instead of half-imported.
const String kArchiveFormat = 'nexus-archive';

/// The shape of the file. A file from a newer build is refused rather than read
/// with guesses: fields this build does not know would be dropped on the next
/// export, which is a silent way to lose somebody's data.
const int kArchiveVersion = 1;

/// The name the system save sheet suggests.
const String kArchiveFileName = 'nexus-archive.json';

/// The one line that says what is not in the file. Shown on the Settings row
/// and written into the archive itself, so a person reading the file sees it
/// without opening the app.
const String kArchiveNoSecretsLine =
    'No keys, no tokens and no secrets go in it.';

/// What each tool switch is on a fresh install.
///
/// Import needs this table to answer one question honestly: has the owner made
/// a choice here? A switch still at its shipped default has not been touched,
/// so an archive may set it; a switch that is anywhere else is the owner's, and
/// an import leaves it alone.
const Map<String, bool> kArchiveToolDefaults = <String, bool>{
  'clipboard': false,
  'files': false,
  'reminders': true,
  'actions': true,
  'screenCapture': true,
  'pairing': false,
};

/// A file that is not an archive this build can read.
///
/// The message is a whole sentence on purpose: the screen puts it in a notice
/// as it is, because "invalid file" tells the person nothing they can act on.
class ArchiveFormatException implements Exception {
  const ArchiveFormatException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// One device as the archive keeps it: what it was called, and which one it was.
/// Never the key that made it reachable.
class ArchiveDevice {
  const ArchiveDevice({required this.id, required this.name});

  final String id;
  final String name;

  Map<String, Object?> toJson() => <String, Object?>{'name': name, 'id': id};

  static ArchiveDevice? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String id = (raw['id']?.toString() ?? '').trim();
    final String name = (raw['name']?.toString() ?? '').trim();
    if (id.isEmpty || name.isEmpty) return null;
    return ArchiveDevice(id: id, name: name);
  }
}

/// The format itself: build a file, read a file.
class NexusArchive {
  const NexusArchive._();

  /// Renders the archive. Every section is passed in already gathered, so this
  /// function is the format and nothing else — it touches no singleton, which
  /// is what lets a test state a whole archive in one call.
  static String build({
    required Map<String, dynamic> chat,
    required Map<String, dynamic> failureLog,
    required Map<String, String> phrases,
    required Map<String, bool> tools,
    required List<Map<String, String>> devices,
    DateTime? now,
  }) {
    final Map<String, Object?> envelope = <String, Object?>{
      'format': kArchiveFormat,
      'version': kArchiveVersion,
      'note': kArchiveNoSecretsLine,
      'exportedAt': (now ?? DateTime.now()).toIso8601String(),
      'chat': chat,
      'failureLog': failureLog,
      'phrases': phrases,
      'tools': tools,
      'devices': devices,
    };
    return const JsonEncoder.withIndent('  ').convert(envelope);
  }
}

/// A file that has been read and understood.
class ArchiveData {
  const ArchiveData({
    required this.sessions,
    required this.failures,
    required this.phrases,
    required this.tools,
    required this.devices,
    required this.exportedAt,
  });

  final List<ChatSession> sessions;
  final List<FailureEntry> failures;
  final Map<String, String> phrases;
  final Map<String, bool> tools;
  final List<ArchiveDevice> devices;

  /// When the file was written, for the notice that says what was imported.
  final DateTime? exportedAt;

  /// How many lines of conversation the file holds.
  int get lineCount =>
      sessions.fold<int>(0, (int sum, ChatSession s) => sum + s.entries.length);

  /// Reads [raw], or throws [ArchiveFormatException] with a sentence saying
  /// what was expected and what was there.
  static ArchiveData parse(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      throw const ArchiveFormatException(
        'That file is not text a Nexus archive can be read from.',
      );
    }
    if (decoded is! Map) {
      throw const ArchiveFormatException(
        'That file is not a Nexus archive. This phone only imports one of '
        'its own export files.',
      );
    }
    final Object? format = decoded['format'];
    if (format != kArchiveFormat) {
      throw const ArchiveFormatException(
        'That file is not a Nexus archive. This phone only imports one of '
        'its own export files.',
      );
    }
    final Object? version = decoded['version'];
    if (version is! int || version > kArchiveVersion) {
      throw ArchiveFormatException(
        'That archive was written by a newer Nexus (version $version). Update '
        'this app, then import it again.',
      );
    }

    final List<ChatSession> sessions = <ChatSession>[];
    final Object? chat = decoded['chat'];
    if (chat is Map) {
      final Object? rows = chat['sessions'];
      if (rows is List) {
        for (final Object? row in rows) {
          final ChatSession? session = ChatSession.fromJson(row);
          if (session != null) sessions.add(session);
        }
      }
    }

    final List<FailureEntry> failures = <FailureEntry>[];
    final Object? failureLog = decoded['failureLog'];
    if (failureLog is Map) {
      final Object? rows = failureLog['entries'];
      if (rows is List) {
        for (final Object? row in rows) {
          if (row is! Map) continue;
          final FailureEntry? entry = FailureEntry.fromJson(
            Map<String, dynamic>.from(row),
          );
          if (entry != null) failures.add(entry);
        }
      }
    }

    final Map<String, String> phrases = <String, String>{};
    final Object? phraseRows = decoded['phrases'];
    if (phraseRows is Map) {
      phraseRows.forEach((Object? key, Object? value) {
        if (key is String && value is String && key.trim().isNotEmpty) {
          phrases[key] = value;
        }
      });
    }

    final Map<String, bool> tools = <String, bool>{};
    final Object? toolRows = decoded['tools'];
    if (toolRows is Map) {
      toolRows.forEach((Object? key, Object? value) {
        if (key is String && value is bool) tools[key] = value;
      });
    }

    final List<ArchiveDevice> devices = <ArchiveDevice>[];
    final Object? deviceRows = decoded['devices'];
    if (deviceRows is List) {
      for (final Object? row in deviceRows) {
        final ArchiveDevice? device = ArchiveDevice.fromJson(row);
        if (device != null) devices.add(device);
      }
    }

    return ArchiveData(
      sessions: sessions,
      failures: failures,
      phrases: phrases,
      tools: tools,
      devices: devices,
      exportedAt: DateTime.tryParse(decoded['exportedAt']?.toString() ?? ''),
    );
  }
}

/// How two lists become one, without a copy of anything already there.
class ArchiveMerge {
  const ArchiveMerge._();

  /// Whether two stored lines are the same line: same side, same kind of line,
  /// same words. Time is not stored on a line, so it cannot be part of this —
  /// which is also why saying the same thing twice on purpose counts as one
  /// line, and that is the safe direction for an import.
  static bool sameLine(ChatEntry a, ChatEntry b) =>
      a.mine == b.mine &&
      a.system == b.system &&
      a.failed == b.failed &&
      a.text == b.text;

  /// The failures both lists hold, newest first, each one once.
  ///
  /// Two failures are the same failure when they happened at the same moment,
  /// in the same tool, and said the same sentence. The detail is not part of
  /// the key: it is the technical line for a failure already identified.
  static List<FailureEntry> failures(
    List<FailureEntry> have,
    List<FailureEntry> incoming,
  ) {
    final Map<String, FailureEntry> byKey = <String, FailureEntry>{};
    for (final FailureEntry entry in <FailureEntry>[...have, ...incoming]) {
      byKey.putIfAbsent(_failureKey(entry), () => entry);
    }
    final List<FailureEntry> merged = byKey.values.toList()
      ..sort((FailureEntry a, FailureEntry b) => b.time.compareTo(a.time));
    return merged;
  }

  static String _failureKey(FailureEntry entry) =>
      '${entry.time.toIso8601String()}|${entry.tool}|${entry.sentence}';

  /// Phrases the phone does not already know. Where both sides have the phrase
  /// and they disagree, the phone keeps its own: the person learned that one
  /// here, and an older archive is not a correction.
  static Map<String, String> phrases(
    Map<String, String> have,
    Map<String, String> incoming,
  ) {
    final Map<String, String> merged = Map<String, String>.of(have);
    incoming.forEach((String phrase, String meaning) {
      if (!merged.containsKey(phrase)) merged[phrase] = meaning;
    });
    return merged;
  }

  /// Devices by id, the phone's own row winning, because its row knows whether
  /// the device is reachable and the archive only knows what it was called.
  static List<ArchiveDevice> devices(
    List<ArchiveDevice> have,
    List<ArchiveDevice> incoming,
  ) {
    final List<ArchiveDevice> merged = List<ArchiveDevice>.of(have);
    final Set<String> known = have.map((ArchiveDevice d) => d.id).toSet();
    for (final ArchiveDevice device in incoming) {
      if (known.add(device.id)) merged.add(device);
    }
    return merged;
  }

  /// The switches an import may move: those the owner has never touched, and
  /// only where the file disagrees with the shipped default.
  ///
  /// A switch the person set is theirs, whatever an older file says. This is
  /// the difference between restoring a phone and overwriting one.
  static Map<String, bool> toolsToApply(
    Map<String, bool> current,
    Map<String, bool> incoming,
  ) {
    final Map<String, bool> apply = <String, bool>{};
    incoming.forEach((String name, bool value) {
      final bool? shipped = kArchiveToolDefaults[name];
      if (shipped == null) return;
      if (current[name] != shipped) return;
      if (value == shipped) return;
      apply[name] = value;
    });
    return apply;
  }

  /// The tools the archive knows, in the app's own order, as a plain map.
  static Map<String, bool> readTools(bool Function(ToolKind) read) =>
      <String, bool>{
        for (final ToolKind tool in ToolKind.values) tool.name: read(tool),
      };
}

/// The system save and open sheets, behind a seam.
///
/// A phone test cannot tap a system sheet — it is another process — so the
/// integration test states a file instead. The app never sets either override,
/// and both fall back to the real sheets.
class ArchiveIo {
  const ArchiveIo._();

  /// Writes [contents] under [suggestedName]. Answers the path, or null when
  /// the person dismissed the sheet.
  @visibleForTesting
  static Future<String?> Function(String suggestedName, String contents)?
  saveOverride;

  /// Answers the text of the file the person picked, or null when they
  /// dismissed the sheet.
  @visibleForTesting
  static Future<String?> Function()? openOverride;

  /// Calls [file] with the archive, or shows the system save sheet.
  static Future<String?> save(String suggestedName, String contents) async {
    final Future<String?> Function(String, String)? override = saveOverride;
    if (override != null) return override(suggestedName, contents);
    try {
      // The sheet writes the bytes itself: on a phone it may hand back a
      // provider's `content` address rather than a path, and a path written by
      // hand beside it would be a second, empty copy of the file.
      final Uri? saved = await FilePicker.saveFile(
        dialogTitle: 'Save the Nexus archive',
        fileName: suggestedName,
        mimeType: 'application/json',
        type: FileType.custom,
        allowedExtensions: <String>['json'],
        bytes: Uint8List.fromList(utf8.encode(contents)),
      );
      if (saved == null) return null;
      return saved.scheme == 'file'
          ? saved.toFilePath()
          : saved.toString();
    } catch (_) {
      return null;
    }
  }

  /// Shows the system open sheet and answers the file's text.
  static Future<String?> open() async {
    final Future<String?> Function()? override = openOverride;
    if (override != null) return override();
    try {
      final PlatformFile? file = await FilePicker.pickFile(
        dialogTitle: 'Open a Nexus archive',
        type: FileType.custom,
        allowedExtensions: <String>['json'],
      );
      if (file == null) return null;
      return utf8.decode(await file.readAsBytes());
    } catch (_) {
      return null;
    }
  }

  /// Forgets both seams. Tests call it so one test cannot write into another.
  @visibleForTesting
  static void debugReset() {
    saveOverride = null;
    openOverride = null;
  }
}
