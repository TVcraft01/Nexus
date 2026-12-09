// PC control, as a contract the phone and the PC can both be held to.
//
// Five verbs: open a file or folder, focus a window, run a command the owner
// saved on the PC, show what the PC shares, browse a shared folder. The last two
// are read-only; the first three act. Of those, the third is the one that needs
// a rule, so the rules live here rather than in whichever transport happens to
// carry them:
//
//   1. The phone names a saved command by its id. It never sends shell text.
//      A request that carries any other text — `command`, `script`, `shell` — is
//      refused before anything runs.
//   2. The command that runs is the one stored on the PC. A payload cannot
//      replace it, only choose it.
//   3. A path must be inside a folder the owner shared from the PC, and it must
//      exist. A window title must match a window that is actually open. A folder
//      that is listed must be inside a shared folder too — browsing cannot step
//      outside it, and a `..` that climbs out is refused in words.
//   4. Where a platform cannot do a verb, the refusal says so by name instead of
//      failing at the process call.
//
// Nothing here starts a process at boot. [PcControl.run] is the only thing that
// does, it does one, and it is called after a person asked for it. The two
// listing verbs start no process at all: they read two lists and one directory.
import 'dart:convert';
import 'dart:io';

import 'store.dart';

/// The things a paired device may ask this PC to do.
enum PcVerb {
  openPath('Open a file or folder'),
  focusWindow('Focus a window'),
  runSavedCommand('Run a command you saved'),
  listShared('Show what this PC shares'),
  browseFolder('Browse a shared folder');

  const PcVerb(this.label);

  /// What the verb is called in the UI and in a refusal.
  final String label;
}

/// Which platforms each verb really works on.
///
/// Proved, not assumed. Opening a path has a working call on both desktop
/// platforms. Focusing a window needs `wmctrl` on Linux; Windows would need its
/// own window enumeration, which this build does not have, so it is not offered
/// there. A saved command runs through the platform's own shell on both. The two
/// listings read the file system and the store, which every desktop has.
const Map<PcVerb, Set<String>> kPcVerbPlatforms = <PcVerb, Set<String>>{
  PcVerb.openPath: <String>{'linux', 'windows'},
  PcVerb.focusWindow: <String>{'linux'},
  PcVerb.runSavedCommand: <String>{'linux', 'windows'},
  PcVerb.listShared: <String>{'linux', 'windows'},
  PcVerb.browseFolder: <String>{'linux', 'windows'},
};

/// The two verbs that only read. They never start a process, so they need no
/// confirmation and no working folder: nothing can happen because of them.
const Set<PcVerb> kPcReadOnlyVerbs = <PcVerb>{
  PcVerb.listShared,
  PcVerb.browseFolder,
};

/// The sentence a refusal uses when this PC cannot do [verb] at all.
String pcVerbUnsupported(PcVerb verb, String platform) {
  if (verb == PcVerb.focusWindow && platform == 'windows') {
    return 'Focusing a window works on Linux here (through wmctrl). This PC '
        'runs Windows, and Nexus does not drive its window manager yet.';
  }
  return '${verb.label} does not work on $platform.';
}

/// Says which of the verbs work where, in one line each — the sentence a
/// settings row or a paired-device screen prints.
String pcVerbTruth(PcVerb verb) => switch (verb) {
  PcVerb.openPath => 'Works on Linux and Windows. Only inside a folder you '
      'share, and only for a path that exists.',
  PcVerb.focusWindow => 'Works on Linux only.',
  PcVerb.runSavedCommand =>
    'Works on Linux and Windows. Nexus runs only commands saved on the PC, '
        'after you say yes to each one once.',
  PcVerb.listShared => 'Works on Linux and Windows. Read-only: it lists what '
      'you shared, never the rest of the disk.',
  PcVerb.browseFolder => 'Works on Linux and Windows. Read-only: one level of '
      'one shared folder at a time.',
};

/// One command the owner saved on this PC.
class PcSavedCommand {
  const PcSavedCommand({
    required this.id,
    required this.name,
    required this.command,
    this.folder = '',
  });

  final String id;
  final String name;

