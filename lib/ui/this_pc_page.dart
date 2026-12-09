part of '../main_ui.dart';

// This PC: the two lists a paired phone is allowed to use.
//
// Until this page existed, the phone's Open and Run controls could only be
// refused: the PC had no way to share a folder or save a command, so both lists
// were always empty. This is where the owner fills them, and it is the only
// screen in the app that writes them.
//
// Nothing here reads the disk at boot: the lists come from the store, the store
// is already open, and the only file system calls are the ones a tap asks for
// (the folder picker, and the check that a shared folder still exists).

/// The page itself.
const Key kNexusThisPcPage = Key('nexus-this-pc-page');

/// The Settings row that opens it.
const Key kNexusThisPcRow = Key('nexus-this-pc-row');

/// The two buttons that add an entry.
const Key kNexusAddSharedFolder = Key('nexus-add-shared-folder');
const Key kNexusAddPcCommand = Key('nexus-add-pc-command');

/// One shared folder's row, by its path.
Key nexusSharedFolderKey(String path) => Key('nexus-thispc-folder-$path');

/// One saved command's row, by its id.
Key nexusSavedPcCommandKey(String id) => Key('nexus-thispc-command-$id');

/// One saved command's edit and delete buttons.
Key nexusEditPcCommandKey(String id) => Key('nexus-thispc-edit-$id');
Key nexusDeletePcCommandKey(String id) => Key('nexus-thispc-delete-$id');
Key nexusRemoveSharedFolderKey(String path) => Key('nexus-thispc-remove-$path');

/// The three fields and the button of the command editor.
const Key kNexusPcCommandName = Key('nexus-pc-command-name');
const Key kNexusPcCommandText = Key('nexus-pc-command-text');
const Key kNexusPcCommandFolder = Key('nexus-pc-command-folder');
const Key kNexusPcCommandSave = Key('nexus-pc-command-save');

/// What the page says on a PC that has shared nothing yet.
const String kNexusNoSharedFoldersText =
    'No folder is shared yet. Add one and your phone can open and browse files '
    'in it — and nowhere else on this PC.';

/// What the page says on a PC that has saved no command yet.
const String kNexusNoSavedCommandsText =
    'No command saved yet. A phone can run only commands saved here, and each '
    'one waits for your yes the first time it runs.';

class ThisPcPage extends StatefulWidget {
  const ThisPcPage({super.key, required this.store, this.pickFolder});

  /// Where the two lists live. Required: a page that cannot save anything would
  /// be a page of dead buttons.
  final NexusStore store;

  /// The system folder picker. Null opens the real one; a test supplies a
  /// function so no dialog opens on the machine running the test.
  final Future<String?> Function()? pickFolder;

  @override
  State<ThisPcPage> createState() => _ThisPcPageState();
}

class _ThisPcPageState extends State<ThisPcPage> {
  late List<String> _folders = pcSharedFolders(widget.store);
  late List<PcSavedCommand> _commands = savedPcCommands(widget.store);

  /// True while the folder picker is open, so a second tap cannot open a second
  /// dialog on top of it.
  bool _picking = false;

  Future<String?> _pick() async {
    if (_picking) return null;
    setState(() => _picking = true);
    String? path;
    try {
      path = await (widget.pickFolder ?? _systemFolder)();
    } catch (_) {
      path = null;
    }
    if (mounted) setState(() => _picking = false);
    return path;
  }

  /// The system's own folder picker, not a tree this app draws: it already
  /// knows the drives, the mounts and the places a person looks in.
  static Future<String?> _systemFolder() => getDirectoryPath(
    confirmButtonText: 'Share this folder',
  );

  Future<void> _addFolder() async {
    final String? path = await _pick();
    if (path == null || !mounted) {
      if (mounted && path == null) _say('No folder was chosen.');
      return;
    }
    if (FileSystemEntity.typeSync(path) != FileSystemEntityType.directory) {
      _say('That is not a folder, so it was not shared.');
      return;
    }
    addPcSharedFolder(widget.store, path);
    setState(() => _folders = pcSharedFolders(widget.store));
    _say('Shared. Your phone can open files in ${_nameOf(path)} now.');
  }

