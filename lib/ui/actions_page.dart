import 'dart:async' show unawaited;
// The actions page: what this device can do, in a person's words, one tap away.
//
// Three things share this screen because they are one idea — "a job I can start
// from here":
//
//   * the verified actions, grouped by the job they serve (open, send, call,
//     media, timers), each showing the sentence a person would say;
//   * the owner's own buttons: a phrase he wrote standing for one action he
//     picked, saved in the app's own store;
//   * nothing else. An action this platform cannot run is not drawn, and a page
//     with no runner behind it says why instead of drawing a dead list.
//
// No model is involved here at any point. A tap hands a request straight to the
// executor the shell owns.
import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../core/action_jobs.dart';
import '../core/failure_log.dart';
import '../core/agent_contract.dart' show AgentRequest;
import '../core/device_actions.dart' show ActionResult;
import '../core/pc_control.dart'
    show
      PcCommandBrief,
      PcFolderEntry,
      PcFolderListing,
      PcFolderShare,
      PcOutcome,
      PcShares,
      PcVerb,
      pcVerbTruth;
import '../core/pc_remote.dart' show PcRemote, kPcUnreadableList;
import '../core/saved_buttons.dart';
import '../core/store.dart' show NexusStore;
import 'theme.dart';

/// The page itself, for a test that lands on it without a shell.
const Key kNexusActionsPage = Key('nexus-actions-page');

/// One verified action's row, by its registry id.
Key nexusActionRowKey(String id) => Key('nexus-action-$id');

/// One owner-made button, by its saved id.
Key nexusSavedButtonKey(String id) => Key('nexus-button-$id');

/// The line that says there is nothing to run with, when there is nothing.
/// What the page says when the user has switched jobs off.
const String kNexusActionsOffText =
    'Jobs are off in Settings → Tools. Turn them on to run one.';

const String kNexusNoRunnerText =
    'This build of Nexus has no action runner, so nothing on this page '
    'could run. The phone and PC builds have one.';

/// The line a page says when the owner has saved no buttons yet.
const String kNexusNoButtonsText =
    'No buttons of your own yet. Write a phrase, pick an action, and it is one '
    'tap from now on.';

/// The button that opens the PC's folder browser, and the one that opens its
/// list of saved commands. Both read a list from the PC first.
const Key kNexusPcOpenButton = Key('nexus-pc-open');
const Key kNexusPcRunButton = Key('nexus-pc-run');

/// The bottom sheet that lists one level of a shared folder.
const Key kNexusPcBrowserSheet = Key('nexus-pc-browser');

/// One entry in the browser sheet, by the path the PC sent.
Key nexusPcBrowserEntryKey(String path) => Key('nexus-pc-entry-$path');

/// One saved command in the picker, by its id on the PC.
Key nexusPcCommandPickKey(String id) => Key('nexus-pc-command-$id');

/// What the phone says when the PC shares no folder. It names the way out on
/// the PC, because that is where the fix is.
const String kNexusPcNoFolders =
    'Your PC shares no folder yet, so there is nothing to pick. On the PC, '
    'open Settings → This PC, add a folder, then try again.';

/// What the phone says when the PC has no saved command.
const String kNexusPcNoCommands =
    'Your PC has no saved command yet. On the PC, open Settings → This PC, '
    'save one, then try again.';

class ActionsPage extends StatefulWidget {
  const ActionsPage({
    super.key,
    this.run,
    this.store,
    this.platform,
    this.pc,
    this.pcReason = '',
  });

  /// The runner the shell owns. Null when the shell was built without one —
  /// every widget test, and a build with no services — and the page then says
  /// so rather than offering rows that cannot run.
  final Future<ActionResult> Function(AgentRequest request)? run;

  /// Where the owner's buttons are saved. Null means none can be kept, and the
  /// button list says that instead of pretending to save.
  final NexusStore? store;

  /// The platform whose actions are listed; null reads this machine's.
  final String? platform;

  /// The paired PC this phone may control, or null when there is none. Null is
  /// the only honest state in which no control is drawn.
  final PcRemote? pc;