  /// The owner's own text. It is stored on the PC and it is what runs — never a
  /// string that arrived with a request.
  final String command;

  /// Where the command runs. Empty means "wherever the PC's own shell starts",
  /// which is what a command that names its own path wants.
  final String folder;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'name': name,
    'command': command,
    if (folder.isNotEmpty) 'folder': folder,
  };

  static PcSavedCommand? fromJson(Object? json) {
    if (json is! Map) return null;
    final Object? id = json['id'];
    final Object? name = json['name'];
    final Object? command = json['command'];
    if (id is! String || name is! String || command is! String) return null;
    if (id.isEmpty || command.trim().isEmpty) return null;
    final Object? folder = json['folder'];
    return PcSavedCommand(
      id: id,
      name: name,
      command: command,
      folder: folder is String ? folder : '',
    );
  }
}

/// The saved commands this PC keeps, read from the app's own store.
List<PcSavedCommand> savedPcCommands(NexusStore? store) {
  if (store == null) return const <PcSavedCommand>[];
  final List<PcSavedCommand> out = <PcSavedCommand>[];
  for (final String raw in store.pcCommands) {
    try {
      final PcSavedCommand? command = PcSavedCommand.fromJson(jsonDecode(raw));
      if (command != null) out.add(command);
    } catch (_) {
      // An entry a newer build wrote: not a command anyone can run.
    }
  }
  return out;
}

/// Writes the list back. One writer for this key.
void writePcCommands(NexusStore? store, List<PcSavedCommand> commands) {
  if (store == null) return;
  store.pcCommands = <String>[
    for (final PcSavedCommand command in commands) jsonEncode(command.toJson()),
  ];
  store.save();
}

/// The folders the owner lets a paired phone open files from.
///
/// Nothing is shared until he says so: an empty list means "no path request can
/// succeed", which is the safe default rather than the home folder by accident.
List<String> pcSharedFolders(NexusStore? store) => store?.pcRoots ?? const [];

void addPcSharedFolder(NexusStore? store, String folder) {
  if (store == null) return;
  final String trimmed = folder.trim();
  if (trimmed.isEmpty) return;
  final List<String> roots = <String>[...pcSharedFolders(store)];
  if (!roots.contains(trimmed)) roots.add(trimmed);
  store.pcRoots = roots;
  store.save();
}

void removePcSharedFolder(NexusStore? store, String folder) {
  if (store == null) return;
  final List<String> roots = <String>[
    for (final String root in pcSharedFolders(store))
      if (root != folder) root,
  ];
  store.pcRoots = roots;
  store.save();
}

/// The saved commands the owner has already said yes to, by id.
///
/// A command runs from the phone only after he confirmed it once on the PC
/// itself; this is that yes, remembered.
Set<String> pcApprovedCommands(NexusStore? store) =>
    (store?.pcApprovals ?? const <String>[]).toSet();

void approvePcCommand(NexusStore? store, String id) {
  if (store == null) return;
  final List<String> approved = <String>[...store.pcApprovals];
  if (!approved.contains(id)) approved.add(id);
  store.pcApprovals = approved;
  store.save();
}

/// Forgets a yes. Used when the command it was for is deleted: a yes that
/// outlives its command is a yes nobody can see any more.
void forgetPcApproval(NexusStore? store, String id) {
  if (store == null) return;
  store.pcApprovals = <String>[
    for (final String other in store.pcApprovals)
      if (other != id) other,
  ];
  store.save();
}

/// One folder the owner shared, as the phone sees it.
///
/// The name is the last segment, for a list a person reads. The path is what the
/// phone browses and what it sends back to open a file — the owner shared that
/// much of his disk with this phone, and browsing one level at a time needs to
/// name where the next level is.
class PcFolderShare {
  const PcFolderShare({required this.name, required this.path});

  final String name;
  final String path;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': name,
    'path': path,
  };

  static PcFolderShare? fromJson(Object? json) {
    if (json is! Map) return null;
    final Object? name = json['name'];
    final Object? path = json['path'];
    if (name is! String || path is! String || path.isEmpty) return null;
    return PcFolderShare(name: name, path: path);
  }
}