  Future<void> _removeFolder(String path) async {
    final bool yes = await showNexusConfirm(
      context,
      title: 'Stop sharing this folder?',
      message:
          'Your phone will no longer be able to open or browse files in '
          '${_nameOf(path)}. Nothing on the disk is deleted.',
      confirmLabel: 'Stop sharing',
    );
    if (!yes || !mounted) return;
    removePcSharedFolder(widget.store, path);
    setState(() => _folders = pcSharedFolders(widget.store));
  }

  Future<void> _editCommand(PcSavedCommand? existing) async {
    final PcSavedCommand? saved = await showDialog<PcSavedCommand>(
      context: context,
      builder: (BuildContext dialog) => PcCommandDialog(
        existing: existing,
        pickFolder: _pick,
      ),
    );
    if (saved == null || !mounted) return;
    final List<PcSavedCommand> next = <PcSavedCommand>[
      for (final PcSavedCommand command in _commands)
        if (command.id != saved.id) command,
      saved,
    ];
    writePcCommands(widget.store, next);
    setState(() => _commands = savedPcCommands(widget.store));
    _say('Saved. The first run from your phone waits for your yes.');
  }

  Future<void> _deleteCommand(PcSavedCommand command) async {
    final bool yes = await showNexusConfirm(
      context,
      title: 'Delete this command?',
      message:
          '"${command.name}" will be gone, and so will the yes you gave it. No '
          'file on the PC is touched.',
      confirmLabel: 'Delete',
    );
    if (!yes || !mounted) return;
    writePcCommands(widget.store, <PcSavedCommand>[
      for (final PcSavedCommand other in _commands)
        if (other.id != command.id) other,
    ]);
    // The remembered yes goes with the command: a yes for an id nothing can
    // resolve is a permission nobody can see any more.
    forgetPcApproval(widget.store, command.id);
    setState(() => _commands = savedPcCommands(widget.store));
  }

  static String _nameOf(String path) {
    final List<String> parts = path
        .split(RegExp(r'[\\/]+'))
        .where((String part) => part.isNotEmpty)
        .toList();
    return parts.isEmpty ? path : parts.last;
  }

  void _say(String message) {
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final NexusUiColors c = context.ui;
    return Scaffold(
      key: kNexusThisPcPage,
      backgroundColor: c.background,
      appBar: AppBar(
        backgroundColor: c.background,
        foregroundColor: c.textStrong,
        title: Text('This PC', style: NexusType.pageTitle(c)),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(
          20,
          12,
          20,
          40,
        ),
        children: <Widget>[
          Text(
            'Your paired phone can open files in these folders, browse them one '
            'level at a time, and run the commands below. It cannot reach '
            'anything else on this PC.',
            style: NexusType.bubble(c).copyWith(color: c.textMuted),
          ),
          const SizedBox(height: 24),

          const NexusSectionLabel('Shared folders', first: true),
          if (_folders.isEmpty)
            _note(c, kNexusNoSharedFoldersText)
          else
            for (final String folder in _folders)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: NexusRow(
                  key: nexusSharedFolderKey(folder),
                  title: _nameOf(folder),
                  subtitle: folder,
                  leading: const NexusIconTile(Icons.folder_outlined),
                  trailing: IconButton(
                    key: nexusRemoveSharedFolderKey(folder),
                    tooltip: 'Stop sharing',
                    icon: Icon(
                      Icons.remove_circle_outline,
                      size: 20,
                      color: c.danger,
                    ),
                    onPressed: () => unawaited(_removeFolder(folder)),
                  ),
                ),
              ),
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: kNexusAddSharedFolder,
                onPressed: _picking ? null : () => unawaited(_addFolder()),
                icon: Icon(Icons.add, size: 18, color: c.accent),
                label: Text(
                  'Add a folder',
                  style: NexusType.bubble(c).copyWith(color: c.accent),
                ),
              ),
            ),
          ),
          const SizedBox(height: 24),