  /// Why there is no PC to control. Printed where the controls would be, so the
  /// page says the reason instead of showing nothing.
  final String pcReason;

  @override
  State<ActionsPage> createState() => _ActionsPageState();
}

class _ActionsPageState extends State<ActionsPage> {
  late List<SavedButton> _buttons = SavedButtons.read(widget.store);
  String? _running;
  bool _pcBusy = false;

  /// True while the PC is being asked for a list. The two picker buttons say so
  /// rather than looking dead.
  bool _pcLoading = false;
  final TextEditingController _focusController = TextEditingController();

  @override
  void dispose() {
    _focusController.dispose();
    super.dispose();
  }

  String get _platform =>
      widget.platform ??
      (Platform.isAndroid ? 'android' : Platform.operatingSystem);

  @override
  Widget build(BuildContext context) {
    final NexusPalette palette = NexusPalette.of(context);
    final List<(ActionJob, List<JobAction>)> groups = actionsByJob(
      platform: _platform,
    );
    return Scaffold(
      backgroundColor: palette.bg,
      appBar: AppBar(
        backgroundColor: palette.bg,
        foregroundColor: palette.textPrimary,
        title: Text('Actions', style: NexusType.title),
      ),
      body: ListView(
        key: kNexusActionsPage,
        padding: const EdgeInsets.fromLTRB(
          NexusSpace.page,
          NexusSpace.sm,
          NexusSpace.page,
          NexusSpace.huge,
        ),
        children: <Widget>[
          Text(
            'Tap one and it runs here, now. No model, no network.',
            style: NexusType.body.copyWith(color: palette.textSecondary),
          ),
          const SizedBox(height: NexusSpace.lg),
          if (!(widget.store?.actions ?? true))
            _note(palette, kNexusActionsOffText)
          else if (widget.run == null)
            _note(palette, kNexusNoRunnerText)
          // A device whose catalogue is empty is not a device still loading:
          // the page says so in one line instead of showing an introduction
          // above nothing. The iPhone has no job in the catalogue yet, which
          // is what this gap used to hide.
          else if (groups.isEmpty)
            _note(
              palette,
              _platform == 'ios'
                  ? 'No job in this build runs on this iPhone yet. Everything '
                        'else on Home still works.'
                  : 'No job in this build runs on this device yet.',
            )
          else
            for (final (ActionJob job, List<JobAction> actions) in groups) ...[
              _heading(palette, job.label),
              for (final JobAction action in actions)
                _row(
                  palette,
                  key: nexusActionRowKey(action.id),
                  label: action.sentence,
                  busy: _running == action.id,
                  onTap: () => _runAction(action),
                ),
              const SizedBox(height: NexusSpace.lg),
            ],
          _heading(palette, 'On your PC'),
          if (widget.pc == null)
            _note(
              palette,
              widget.pcReason.isEmpty ? kNexusNoPcText : widget.pcReason,
            )
          else
            for (final (PcVerb verb, Widget control) in _pcControls(palette))
              _pcBlock(palette, verb, control),
          const SizedBox(height: NexusSpace.lg),
          _heading(palette, 'My buttons'),
          if (widget.store == null)
            _note(palette, kNexusNoStoreText)
          else ...<Widget>[
            if (_buttons.isEmpty) _note(palette, kNexusNoButtonsText),
            for (final SavedButton button in _buttons)
              _savedRow(palette, button),
            const SizedBox(height: NexusSpace.sm),
            _addRow(palette),
          ],
        ],
      ),
    );
  }

  /// The three controls, each with the platform truth above it and its own
  /// button, in the order they were asked for.
  ///
  /// Two of them open a picker built from a list the PC sent. The phone never
  /// guesses a path or an id, and it never draws a list it did not receive.
  List<(PcVerb, Widget)> _pcControls(NexusPalette palette) =>
      <(PcVerb, Widget)>[
        (
          PcVerb.openPath,
          _pcPickButton(
            palette,
            kNexusPcOpenButton,
            'Choose a file or folder…',
            _pickFile,
          ),
        ),
        (
          PcVerb.focusWindow,
          _pcForm(
            palette,
            _focusController,
            'Window title',
            'Focus',
            _sendFocus,
          ),
        ),
        (
          PcVerb.runSavedCommand,
          _pcPickButton(
            palette,
            kNexusPcRunButton,
            'Choose a saved command…',
            _pickCommand,
          ),
        ),
      ];