/// One command, as the phone sees it: an id to send and a name to read. The
/// command text stays on the PC — the phone never needs it and never gets it.
class PcCommandBrief {
  const PcCommandBrief({required this.id, required this.name});

  final String id;
  final String name;

  Map<String, dynamic> toJson() => <String, dynamic>{'id': id, 'name': name};

  static PcCommandBrief? fromJson(Object? json) {
    if (json is! Map) return null;
    final Object? id = json['id'];
    final Object? name = json['name'];
    if (id is! String || id.isEmpty) return null;
    return PcCommandBrief(id: id, name: name is String ? name : id);
  }
}

/// What the PC shares, as the answer to [PcVerb.listShared].
class PcShares {
  const PcShares({required this.folders, required this.commands});

  final List<PcFolderShare> folders;
  final List<PcCommandBrief> commands;

  bool get isEmpty => folders.isEmpty && commands.isEmpty;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'folders': <Map<String, dynamic>>[
      for (final PcFolderShare folder in folders) folder.toJson(),
    ],
    'commands': <Map<String, dynamic>>[
      for (final PcCommandBrief command in commands) command.toJson(),
    ],
  };

  /// Reads an answer off the wire. Null when it is not one — the phone then says
  /// the list could not be read rather than drawing half of it.
  static PcShares? fromJson(Object? json) {
    if (json is! Map) return null;
    final Object? folders = json['folders'];
    final Object? commands = json['commands'];
    if (folders is! List || commands is! List) return null;
    return PcShares(
      folders: <PcFolderShare>[
        for (final Object? item in folders)
          if (PcFolderShare.fromJson(item) case final PcFolderShare folder)
            folder,
      ],
      commands: <PcCommandBrief>[
        for (final Object? item in commands)
          if (PcCommandBrief.fromJson(item) case final PcCommandBrief command)
            command,
      ],
    );
  }
}

/// One entry inside a shared folder, as the answer to [PcVerb.browseFolder].
class PcFolderEntry {
  const PcFolderEntry({
    required this.name,
    required this.path,
    required this.isFolder,
  });

  final String name;
  final String path;
  final bool isFolder;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': name,
    'path': path,
    'folder': isFolder,
  };

  static PcFolderEntry? fromJson(Object? json) {
    if (json is! Map) return null;
    final Object? name = json['name'];
    final Object? path = json['path'];
    if (name is! String || path is! String || path.isEmpty) return null;
    return PcFolderEntry(
      name: name,
      path: path,
      isFolder: json['folder'] == true,
    );
  }
}

/// One level of one shared folder.
class PcFolderListing {
  const PcFolderListing({
    required this.path,
    required this.entries,
    this.parent,
    this.cut = false,
  });

  /// The folder that was listed.
  final String path;

  /// Its contents, folders first, then by name.
  final List<PcFolderEntry> entries;

  /// The folder above, when that one is inside a shared folder too. Null at the
  /// top of what the owner shared.
  final String? parent;

  /// True when the folder held more than [kPcBrowseLimit] entries and the list
  /// was cut. The phone says so instead of pretending it saw everything.
  final bool cut;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'path': path,
    if (parent != null) 'parent': parent,
    if (cut) 'cut': true,
    'entries': <Map<String, dynamic>>[
      for (final PcFolderEntry entry in entries) entry.toJson(),
    ],
  };

  static PcFolderListing? fromJson(Object? json) {
    if (json is! Map) return null;
    final Object? path = json['path'];
    final Object? entries = json['entries'];
    if (path is! String || entries is! List) return null;
    return PcFolderListing(
      path: path,
      parent: json['parent'] is String ? json['parent'] as String : null,
      cut: json['cut'] == true,
      entries: <PcFolderEntry>[
        for (final Object? item in entries)
          if (PcFolderEntry.fromJson(item) case final PcFolderEntry entry)
            entry,
      ],
    );
  }
}

/// How many entries one listing may carry. A folder with a hundred thousand
/// files is not something a phone list should be handed in one message; the
/// answer says it was cut, and a narrower folder is how to see the rest.
const int kPcBrowseLimit = 200;