          const NexusSectionLabel('Saved commands'),
          if (_commands.isEmpty)
            _note(c, kNexusNoSavedCommandsText)
          else
            for (final PcSavedCommand command in _commands)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: NexusRow(
                  key: nexusSavedPcCommandKey(command.id),
                  title: command.name,
                  subtitle: command.folder.isEmpty
                      ? command.command
                      : '${command.command}  ·  in ${command.folder}',
                  leading: const NexusIconTile(Icons.terminal_rounded),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      IconButton(
                        key: nexusEditPcCommandKey(command.id),
                        tooltip: 'Edit',
                        icon: Icon(
                          Icons.edit_outlined,
                          size: 18,
                          color: c.textMuted,
                        ),
                        onPressed: () => unawaited(_editCommand(command)),
                      ),
                      IconButton(
                        key: nexusDeletePcCommandKey(command.id),
                        tooltip: 'Delete',
                        icon: Icon(
                          Icons.delete_outline,
                          size: 18,
                          color: c.textMuted,
                        ),
                        onPressed: () => unawaited(_deleteCommand(command)),
                      ),
                    ],
                  ),
                ),
              ),
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: kNexusAddPcCommand,
                onPressed: () => unawaited(_editCommand(null)),
                icon: Icon(Icons.add, size: 18, color: c.accent),
                label: Text(
                  'Add a command',
                  style: NexusType.bubble(c).copyWith(color: c.accent),
                ),
              ),
            ),
          ),
          const SizedBox(height: 24),
          _note(
            c,
            'Your phone can read these two lists. It cannot add, edit or delete '
            'anything here, and it never sees the text of a command it runs.',
          ),
        ],
      ),
    );
  }

  Widget _note(NexusUiColors c, String text) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Text(
      text,
      style: NexusType.bubble(c).copyWith(color: c.textMuted),
    ),
  );
}

/// The command editor: a name, the exact text, and where it runs.
///
/// The text is the owner's own and it is what will run, so the dialog says so
/// once, in the field's helper line, rather than after the fact.
class PcCommandDialog extends StatefulWidget {
  const PcCommandDialog({
    super.key,
    this.existing,
    required this.pickFolder,
  });

  /// The command being edited, or null for a new one.
  final PcSavedCommand? existing;

  /// Opens the folder picker for the working folder.
  final Future<String?> Function() pickFolder;

  @override
  State<PcCommandDialog> createState() => _PcCommandDialogState();
}

class _PcCommandDialogState extends State<PcCommandDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.existing?.name ?? '',
  );
  late final TextEditingController _text = TextEditingController(
    text: widget.existing?.command ?? '',
  );
  late final TextEditingController _folder = TextEditingController(
    text: widget.existing?.folder ?? '',
  );
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _text.dispose();
    _folder.dispose();
    super.dispose();
  }

  Future<void> _chooseFolder() async {
    final String? path = await widget.pickFolder();
    if (path == null || !mounted) return;
    setState(() => _folder.text = path);
  }

  void _save() {
    final String name = _name.text.trim();
    final String text = _text.text.trim();
    if (name.isEmpty || text.isEmpty) {
      setState(() => _error = 'A command needs a name and its text.');
      return;
    }
    final String folder = _folder.text.trim();
    if (folder.isNotEmpty &&
        FileSystemEntity.typeSync(folder) != FileSystemEntityType.directory) {
      setState(() => _error = 'That working folder is not there.');
      return;
    }
    Navigator.pop(
      context,
      PcSavedCommand(
        id: widget.existing?.id ?? 'c${DateTime.now().microsecondsSinceEpoch}',
        name: name,
        command: text,
        folder: folder,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(
        widget.existing == null ? 'Save a command' : 'Edit this command',
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            TextFormField(
              key: kNexusPcCommandName,
              controller: _name,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'Name',
                helperText: 'What your phone shows in its list.',
              ),
            ),
            TextFormField(
              key: kNexusPcCommandText,
              controller: _text,
              decoration: const InputDecoration(
                labelText: 'Command',
                helperText: 'This exact text runs on this PC. Nothing else does.',
              ),
            ),
            Row(
              children: <Widget>[
                Expanded(
                  child: TextFormField(
                    key: kNexusPcCommandFolder,
                    controller: _folder,
                    decoration: const InputDecoration(
                      labelText: 'Working folder',
                      helperText: 'Optional. Where the command starts.',
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Choose a folder',
                  icon: const Icon(Icons.folder_open_outlined, size: 20),
                  onPressed: () => unawaited(_chooseFolder()),
                ),
              ],
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  _error!,
                  style: NexusType.rowMeta(context.ui).copyWith(
                    color: context.ui.danger,
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        TextButton(
          key: kNexusPcCommandSave,
          onPressed: _save,
          child: const Text('Save'),
        ),
      ],
    );
  }
}