  /// A button that opens a picker. It carries the same busy state as the forms,
  /// so a second tap cannot start a second request.
  Widget _pcPickButton(
    NexusPalette palette,
    Key key,
    String label,
    Future<void> Function() onTap,
  ) => Align(
    alignment: Alignment.centerLeft,
    child: TextButton.icon(
      key: key,
      onPressed: _pcBusy || _pcLoading ? null : () => unawaited(onTap()),
      icon: _pcLoading
          ? SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: palette.textTertiary,
              ),
            )
          : Icon(Icons.folder_open_outlined, size: 18, color: palette.accent),
      label: Text(
        label,
        style: NexusType.body.copyWith(color: palette.accent),
      ),
    ),
  );

  /// Asks the PC what it shares. Null when there is no PC to ask.
  ///
  /// Nothing is read at boot: the list is fetched on the tap that needs it, so
  /// opening the page costs the PC nothing.
  Future<PcOutcome?> _askShares() async {
    final PcRemote? pc = widget.pc;
    if (pc == null) return null;
    setState(() => _pcLoading = true);
    PcOutcome outcome;
    try {
      outcome = await pc.listShared();
    } catch (error) {
      outcome = PcOutcome.refused('The request could not be sent ($error).');
    }
    if (mounted) setState(() => _pcLoading = false);
    return outcome;
  }

  /// The saved commands, picked from the PC's own list.
  Future<void> _pickCommand() async {
    final PcOutcome? outcome = await _askShares();
    if (outcome == null || !mounted) return;
    final PcShares? shares = outcome.shares;
    if (shares == null) {
      // A refusal, a timeout, or a list this build cannot read. All three are
      // said in words; none of them draws a command that may not exist.
      _say(outcome.ok ? kPcUnreadableList : outcome.message);
      return;
    }
    if (shares.commands.isEmpty) {
      _say(kNexusPcNoCommands);
      return;
    }
    final String? id = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: NexusPalette.of(context).surface,
      builder: (BuildContext sheet) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                NexusSpace.md,
                NexusSpace.md,
                NexusSpace.md,
                NexusSpace.xs,
              ),
              child: Text(
                'Commands saved on your PC',
                style: NexusType.caption.copyWith(
                  color: NexusPalette.of(context).textTertiary,
                ),
              ),
            ),
            for (final PcCommandBrief command in shares.commands)
              ListTile(
                key: nexusPcCommandPickKey(command.id),
                title: Text(command.name),
                subtitle: Text(
                  command.id,
                  style: NexusType.caption.copyWith(
                    color: NexusPalette.of(context).textTertiary,
                  ),
                ),
                onTap: () => Navigator.pop(sheet, command.id),
              ),
          ],
        ),
      ),
    );
    if (id == null || !mounted) return;
    await _sendPc((PcRemote pc) => pc.runSaved(id));
  }

  /// A file to open, picked by walking the PC's shared folders one level at a
  /// time. The list is the PC's; a folder that is not shared never appears.
  Future<void> _pickFile() async {
    final PcRemote? pc = widget.pc;
    final PcOutcome? outcome = await _askShares();
    if (pc == null || outcome == null || !mounted) return;
    final PcShares? shares = outcome.shares;
    if (shares == null) {
      _say(outcome.ok ? kPcUnreadableList : outcome.message);
      return;
    }
    if (shares.folders.isEmpty) {
      _say(kNexusPcNoFolders);
      return;
    }
    String? root = shares.folders.single.path;
    if (shares.folders.length > 1) {
      root = await showModalBottomSheet<String>(
        context: context,
        backgroundColor: NexusPalette.of(context).surface,
        builder: (BuildContext sheet) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: <Widget>[
              for (final PcFolderShare folder in shares.folders)
                ListTile(
                  key: nexusPcBrowserEntryKey(folder.path),
                  leading: const Icon(Icons.folder_outlined, size: 20),
                  title: Text(folder.name),
                  subtitle: Text(
                    folder.path,
                    style: NexusType.caption.copyWith(
                      color: NexusPalette.of(context).textTertiary,
                    ),
                  ),
                  onTap: () => Navigator.pop(sheet, folder.path),
                ),
            ],
          ),
        ),
      );
    }
    if (root == null || !mounted) return;
    final PcFolderEntry? entry = await showModalBottomSheet<PcFolderEntry>(
      context: context,
      isScrollControlled: true,
      backgroundColor: NexusPalette.of(context).surface,
      builder: (BuildContext sheet) =>
          PcBrowserSheet(key: kNexusPcBrowserSheet, pc: pc, path: root!),
    );
    if (entry == null || !mounted) return;
    await _sendPc((PcRemote pc) => pc.openPath(entry.path));
  }

  Widget _pcBlock(NexusPalette palette, PcVerb verb, Widget control) => Padding(
    padding: const EdgeInsets.only(bottom: NexusSpace.md),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          verb.label,
          style: NexusType.body.copyWith(color: palette.textPrimary),
        ),
        const SizedBox(height: NexusSpace.xxs),
        Text(
          pcVerbTruth(verb),
          style: NexusType.caption.copyWith(color: palette.textTertiary),
        ),
        const SizedBox(height: NexusSpace.xs),
        control,
      ],
    ),
  );

  Widget _pcForm(
    NexusPalette palette,
    TextEditingController controller,
    String label,
    String action,
    Future<void> Function() send,
  ) => Row(
    children: <Widget>[
      Expanded(
        child: TextFormField(
          controller: controller,
          keyboardType: TextInputType.text,
          decoration: InputDecoration(
            labelText: label,
            isDense: true,
            border: const OutlineInputBorder(),
          ),
          onFieldSubmitted: (String _) => unawaited(send()),
        ),
      ),
      const SizedBox(width: NexusSpace.sm),
      TextButton(
        onPressed: _pcBusy ? null : () => unawaited(send()),
        child: Text(
          _pcBusy ? '…' : action,
          style: NexusType.body.copyWith(color: palette.accent),
        ),
      ),
    ],
  );

  Future<void> _sendFocus() async {
    final String title = _focusController.text.trim();
    if (title.isEmpty) {
      _say('Type part of the window title you want in front.');
      return;
    }
    await _sendPc((PcRemote pc) => pc.focusWindow(title));
  }

  /// One path for all three: the phone asks, waits, and shows the PC's own
  /// answer. Nothing is reported as done before the PC says so.
  Future<void> _sendPc(Future<PcOutcome> Function(PcRemote pc) ask) async {
    final PcRemote? pc = widget.pc;
    if (pc == null || _pcBusy) return;
    setState(() => _pcBusy = true);
    PcOutcome outcome;
    try {
      outcome = await ask(pc);
    } catch (error) {
      outcome = PcOutcome.refused('The request could not be sent ($error).');
    }
    if (!mounted) return;
    setState(() => _pcBusy = false);
    _say(outcome.message);
  }

  Widget _heading(NexusPalette palette, String text) => Padding(
    padding: const EdgeInsets.only(bottom: NexusSpace.sm),
    child: Text(
      text,
      style: NexusType.caption.copyWith(
        color: palette.textTertiary,
        letterSpacing: 0.6,
      ),
    ),
  );

  Widget _note(NexusPalette palette, String text) => Padding(
    padding: const EdgeInsets.only(bottom: NexusSpace.md),
    child: Text(
      text,
      style: NexusType.caption.copyWith(color: palette.textTertiary),
    ),
  );

  Widget _row(
    NexusPalette palette, {
    required Key key,
    required String label,
    required VoidCallback onTap,
    bool busy = false,
    Widget? trailing,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: NexusSpace.xs),
    child: Material(
      color: palette.surface,
      borderRadius: NexusRadius.card,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: key,
        onTap: busy ? null : onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: NexusSpace.md,
            vertical: NexusSpace.md,
          ),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  label,
                  style: NexusType.body.copyWith(color: palette.textPrimary),
                ),
              ),
              if (busy)
                SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: palette.textTertiary,
                  ),
                ),
              if (trailing != null) ...<Widget>[
                const SizedBox(width: NexusSpace.sm),
                trailing,
              ],
            ],
          ),
        ),
      ),
    ),
  );

  Widget _savedRow(NexusPalette palette, SavedButton button) => _row(
    palette,
    key: nexusSavedButtonKey(button.id),
    label: button.phrase,
    busy: _running == button.id,
    onTap: () => _runButton(button),
    trailing: Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        IconButton(
          tooltip: 'Rename',
          icon: Icon(Icons.edit_outlined, size: 18, color: palette.textTertiary),
          onPressed: () => _rename(button),
        ),
        IconButton(
          tooltip: 'Delete',
          icon: Icon(Icons.delete_outline, size: 18, color: palette.textTertiary),
          onPressed: () => _delete(button),
        ),
      ],
    ),
  );

  Widget _addRow(NexusPalette palette) => Align(
    alignment: Alignment.centerLeft,
    child: TextButton.icon(
      onPressed: _add,
      icon: Icon(Icons.add, size: 18, color: palette.accent),
      label: Text(
        'New button',
        style: NexusType.body.copyWith(color: palette.accent),
      ),
    ),
  );

  Future<void> _runAction(JobAction action) async {
    final AgentRequest? request = requestForSentence(
      action.sentence,
      requestId: 'tile-${action.id}',
    );
    if (request == null) {
      _say('Nexus could not read "${action.sentence}" — nothing ran.');
      return;
    }
    await _dispatch(action.id, request);
  }

  Future<void> _runButton(SavedButton button) =>
      _dispatch(button.id, button.request());

  /// One path for every tap: the runner, then the runner's own words. A tap
  /// never invents a message, so a success cannot be reported for a failure.
  Future<void> _dispatch(String id, AgentRequest request) async {
    // The switch is the gate, not the page: a job that is off must not run
    // even if a tap reached this far.
    if (!(widget.store?.actions ?? true)) {
      _say('Jobs are off in Settings → Tools. Turn them on to run this.');
      return;
    }
    final Future<ActionResult> Function(AgentRequest)? run = widget.run;
    if (run == null) return;
    setState(() => _running = id);
    ActionResult result;
    try {
      result = await run(request);
    } catch (_) {
      result = const ActionResult(false, 'That action could not run.');
    }
    if (!mounted) return;
    setState(() => _running = null);
    _say(result.message);
    if (!result.ok) {
      FailureLog.instance.record(
        tool: 'Jobs and actions',
        sentence: result.message,
        detail: 'action: $id\nrequest: ${request.action}',
        action: FailureAction.retry,
      );
    }
  }

  void _say(String message) {
    if (message.trim().isEmpty) return;
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _delete(SavedButton button) async {
    final List<SavedButton> next = <SavedButton>[
      for (final SavedButton other in _buttons)
        if (other.id != button.id) other,
    ];
    SavedButtons.write(widget.store, next);
    setState(() => _buttons = next);
  }

  Future<void> _rename(SavedButton button) async {
    final String? phrase = await _askPhrase(
      title: 'Rename button',
      initial: button.phrase,
      confirm: 'Save',
    );
    if (phrase == null || !mounted) return;
    final List<SavedButton> next = <SavedButton>[
      for (final SavedButton other in _buttons)
        if (other.id == button.id) SavedButtons.rename(other, phrase) else other,
    ];
    SavedButtons.write(widget.store, next);
    setState(() => _buttons = next);
  }

  Future<void> _add() async {
    final List<JobAction> choices = verifiedActions(platform: _platform);
    if (choices.isEmpty) {
      _say('No action is available to save on this device yet.');
      return;
    }
    final (String phrase, JobAction action)? picked = await _askNewButton(choices);
    if (picked == null || !mounted) return;
    final SavedButton? created = SavedButtons.create(
      id: 'b${DateTime.now().microsecondsSinceEpoch}',
      phrase: picked.$1,
      actionId: picked.$2.id,
      example: picked.$2.sentence,
    );
    if (created == null) return;
    final List<SavedButton> next = <SavedButton>[..._buttons, created];
    SavedButtons.write(widget.store, next);
    setState(() => _buttons = next);
  }

  Future<String?> _askPhrase({
    required String title,
    required String confirm,
    String initial = '',
  }) async {
    String value = initial;
    final String? answer = await showDialog<String>(
      context: context,
      builder: (BuildContext dialog) => AlertDialog(
        title: Text(title),
        content: TextFormField(
          initialValue: initial,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Phrase'),
          onChanged: (String text) => value = text,
          onFieldSubmitted: (String text) => Navigator.pop(dialog, text),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialog, value),
            child: Text(confirm),
          ),
        ],
      ),
    );
    final String trimmed = (answer ?? '').trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// Writes the phrase and picks the action. Both are required: a phrase with
  /// no action is not a button, and an action with no phrase has no label.
  ///
  /// The actions are listed, not dropped down: a menu that has to be opened
  /// before it can be read hides the one thing this dialog is about — what the
  /// button will run.
  Future<(String, JobAction)?> _askNewButton(List<JobAction> choices) async {
    String phrase = '';
    JobAction selected = choices.first;
    final (String, JobAction)? answer = await showDialog<(String, JobAction)>(
      context: context,
      builder: (BuildContext dialog) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setDialogState) =>
            AlertDialog(
              title: const Text('New button'),
              content: SizedBox(
                width: 320,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    TextFormField(
                      autofocus: true,
                      decoration: const InputDecoration(labelText: 'Phrase'),
                      onChanged: (String text) => phrase = text,
                    ),
                    const SizedBox(height: NexusSpace.md),
                    Text(
                      'What it runs',
                      style: NexusType.caption.copyWith(
                        color: NexusPalette.of(context).textTertiary,
                      ),
                    ),
                    const SizedBox(height: NexusSpace.xs),
                    SizedBox(
                      height: 200,
                      child: ListView(
                        shrinkWrap: true,
                        children: <Widget>[
                          for (final JobAction action in choices)
                            ListTile(
                              dense: true,
                              selected: action.id == selected.id,
                              leading: Icon(
                                action.id == selected.id
                                    ? Icons.radio_button_checked
                                    : Icons.radio_button_unchecked,
                                size: 18,
                              ),
                              title: Text(
                                action.sentence,
                                overflow: TextOverflow.ellipsis,
                              ),
                              onTap: () => setDialogState(
                                () => selected = action,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.pop(dialog),
                  child: const Text('Cancel'),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(dialog, (phrase, selected)),
                  child: const Text('Save'),
                ),
              ],
            ),
      ),
    );
    final String label = (answer?.$1 ?? '').trim();
    if (answer == null || label.isEmpty) return null;
    return (label, answer.$2);
  }
}

/// What the page says when the phone has no PC it may control.
const String kNexusNoPcText =
    'No PC is paired yet. Pair one in Devices to open files, focus windows and '
    'run saved commands from this phone.';

/// Says that this build cannot keep a button, where the button list would be.
const String kNexusNoStoreText =
    'This build has nowhere to keep your own buttons, so none are offered.';

/// One level of one shared folder, as the PC listed it.
///
/// The sheet owns its own stack of levels, so "Back" steps up the folders the
/// phone has already seen without asking the PC again for a list it sent. A
/// folder the owner did not share never appears here: the PC refuses a path
/// outside a shared folder and this sheet shows that refusal in its words.
class PcBrowserSheet extends StatefulWidget {
  const PcBrowserSheet({
    super.key,
    required this.pc,
    required this.path,
  });

  final PcRemote pc;
  final String path;

  @override
  State<PcBrowserSheet> createState() => _PcBrowserSheetState();
}

class _PcBrowserSheetState extends State<PcBrowserSheet> {
  final List<PcFolderListing> _stack = <PcFolderListing>[];
  bool _loading = true;
  String? _error;
  String _message = '';

  PcFolderListing? get _current => _stack.isEmpty ? null : _stack.last;

  @override
  void initState() {
    super.initState();
    unawaited(_load(widget.path));
  }

  Future<void> _load(String path) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    PcOutcome outcome;
    try {
      outcome = await widget.pc.browse(path);
    } catch (error) {
      outcome = PcOutcome.refused('The request could not be sent ($error).');
    }
    if (!mounted) return;
    final PcFolderListing? listing = outcome.listing;
    setState(() {
      _loading = false;
      _message = outcome.message;
      if (listing == null) {
        _error = outcome.ok ? kPcUnreadableList : outcome.message;
      } else {
        _stack.add(listing);
      }
    });
  }

  /// Back one level: the stack first, then the folder above it when the PC said
  /// that one is inside a shared folder too.
  Future<void> _back() async {
    if (_stack.length > 1) {
      setState(() => _stack.removeLast());
      return;
    }
    final String? parent = _current?.parent;
    if (parent == null) return;
    setState(() => _stack.clear());
    await _load(parent);
  }

  String _nameOf(String path) {
    final List<String> parts = path
        .split(RegExp(r'[\\/]+'))
        .where((String part) => part.isNotEmpty)
        .toList();
    return parts.isEmpty ? path : parts.last;
  }

  @override
  Widget build(BuildContext context) {
    final NexusPalette palette = NexusPalette.of(context);
    final PcFolderListing? listing = _current;
    final bool canGoBack = _stack.length > 1 || (listing?.parent != null);
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.6,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                NexusSpace.md,
                NexusSpace.sm,
                NexusSpace.xs,
                NexusSpace.xxs,
              ),
              child: Row(
                children: <Widget>[
                  if (canGoBack)
                    IconButton(
                      tooltip: 'Back',
                      icon: const Icon(Icons.arrow_back, size: 20),
                      onPressed: () => unawaited(_back()),
                    ),
                  Expanded(
                    child: Text(
                      listing == null
                          ? _nameOf(widget.path)
                          : _nameOf(listing.path),
                      style: NexusType.title.copyWith(color: palette.textPrimary),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                NexusSpace.md,
                0,
                NexusSpace.md,
                NexusSpace.xs,
              ),
              child: Text(
                'Only folders shared on your PC are listed here.',
                style: NexusType.caption.copyWith(color: palette.textTertiary),
              ),
            ),
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(NexusSpace.md),
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else if (_error != null)
              Padding(
                padding: const EdgeInsets.all(NexusSpace.md),
                child: Text(
                  _error!,
                  style: NexusType.body.copyWith(color: palette.textSecondary),
                ),
              )
            else ...<Widget>[
              if (listing != null && listing.entries.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(NexusSpace.md),
                  child: Text(
                    _message,
                    style: NexusType.body.copyWith(color: palette.textSecondary),
                  ),
                ),
              Expanded(
                child: ListView(
                  children: <Widget>[
                    for (final PcFolderEntry entry
                        in listing?.entries ?? const <PcFolderEntry>[])
                      ListTile(
                        key: nexusPcBrowserEntryKey(entry.path),
                        leading: Icon(
                          entry.isFolder
                              ? Icons.folder_outlined
                              : Icons.insert_drive_file_outlined,
                          size: 20,
                          color: entry.isFolder
                              ? palette.accent
                              : palette.textTertiary,
                        ),
                        title: Text(entry.name),
                        onTap: () {
                          if (entry.isFolder) {
                            unawaited(_load(entry.path));
                          } else {
                            Navigator.of(context).pop(
                              entry,
                            );
                          }
                        },
                      ),
                    if (listing != null && listing.cut)
                      Padding(
                        padding: const EdgeInsets.all(NexusSpace.md),
                        child: Text(
                          'This folder holds more than Nexus shows at once. '
                          'Open a smaller folder to see the rest.',
                          style: NexusType.caption.copyWith(
                            color: palette.textTertiary,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