/// What a paired device asks for, as it arrives.
class PcRequest {
  const PcRequest({
    required this.verb,
    this.id = '',
    this.path = '',
    this.title = '',
    this.carriedText = false,
  });

  final PcVerb verb;

  /// The saved command's id, for [PcVerb.runSavedCommand].
  final String id;

  /// The path to open, for [PcVerb.openPath]; the folder to list, for
  /// [PcVerb.browseFolder].
  final String path;

  /// The window title, for [PcVerb.focusWindow].
  final String title;

  /// True when the payload also carried free text (`command`, `script`,
  /// `shell`). It is a fact about the request, not a field to run: a request
  /// that carries it is refused.
  final bool carriedText;

  /// Reads a request off the wire. Null when it is not a PC request at all.
  ///
  /// `carriedText` is read here so the refusal cannot be forgotten by a caller:
  /// any of those three keys marks the request, whatever else it holds.
  static PcRequest? fromJson(Map<String, dynamic> json) {
    final Object? verbName = json['verb'];
    if (verbName is! String) return null;
    final int index = PcVerb.values.indexWhere(
      (PcVerb verb) => verb.name == verbName,
    );
    if (index < 0) return null;
    return PcRequest(
      verb: PcVerb.values[index],
      id: (json['id'] as String?) ?? '',
      path: (json['path'] as String?) ?? '',
      title: (json['title'] as String?) ?? '',
      carriedText:
          json.containsKey('command') ||
          json.containsKey('script') ||
          json.containsKey('shell'),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'verb': verb.name,
    if (id.isNotEmpty) 'id': id,
    if (path.isNotEmpty) 'path': path,
    if (title.isNotEmpty) 'title': title,
  };
}

/// What kind of answer a request got.
enum PcOutcomeKind {
  /// It ran, and [PcOutcome.message] says so in the runner's own words.
  ok,

  /// It did not run, and [PcOutcome.message] says why.
  refused,

  /// It would run, but this PC has never had the owner's yes for that command.
  /// The asker shows [PcOutcome.message]; the PC asks its owner.
  needsConfirm,
}

/// The answer a request gets: what ran, or why nothing did.
class PcOutcome {
  const PcOutcome(this.kind, this.message, {this.data});

  const PcOutcome.ok(this.message, {this.data}) : kind = PcOutcomeKind.ok;
  const PcOutcome.refused(this.message)
    : kind = PcOutcomeKind.refused,
      data = null;
  const PcOutcome.needsConfirm(this.message)
    : kind = PcOutcomeKind.needsConfirm,
      data = null;

  final PcOutcomeKind kind;
  final String message;

  /// The list a read-only verb answered with, when it had one. Null for every
  /// acting verb — a refusal never carries half a list.
  final Map<String, dynamic>? data;

  bool get refused => kind == PcOutcomeKind.refused;
  bool get ok => kind == PcOutcomeKind.ok;
  bool get needsConfirm => kind == PcOutcomeKind.needsConfirm;

  /// The shares this answer carries, or null when it carries none.
  PcShares? get shares => ok ? PcShares.fromJson(data) : null;

  /// The folder listing this answer carries, or null when it carries none.
  PcFolderListing? get listing => ok ? PcFolderListing.fromJson(data) : null;
}

/// The refusal a request that carries shell text always gets.
const String kPcNoShellText =
    'Nexus runs only commands saved on this PC. It does not run shell text '
    'sent from a phone.';

/// Runs a PC request — or refuses it, before any process starts.
///
/// [run] is injectable so a test can see exactly what would have been started,
/// and so a test never opens a folder on the machine it runs on.
class PcControl {
  PcControl({
    required this.platform,
    required this.commands,
    this.roots = const <String>[],
    Future<int> Function(
      String executable,
      List<String> arguments, {
      String? workingDirectory,
    })?
    run,
    Future<List<String>> Function(String platform)? windowTitles,
  }) : _run = run ?? _process,
       _windowTitles = windowTitles ?? _askWmctrl;

  /// 'linux' or 'windows' — the PC's own answer, not the phone's guess.
  final String platform;

  /// The commands saved on this PC.
  final List<PcSavedCommand> commands;

  /// The folders the owner shared. A path outside all of them is refused.
  final List<String> roots;

  final Future<int> Function(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  })
  _run;

  /// How the open windows are listed. A seam, so a test states what is open on
  /// a machine it is not sitting in front of.
  final Future<List<String>> Function(String platform) _windowTitles;

  static Future<int> _process(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) async {
    try {
      final result = await Process.run(
        executable,
        arguments,
        workingDirectory: workingDirectory,
      );
      return result.exitCode;
    } catch (_) {
      return -1;
    }
  }

  /// Why this request cannot run, or null when it can. Called by [run] first,
  /// so a caller that forgets to ask still cannot run anything it should not.
  String? refuse(PcRequest request) {
    if (request.carriedText) return kPcNoShellText;
    if (!(kPcVerbPlatforms[request.verb] ?? const <String>{})
        .contains(platform)) {
      return pcVerbUnsupported(request.verb, platform);
    }
    switch (request.verb) {
      case PcVerb.openPath:
        return _refusePath(request.path);
      case PcVerb.focusWindow:
        if (request.title.trim().isEmpty) {
          return 'Which window should come forward? No title was named.';
        }
        return null;
      case PcVerb.runSavedCommand:
        final PcSavedCommand? saved = _saved(request.id);
        if (saved == null) {
          return 'That command is not saved on this PC, so it cannot run here.';
        }
        return _refuseWorkingFolder(saved);
      case PcVerb.listShared:
        // Nothing to refuse: it reads two lists and answers with them.
        return null;
      case PcVerb.browseFolder:
        return _refuseBrowse(request.path);
    }
  }

  /// True when [path] is absolute in the form this platform's file system uses.
  static bool _absolute(String path) =>
      path.startsWith('/') || RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path);

  /// True when [raw] is inside one of the shared folders, after `..` is resolved.
  bool _insideRoots(String raw) {
    // Resolve `..` before the check: a path that climbs out after the owner's
    // folder is outside it, however it is spelled.
    final String normalised = _normalise(raw.trim());
    return roots.any((String root) {
      final String normalRoot = _normalise(root.trim());
      return normalRoot.isNotEmpty &&
          (normalised == normalRoot ||
              normalised.startsWith('$normalRoot/') ||
              normalised.startsWith('$normalRoot\\'));
    });
  }

  /// The rule for opening a path, stated once.
  String? _refusePath(String raw) {
    final String path = raw.trim();
    if (path.isEmpty) {
      return 'Which file or folder should open? No path was named.';
    }
    if (!_absolute(path)) {
      return 'Nexus opens a full path on the PC, not a name.';
    }
    if (roots.isEmpty) {
      return 'No folder is shared from this PC yet, so nothing can be opened '
          'from here.';
    }
    if (!_insideRoots(path)) {
      return 'That path is outside the folders this PC shares, so Nexus will '
          'not open it.';
    }
    final bool exists = platform == 'windows'
        ? Directory(path).existsSync() || File(path).existsSync()
        : FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound;
    if (!exists) {
      return 'That path does not exist on the PC any more.';
    }
    return null;
  }

  /// The rule for listing a folder: the same inside-the-share rule as opening,
  /// plus "it must exist and it must be a folder" — the two things a listing
  /// needs and an open does not.
  String? _refuseBrowse(String raw) {
    final String path = raw.trim();
    if (path.isEmpty) {
      return 'Which shared folder should Nexus list? No folder was named.';
    }
    if (!_absolute(path)) {
      return 'Nexus lists a full path on the PC, not a name.';
    }
    if (roots.isEmpty) {
      return 'No folder is shared from this PC yet, so there is nothing to '
          'list.';
    }
    if (!_insideRoots(path)) {
      return 'That path is outside the folders this PC shares, so Nexus will '
          'not list it.';
    }
    final FileSystemEntityType type = FileSystemEntity.typeSync(path);
    if (type == FileSystemEntityType.notFound) {
      return 'There is no folder at that path on the PC, so there was nothing '
          'to list.';
    }
    if (type != FileSystemEntityType.directory) {
      return 'That path is a file, not a folder, so Nexus cannot list it.';
    }
    return null;
  }

  /// A saved command named a working folder that is no longer there: the
  /// command would run in the wrong place, so it does not run at all.
  String? _refuseWorkingFolder(PcSavedCommand command) {
    final String folder = command.folder.trim();
    if (folder.isEmpty) return null;
    if (FileSystemEntity.typeSync(folder) == FileSystemEntityType.directory) {
      return null;
    }
    return 'The working folder for "${command.name}" is not on the PC any '
        'more, so it did not run.';
  }

  /// A path with `.` and `..` resolved and no trailing slash.
  static String _normalise(String path) {
    final String separator = path.contains('\\') && !path.contains('/')
        ? '\\'
        : '/';
    final List<String> parts = path.split(RegExp(r'[\\/]+'));
    final List<String> out = <String>[];
    for (final String part in parts) {
      if (part.isEmpty || part == '.') continue;
      if (part == '..') {
        if (out.isNotEmpty) out.removeLast();
        continue;
      }
      out.add(part);
    }
    final String joined = out.join(separator);
    // Keep an absolute path absolute: "/home/x" -> "home/x" would lose the root.
    return path.startsWith('/') ? '/$joined' : joined;
  }

  /// The last segment of [path], for a list a person reads.
  static String _nameOf(String path) {
    final List<String> parts = path
        .split(RegExp(r'[\\/]+'))
        .where((String part) => part.isNotEmpty)
        .toList();
    return parts.isEmpty ? path : parts.last;
  }

  /// Runs the request, or answers with its refusal. The stored command is the
  /// only text that ever reaches a shell.
  Future<PcOutcome> run(PcRequest request) async {
    final String? refusal = refuse(request);
    if (refusal != null) return PcOutcome.refused(refusal);
    switch (request.verb) {
      case PcVerb.openPath:
        final String path = request.path.trim();
        final int code = platform == 'windows'
            ? await _run('cmd', <String>['/c', 'start', '', path])
            : await _run('xdg-open', <String>[path]);
        return code == 0
            ? const PcOutcome.ok('Opened it on the PC.')
            : const PcOutcome.refused(
                'The PC could not open that path — check it still exists.',
              );
      case PcVerb.focusWindow:
        final List<String> windows = await _windowTitles(platform);
        if (windows.isEmpty) {
          return const PcOutcome.refused(
            'No window answered to that title (wmctrl), so nothing moved.',
          );
        }
        final String wanted = request.title.trim().toLowerCase();
        final bool open = windows.any(
          (String title) => title.toLowerCase().contains(wanted),
        );
        if (!open) {
          return PcOutcome.refused(
            'No open window matches "$wanted" on the PC.',
          );
        }
        final int code = await _run('wmctrl', <String>['-a', request.title.trim()]);
        return code == 0
            ? const PcOutcome.ok('Brought that window forward.')
            : const PcOutcome.refused(
                'The window manager did not accept that, so nothing moved.',
              );
      case PcVerb.runSavedCommand:
        final PcSavedCommand saved = _saved(request.id)!;
        final String folder = saved.folder.trim();
        final int code = platform == 'windows'
            ? await _run(
                'cmd',
                <String>['/c', saved.command],
                workingDirectory: folder.isEmpty ? null : folder,
              )
            : await _run(
                'sh',
                <String>['-c', saved.command],
                workingDirectory: folder.isEmpty ? null : folder,
              );
        return code == 0
            ? PcOutcome.ok('Ran "${saved.name}" on the PC.')
            : PcOutcome.refused('"${saved.name}" exited with an error.');
      case PcVerb.listShared:
        return _shares();
      case PcVerb.browseFolder:
        return _browse(request.path.trim());
    }
  }

  /// What this PC shares: the folders the owner added that are still there, and
  /// the name and id of every saved command. The command text stays here.
  PcOutcome _shares() {
    final List<PcFolderShare> folders = <PcFolderShare>[];
    for (final String raw in roots) {
      final String path = raw.trim();
      if (path.isEmpty) continue;
      // A folder he removed behind the app's back is not shared any more, and
      // saying so is better than offering a path that cannot open.
      if (FileSystemEntity.typeSync(path) != FileSystemEntityType.directory) {
        continue;
      }
      folders.add(PcFolderShare(name: _nameOf(path), path: path));
    }
    final List<PcCommandBrief> briefs = <PcCommandBrief>[
      for (final PcSavedCommand command in commands)
        PcCommandBrief(id: command.id, name: command.name),
    ];
    final String foldersWord = folders.length == 1
        ? '1 shared folder'
        : '${folders.length} shared folders';
    final String commandsWord = briefs.length == 1
        ? '1 saved command'
        : '${briefs.length} saved commands';
    final String message = folders.isEmpty && briefs.isEmpty
        ? 'This PC shares no folders yet and has no saved commands.'
        : 'This PC has $foldersWord and $commandsWord.';
    return PcOutcome.ok(
      message,
      data: PcShares(folders: folders, commands: briefs).toJson(),
    );
  }

  /// One level of one shared folder.
  PcOutcome _browse(String path) {
    final List<PcFolderEntry> entries = <PcFolderEntry>[];
    bool cut = false;
    try {
      for (final FileSystemEntity entity in Directory(path).listSync(
        followLinks: false,
      )) {
        final FileSystemEntityType type = FileSystemEntity.typeSync(
          entity.path,
          followLinks: false,
        );
        final bool isFolder = type == FileSystemEntityType.directory;
        // A socket or a device is not a file a person opens; it is left out
        // rather than shown as something a tap cannot use.
        if (!isFolder && type != FileSystemEntityType.file) continue;
        if (entries.length >= kPcBrowseLimit) {
          cut = true;
          break;
        }
        entries.add(
          PcFolderEntry(
            name: _nameOf(entity.path),
            path: entity.path,
            isFolder: isFolder,
          ),
        );
      }
    } on FileSystemException catch (error) {
      return PcOutcome.refused(
        'The PC could not read that folder (${error.osError?.message ?? 'it '
            'refused the read'}), so there was nothing to list.',
      );
    }
    entries.sort((PcFolderEntry a, PcFolderEntry b) {
      if (a.isFolder != b.isFolder) return a.isFolder ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    final String withoutSlash = path.endsWith('/') || path.endsWith('\\')
        ? path.substring(0, path.length - 1)
        : path;
    final int cutAt = withoutSlash.lastIndexOf(RegExp(r'[\\/]'));
    final String? parent = cutAt <= 0 ? null : withoutSlash.substring(0, cutAt);
    // The next step up is offered only when it is still inside what the owner
    // shared: browsing cannot climb out of a shared folder by pressing Back.
    final String? insideParent =
        parent != null && roots.isNotEmpty && _insideRoots(parent)
        ? parent
        : null;
    final String message = entries.isEmpty
        ? 'That folder is empty.'
        : 'That folder has ${entries.length} '
              '${entries.length == 1 ? 'item' : 'items'}'
              '${cut ? ', and more than Nexus shows at once' : ''}.';
    return PcOutcome.ok(
      message,
      data: PcFolderListing(
        path: path,
        parent: insideParent,
        cut: cut,
        entries: entries,
      ).toJson(),
    );
  }

  /// The titles of the windows that are open, as the window manager lists them.
  /// Empty on a platform or a session where nothing can be asked.
  static Future<List<String>> _askWmctrl(String platform) async {
    if (platform != 'linux') return const <String>[];
    try {
      final ProcessResult result = await Process.run('wmctrl', <String>['-l']);
      if (result.exitCode != 0) return const <String>[];
      final List<String> titles = <String>[];
      for (final String line in result.stdout.toString().split('\n')) {
        // `0x03a00007  0 host title with spaces` — the title is the rest.
        final List<String> parts = line.trim().split(RegExp(r'\s+'));
        if (parts.length < 4) continue;
        titles.add(parts.sublist(3).join(' '));
      }
      return titles;
    } on ProcessException {
      return const <String>[];
    }
  }

  PcSavedCommand? _saved(String id) {
    for (final PcSavedCommand command in commands) {
      if (command.id == id) return command;
    }
    return null;
  }
}
