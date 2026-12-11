// The home: a grid of jobs, not a composer.
//
// Nexus is a helper for tasks. The model is optional, so the screen the app
// opens on is the list of things it can do with no model at all — files, a
// file sent to another device, reminders, what this device can run, a
// screenshot, the clipboard, the voice settings, and the chat as one tile
// among them.
//
// Every tile leads to something that already exists on this build: a screen
// that is already in the shell, a file that really moves, a capture the
// platform really takes, or a list this device really holds. A job with no
// wiring behind it is not drawn — an honest short list beats a tile that
// opens an apology.
import 'dart:async' show unawaited;
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/cupertino.dart' show CupertinoActionSheetAction;
import 'package:flutter/material.dart';

import '../core/attachment_pickers.dart' show AttachmentPickers;
import '../core/device_capabilities.dart' show DeviceCapabilities;
import '../core/dream.dart' show DreamInsight, DreamPass;
import '../core/mic_access.dart' show MicrophoneAccess;
import '../core/query_log.dart' show QueryLog;
import '../core/speech.dart' show SpeechInput;
import '../core/file_link.dart' show FileLink, FileSendResult;
import '../core/paired_devices.dart' show PairedDevice, PairedDevices;
import '../core/reminder_alarms.dart' show ReminderAlarms, ReminderPermission;
import '../core/reminders.dart' show Reminder;
import '../core/screen_capture.dart' show ScreenCapture, ScreenCaptureResult;
import '../core/tool_switches.dart' show ToolKind, ToolSwitches;
import '../mesh/mesh_service.dart' hide PairedDevice;
import 'components/nexus_ui.dart'
    show NexusPressable, showNexusActions, showNexusSheet;
import 'image_viewer_page.dart' show ImageViewerPage;
import 'reminder_form_sheet.dart'
    show showReminderFormSheet, reminderTimeLabel;
import 'theme.dart';

/// The key on each tile. Keys rather than words, so a test points at the same
/// target a thumb does whatever the wording becomes.
const Key kNexusTileTalk = Key('nexus-tile-talk');

/// The button in the Talk tile's explanation sheet that goes to Chat.
const Key kNexusTalkTypeInstead = Key('nexus-talk-type-instead');

/// The button in the same sheet that opens "This iPhone".
const Key kNexusTalkThisPhone = Key('nexus-talk-this-phone');

/// What a card says when its tool is switched off in Settings.
const String kToolOffLine = 'Off in Settings. Tap to turn it on.';

/// The gear beside Home's title: the way to Settings from the screen the app
/// opens on, without a trip through a card that happens to mention it.
const Key kNexusSettingsGear = Key('nexus-settings-gear');

/// The button under Home that opens the pairing sheet when nothing is paired.
const Key kNexusHomePairDevice = Key('nexus-home-pair-device');

/// The card that shows what the app has learned, and what it could learn.
const Key kNexusLearnCard = Key('nexus-learn-card');

/// The first-run card and its four rows, by key rather than by wording.
const Key kNexusFirstRunCard = Key('nexus-first-run-card');
const Key kNexusFirstRunReminder = Key('nexus-first-run-reminder');
const Key kNexusFirstRunActions = Key('nexus-first-run-actions');
const Key kNexusFirstRunPair = Key('nexus-first-run-pair');
const Key kNexusFirstRunModel = Key('nexus-first-run-model');
const Key kNexusFirstRunSkip = Key('nexus-first-run-skip');

/// The button in its sheet that runs a first pass when there is nothing yet.
const Key kNexusLearnStartPass = Key('nexus-learn-start-pass');

/// The button on one phrase that puts it back in the Chat field.
const Key kNexusLearnTryInChat = Key('nexus-learn-try-in-chat');
const Key kNexusTileFiles = Key('nexus-tile-files');
const Key kNexusTileSend = Key('nexus-tile-send');
const Key kNexusTileReminders = Key('nexus-tile-reminders');
const Key kNexusTileActions = Key('nexus-tile-actions');
const Key kNexusTileScreen = Key('nexus-tile-screen');
const Key kNexusTileClipboard = Key('nexus-tile-clipboard');
const Key kNexusTileVoice = Key('nexus-tile-voice');
const Key kNexusTileChat = Key('nexus-tile-chat');

/// The Reminders sheet's own action, by key rather than by wording. Its way
/// out is the close control every sheet carries (`kNexusSheetClose`).
const Key kNexusAddReminder = Key('nexus-add-reminder');

/// What the Chat field starts with when a reminder is added from the sheet, so
/// the user types the two facts that matter (what, and when) and nothing else.
const String kReminderDraftStart = 'Remind me to ';

/// The least a card is tall, in points: what the grid was drawn at first, and
/// what a title and a two-line subtitle need at the normal text size.
///
/// A least, not a fixed height. A card whose words need more grows, and every
/// card in its row grows with it, so a row still lines up.
const double kNexusCardMinHeight = 156;

/// How wide a card may get before the grid adds a column.
const double kNexusCardMaxWidth = 220;

/// The home grid.
///
/// It owns no state and starts no work: the tiles read the store and the mesh
/// they are handed, and a tap does one thing. A model is never asked for, and
/// nothing here loads one — the PC stays as light as it was before the screen
/// existed.
class NexusHomeGrid extends StatelessWidget {
  const NexusHomeGrid({
    super.key,
    required this.mesh,
    required this.onOpenFiles,
    required this.onOpenChat,
    required this.onOpenVoice,
    required this.onOpenActions,
    required this.onTalk,
    this.onOpenThisPhone,
    this.onTryPhrase,
    this.onAddReminder,
    this.onOpenSettings,
    this.onPair,
    this.firstRun = false,
    this.actionsSubtitle = 'Jobs this device can run.',
  });

  /// Forces the first-run examples on, for a test on a device that has already
  /// been opened once. The app never sets it; the phone tests do.
  @visibleForTesting
  static bool? debugForceFirstRun;

  /// The mesh, when this build has one. Null is a shell built without it: the
  /// two tiles that need a peer say so instead of drawing a dead control.
  final MeshService? mesh;

  /// The Files page, where a peer's tree is browsed and a local file is opened.
  final VoidCallback onOpenFiles;

  /// "This iPhone": the capability screen the Talk sheet links to. Null in a
  /// shell that has no such page (a widget test of this grid alone), and the
  /// sheet then offers only the ways it can take itself.
  final VoidCallback? onOpenThisPhone;

  /// The chat page, where typing and talking live.
  final VoidCallback onOpenChat;

  /// The actions page: the verified actions, grouped by job, plus the owner's
  /// own buttons. A callback for the same reason the voice page is one — the
  /// page needs the shell's action runner, which this screen never owns.
  final VoidCallback onOpenActions;

  /// What the Actions tile says. The shell replaces it with the real reason
  /// when it has no runner, so the tile never promises a page that cannot act.
  final String actionsSubtitle;

  /// Starts a new reminder: the shell switches to Chat with the start of the
  /// sentence in the field. Null is a build with nowhere to put the words, and
  /// the sheet then shows the list without offering the button.
  final VoidCallback? onAddReminder;

  /// The voice page. A callback rather than a route built here, because that
  /// page belongs to the shell's settings library and this screen is a
  /// library of its own.
  final VoidCallback onOpenVoice;

  /// Opens live conversation: the shell switches to Chat and asks that tab to
  /// start a session. A callback for the same reason the others are — the
  /// microphone, the recognizer and the page all belong to the chat tab, and
  /// this screen owns none of them.
  final VoidCallback onTalk;

  /// Puts a phrase in the Chat field and switches there. Null is a build with
  /// nowhere to put the words, and the Learn sheet then only opens Chat.
  final void Function(String phrase)? onTryPhrase;

  /// The Settings tab, for the optional model download offered on a first run.
  final VoidCallback? onOpenSettings;

  /// The pairing sheet, for the third example. Null is a build with no mesh,
  /// and that row then says so instead of opening nothing.
  final VoidCallback? onPair;

  /// True on the first run of a fresh install: the three examples are drawn
  /// above the grid, and they go away for good once the app has been opened.
  final bool firstRun;

  @override
  Widget build(BuildContext context) {
    final NexusPalette palette = NexusPalette.of(context);
    final bool android = Platform.isAndroid;

    final List<_JobTile> jobs = <_JobTile>[
      // First, because talking is the shortest way to use the app — and the
      // tile says what this device can really do about it rather than
      // promising a wake word the iPhone does not have.
      _JobTile(
        key: kNexusTileTalk,
        icon: Icons.graphic_eq_rounded,
        title: 'Talk',
        subtitle: _talkLine(),
        onTap: _talkTap(context),
      ),
      // Files and Send are not gated by the file-sharing switch: that switch
      // stops *paired devices* browsing this phone, and these two are the user
      // sending something out, one tap at a time.
      _JobTile(
        key: kNexusTileFiles,
        icon: Icons.folder_outlined,
        title: 'Files',
        subtitle: 'This device, or a paired one.',
        onTap: onOpenFiles,
      ),
      _JobTile(
        key: kNexusTileSend,
        icon: Icons.send_outlined,
        title: 'Send a file',
        subtitle: 'Pick a file, then the device.',
        onTap: () => _sendFile(context),
      ),
      _JobTile(
        key: kNexusTileReminders,
        icon: Icons.alarm_outlined,
        title: 'Reminders',
        subtitle: _off(ToolKind.reminders)
            ? kToolOffLine
            : 'What will ring, and when.',
        onTap: _off(ToolKind.reminders) ? _backToTools : () => _openReminders(context),
      ),
      _JobTile(
        key: kNexusTileActions,
        icon: Icons.bolt_outlined,
        title: 'Actions',
        subtitle: _off(ToolKind.actions) ? kToolOffLine : actionsSubtitle,
        onTap: _off(ToolKind.actions) ? _backToTools : onOpenActions,
      ),
      _JobTile(
        key: kNexusTileScreen,
        icon: Icons.photo_camera_outlined,
        title: 'Screenshot',
        // The card states its limit, the way the Talk tile does: a card that
        // promises a screenshot and then answers "needs Android" is a card that
        // lied for one tap.
        subtitle: _off(ToolKind.screenCapture)
            ? kToolOffLine
            : android
            ? 'One frame of this screen.'
            : 'Not on iPhone yet. Needs Android.',
        onTap: _off(ToolKind.screenCapture)
            ? _backToTools
            : () => _captureScreen(context),
      ),
      // The clipboard switch stops the automatic push of what you copy. This
      // card is the deliberate one: one copy, sent now, because the user asked.
      _JobTile(
        key: kNexusTileClipboard,
        icon: Icons.content_paste_outlined,
        title: 'Send clipboard',
        subtitle: 'Copy here, paste on the other device.',
        onTap: () => _sendClipboard(context),
      ),
      _JobTile(
        key: kNexusTileVoice,
        icon: Icons.mic_none_outlined,
        title: 'Voice',
        // Spoken replies work on this phone; listening and the wake word do
        // not. The card says the working half and names the missing one, so it
        // agrees with the Talk tile and with the Voice page.
        subtitle: SpeechInput.current.available
            ? 'Wake word and spoken replies.'
            : 'Spoken replies. Voice input needs Android.',
        onTap: onOpenVoice,
      ),
      _JobTile(
        key: kNexusTileChat,
        icon: Icons.forum_outlined,
        title: 'Chat',
        // "Type or talk. No model needed." was two claims, and both were
        // wrong on this phone: talking needs Android, and a real answer needs
        // a model — the quick ones (time, sums, actions) do not, which is what
        // the card says now.
        // Four words, not seven: "Type a question. Quick answers need no
        // model" ran past the card's second line at 375 pt and was cut
        // mid-sentence, so the promise stayed and the preamble went.
        subtitle: 'Quick answers need no model.',
        onTap: onOpenChat,
      ),
    ];

    // Every card in the grid, in reading order. Learn is the tenth one: a tile
    // in the same two columns rather than a wide row of its own, so the grid
    // ends on a full row and no card is left alone beside an empty cell.
    final List<Widget> cards = <Widget>[
      for (final _JobTile job in jobs) _Tile(job: job),
      _LearnCard(onOpenChat: onOpenChat, onTryPhrase: onTryPhrase),
    ];

    return ColoredBox(
      color: palette.bg,
      child: SafeArea(
        bottom: false,
        child: _HomeList(
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    'Nexus',
                    style: NexusType.display.copyWith(
                      color: palette.textPrimary,
                    ),
                  ),
                ),
                // The way in that the walkthrough could not find: three
                // sentences on this screen say "in Settings", and the tab bar
                // is not an answer when the first-run card fills the screen.
                if (onOpenSettings != null)
                  IconButton(
                    key: kNexusSettingsGear,
                    tooltip: 'Settings',
                    onPressed: onOpenSettings,
                    icon: Icon(
                      Icons.settings_outlined,
                      color: palette.textSecondary,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: NexusSpace.xs),
            // The old line here was a promise, not a fact: "no model, no
            // network and no account" sat next to a Screenshot card that needs
            // Android. This says what the screen really offers, and every card
            // that needs something says so on its own face.
            Text(
              'Things this phone can do with no model and no account.',
              style: NexusType.body.copyWith(color: palette.textSecondary),
            ),
            const SizedBox(height: NexusSpace.sm),
            Text(
              'The model is optional. A card that needs something says so.',
              style: NexusType.caption.copyWith(color: palette.textTertiary),
            ),
            // A first run is three things that work now, not a download
            // prompt: the model is the fourth row, and Skip is the way past
            // all of it.
            if (firstRun || NexusHomeGrid.debugForceFirstRun == true) ...<Widget>[
              const SizedBox(height: NexusSpace.lg),
              _FirstRunCard(
                onAddReminder: onAddReminder,
                onOpenActions: onOpenActions,
                onPair: onPair,
                onOpenSettings: onOpenSettings,
                onOpenChat: onOpenChat,
              ),
            ],
            const SizedBox(height: NexusSpace.xl),
            // A heading, so the screen has chrome: the first-run card ends and
            // the grid starts, and a line that names the grid is what says
            // there is more below the fold rather than an unexplained jump
            // from a box of rows to a wall of tiles.
            Text(
              'WHAT YOU CAN DO',
              style: NexusType.caption.copyWith(
                color: palette.textTertiary,
                letterSpacing: 0.8,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: NexusSpace.sm),
            LayoutBuilder(
              builder: (BuildContext context, BoxConstraints constraints) {
                // Two columns on a phone, more on a wide window. The card's
                // width is a maximum, so a 320dp phone still gets two, and a
                // 980dp desktop column gets four or five without a second
                // rule.
                const double gap = NexusSpace.md;
                final int columns = math.max(
                  1,
                  (constraints.maxWidth /
                          (kNexusCardMaxWidth + gap))
                      .ceil(),
                );
                final double cardWidth =
                    (constraints.maxWidth - gap * (columns - 1)) / columns;
                final List<List<Widget>> rows = <List<Widget>>[
                  for (int start = 0; start < cards.length; start += columns)
                    cards.sublist(
                      start,
                      math.min(start + columns, cards.length),
                    ),
                ];

                // Rows, not a fixed-extent grid. A card is as tall as its own
                // parts, and the row's tallest card sets the height of every
                // card beside it: a grid extent is one number for all of
                // them, and that number was 156 while an iPhone's font made
                // the two-line subtitles need more, so the last line was
                // painted past the card's edge and cut. A row cannot overflow
                // the card it is measured from.
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    for (int r = 0; r < rows.length; r++) ...<Widget>[
                      if (r > 0) const SizedBox(height: gap),
                      IntrinsicHeight(
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            for (int c = 0; c < rows[r].length; c++) ...<Widget>[
                              if (c > 0) const SizedBox(width: gap),
                              SizedBox(width: cardWidth, child: rows[r][c]),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ],
                );
              },
            ),
            const SizedBox(height: NexusSpace.lg),
            Text(
              _pairedLine(),
              style: NexusType.caption.copyWith(color: palette.textTertiary),
            ),
            // Nothing paired is the state where the line above needs a way
            // out, not only a sentence: "add a device in Devices" names a
            // place, and this opens it.
            if (!_hasPeer && onPair != null)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  key: kNexusHomePairDevice,
                  onPressed: onPair,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                  ),
                  child: const Text('Pair a device'),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Whether one tool is switched off in Settings.
  ///
  /// A build with no mesh has no store, and no switches to read: nothing is
  /// off there, because nothing can be turned off.
  bool _off(ToolKind tool) {
    final MeshService? m = mesh;
    return m != null && !ToolSwitches.of(m.store).isOn(tool);
  }

  /// The way back on: Settings, where the switch lives.
  void _backToTools() => onOpenSettings?.call();

  /// What the Talk tile says about this device, in one short line.
  ///
  /// Three honest answers, and no fourth: a device that can listen and has not
  /// been refused, a device whose microphone the user turned off, and a device
  /// with no recognizer at all. The last one is the iPhone today — the speech
  /// channel is Android's (`lib/core/speech.dart`), so the tile says so
  /// instead of offering a page that would sit on a closed microphone.
  /// The platform question is [SpeechInput.available], not
  /// [DeviceCapabilities.microphoneAvailable]: the latter already folds in a
  /// permanent refusal, and a refused microphone on Android would then be told
  /// it is "not on this iPhone" — the wrong reason, on the wrong device.
  ///
  /// Every line is short enough for two lines at 375 pt and at 200 % text: the
  /// card shortens what does not fit with an ellipsis, and a line that ends in
  /// "…" is the same as a card that says nothing.
  static String _talkLine() {
    if (!SpeechInput.current.available) {
      return 'Not on iPhone yet. Needs Android.';
    }
    if (MicrophoneAccess.permanentlyDenied) {
      return 'Microphone off. Tap Settings.';
    }
    return 'Tap to talk. Wake word too.';
  }

  /// What a tap on the Talk tile does, which is never nothing.
  ///
  /// Where the microphone can open, the shell starts a live session and that
  /// page asks for the permission itself. Where it cannot, the tap opens the
  /// sentence that explains why — a card that does nothing is the dead screen
  /// this tile exists to avoid.
  VoidCallback _talkTap(BuildContext context) {
    if (!SpeechInput.current.available) {
      return () => _explainNoVoice(context);
    }
    if (MicrophoneAccess.permanentlyDenied) {
      return () => unawaited(_openMicSettings());
    }
    return onTalk;
  }

  /// The way back to a microphone the user turned off: the system page for
  /// Nexus, which is the only place the switch lives.
  Future<void> _openMicSettings() async {
    await DeviceCapabilities.current.openAppSettings();
  }

  /// Why this device cannot talk, and the way to keep going anyway.
  ///
  /// Shown on a device with no recognizer. It names the reason, says what still
  /// works, and offers the one action that is real here: typing.
  Future<void> _explainNoVoice(BuildContext context) async {
    final NexusPalette palette = NexusPalette.of(context);
    await showNexusSheet<void>(
      context: context,
      builder: (BuildContext context, ScrollController controller) =>
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                NexusSpace.page,
                NexusSpace.sm,
                NexusSpace.page,
                NexusSpace.xl,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    'Talk is not on this iPhone yet',
                    style: NexusType.title.copyWith(
                      color: palette.textPrimary,
                    ),
                  ),
                  const SizedBox(height: NexusSpace.sm),
                  Text(
                    'Voice input needs Android today. Everything else works '
                    'here with no model and no network.',
                    style: NexusType.body.copyWith(
                      color: palette.textSecondary,
                    ),
                  ),
                  const SizedBox(height: NexusSpace.lg),
                  FilledButton(
                    key: kNexusTalkTypeInstead,
                    onPressed: () {
                      Navigator.of(context).pop();
                      onOpenChat();
                    },
                    child: const Text('Type instead'),
                  ),
                  // The long answer to "not on iPhone yet": every feature this
                  // device does have, and what each one needs.
                  if (onOpenThisPhone != null)
                    Padding(
                      padding: const EdgeInsets.only(top: NexusSpace.md),
                      child: TextButton(
                        key: kNexusTalkThisPhone,
                        onPressed: () {
                          Navigator.of(context).pop();
                          onOpenThisPhone!.call();
                        },
                        child: const Text('What this iPhone can do'),
                      ),
                    ),
                ],
              ),
            ),
          ),
    );
  }

  /// A file from this device to one paired peer, through the same link the
  /// chat's "Send to…" uses.
  Future<void> _sendFile(BuildContext context) async {
    final MeshService? mesh = this.mesh;
    if (mesh == null) {
      _say(context, 'This build has no mesh, so nothing can be sent.');
      return;
    }
    // The paired list the app keeps, which is the one the chat's send sheet
    // offers: the mesh carries the connection, not the list of who to send to.
    final List<PairedDevice> peers = PairedDevices.instance.devices;
    if (peers.isEmpty) {
      _say(context, 'Nothing is paired yet. Add a device in Devices.');
      return;
    }
    final AttachmentPickers pickers = AttachmentPickers.current;
    final picked = await pickers.pickFile();
    if (picked == null || !context.mounted) return;
    final PairedDevice? device = await showNexusActions<PairedDevice>(
      context: context,
      title: const Text('Send to'),
      actions: (BuildContext popupContext) => <Widget>[
        for (final PairedDevice peer in peers)
          CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(popupContext, peer),
            child: Text(peer.name),
          ),
      ],
    );
    if (device == null || !context.mounted) return;
    final FileSendResult result = await FileLink.instance.send(
      path: picked.path,
      device: device,
    );
    if (!context.mounted) return;
    _say(context, result.message);
  }

  /// What is set to ring, read from the store this device already keeps.
  ///
  /// The phone's notification permission is read before the sheet is drawn: a
  /// list that says "8:00" while the phone will keep quiet is the silent
  /// failure this screen exists to prevent, so the sheet says it instead.
  Future<void> _openReminders(BuildContext context) async {
    final MeshService? mesh = this.mesh;
    if (mesh == null) {
      _say(context, 'This build has no mesh, so there is no reminder store.');
      return;
    }
    final ReminderAlarms alarms = ReminderAlarms();
    final ReminderPermission permission = await alarms.permission();
    if (!context.mounted) return;
    final List<Reminder> pending = <Reminder>[
      for (final String line in mesh.store.agentReminders)
        if (Reminder.fromJsonLine(line) case final Reminder reminder) reminder,
    ]..sort((Reminder a, Reminder b) => a.dueAt.compareTo(b.dueAt));
    final NexusPalette palette = NexusPalette.of(context);
    // The sheet's own context, captured before it opens: after the pop the
    // builder's context is gone, and the form and its confirmation belong to
    // the page underneath, not to a sheet that has closed.
    final BuildContext hostContext = context;
    return showNexusSheet<void>(
      context: context,
      builder: (BuildContext context, ScrollController controller) =>
          ListView(
            controller: controller,
            padding: const EdgeInsets.fromLTRB(
              NexusSpace.page,
              NexusSpace.sm,
              NexusSpace.page,
              NexusSpace.xxl,
            ),
            children: <Widget>[
              // The title only: the way out is the close the sheet chrome
              // draws for every sheet, so no sheet shows two X buttons.
              Text(
                'Reminders',
                style: NexusType.title.copyWith(color: palette.textPrimary),
              ),
              if (!permission.canRing) ...<Widget>[
                Text(
                  permission == ReminderPermission.denied
                      ? 'Notifications are off for Nexus, so a reminder cannot '
                            'ring while Nexus is closed.'
                      : 'Notifications are not on for Nexus yet, so a reminder '
                            'cannot ring while Nexus is closed.',
                  style: NexusType.body.copyWith(color: palette.textSecondary),
                ),
                TextButton(
                  onPressed: () async {
                    await alarms.openNotificationSettings();
                  },
                  child: const Text('Open notification settings'),
                ),
                const SizedBox(height: NexusSpace.md),
              ],
              // The one useful thing this sheet can do: a real form, written
              // into this device's store. The old button handed the user to
              // Chat, which on a fresh install answered "Chat needs a model to
              // answer" — the one job the card promised, refused.
              ...<Widget>[
                FilledButton(
                  key: kNexusAddReminder,
                  onPressed: () async {
                    Navigator.of(context).pop();
                    final Reminder? made = await showReminderFormSheet(
                      hostContext,
                      store: mesh.store,
                      alarms: alarms,
                      permission: permission,
                    );
                    if (made == null || !hostContext.mounted) return;
                    _say(
                      hostContext,
                      'Reminder set for ${reminderTimeLabel(made.dueAt)}.',
                    );
                  },
                  child: const Text('Add a reminder'),
                ),
                const SizedBox(height: NexusSpace.lg),
              ],
              if (pending.isEmpty) ...<Widget>[
                Text(
                  'Nothing is set yet.',
                  style: NexusType.body.copyWith(color: palette.textSecondary),
                ),
                const SizedBox(height: NexusSpace.xxs),
                Text(
                  permission.canRing
                      ? 'A reminder rings at the time you say it, even when '
                            'Nexus is closed.'
                      : 'A reminder rings while Nexus is open, at the time you '
                            'say it.',
                  style: NexusType.caption.copyWith(
                    color: palette.textTertiary,
                  ),
                ),
              ] else
                for (final Reminder reminder in pending)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: NexusSpace.sm,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          reminder.text,
                          style: NexusType.rowTitle.copyWith(
                            color: palette.textPrimary,
                          ),
                        ),
                        const SizedBox(height: NexusSpace.xxs),
                        Text(
                          reminder.fired
                              ? 'Rang already'
                              : _dueLabel(reminder.dueAt),
                          style: NexusType.caption.copyWith(
                            color: palette.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
            ],
          ),
    );
  }

  /// Who this device is paired with, by the name the other device gave.
  ///
  /// The paired list keeps this device as its own first row, so reading the
  /// list straight through said "Paired: My device" about the phone in the
  /// user's hand. A peer is any row that is not this device; with none, the
  /// line says so instead of naming a placeholder.
  static List<PairedDevice> get _peers => <PairedDevice>[
    for (final PairedDevice device in PairedDevices.instance.devices)
      if (!device.isThisDevice) device,
  ];

  static bool get _hasPeer => _peers.isNotEmpty;

  static String _pairedLine() {
    final List<PairedDevice> peers = _peers;
    if (peers.isEmpty) return 'Not paired yet.';
    return 'Paired: ${peers.map((PairedDevice d) => d.name).join(', ')}.';
  }

  /// One frame of this screen, then the viewer — which already knows how to
  /// show a picture and how to send it on.
  Future<void> _captureScreen(BuildContext context) async {
    final ScreenCaptureResult result = await ScreenCapture.capture();
    if (!context.mounted) return;
    if (!result.ok) {
      _say(context, result.message ?? 'No screenshot was taken.');
      return;
    }
    await ImageViewerPage.open(
      context,
      result.path!,
      caption: 'Screenshot',
    );
  }

  /// What is on this device's clipboard, pushed to every paired peer through
  /// the same broadcast the Settings row uses.
  Future<void> _sendClipboard(BuildContext context) async {
    final MeshService? mesh = this.mesh;
    if (mesh == null) {
      _say(context, 'This build has no mesh, so there is nothing to send to.');
      return;
    }
    if (PairedDevices.instance.devices.isEmpty) {
      _say(context, 'Nothing is paired yet. Add a device in Devices.');
      return;
    }
    String text = '';
    try {
      // A clipboard that never answers must not leave the tile spinning: the
      // read is bounded, and a timeout is the same answer as an empty one.
      text =
          (await mesh.clipboard.readText().timeout(
            const Duration(seconds: 2),
          )) ??
          '';
    } on Object {
      text = '';
    }
    if (!context.mounted) return;
    if (text.trim().isEmpty) {
      _say(context, 'The clipboard is empty. Copy something first.');
      return;
    }
    final int sent = await mesh.broadcastClipboard(text);
    if (!context.mounted) return;
    _say(
      context,
      sent == 0
          ? 'No paired device is reachable right now.'
          : 'Sent to $sent ${sent == 1 ? 'device' : 'devices'}.',
    );
  }

  static String _dueLabel(DateTime dueAt) {
    final DateTime now = DateTime.now();
    final Duration left = dueAt.difference(now);
    if (left.isNegative) return 'Overdue';
    if (left.inMinutes < 60) return 'In ${left.inMinutes} min';
    if (left.inHours < 24) return 'In ${left.inHours} h';
    return 'In ${left.inDays} d';
  }

  static void _say(BuildContext context, String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        duration: const Duration(seconds: 3),
      ),
    );
  }
}

/// The page's list: it opens at its title, and a drag always answers.
///
/// The controller is this screen's own, so a scroll position kept anywhere
/// else — a sheet opened over the page, a position left by an earlier visit —
/// cannot leave Home halfway down its own header, which is how the page came
/// back on a phone: the top row of cards was under the status bar and a drag
/// did not bring it down.
class _HomeList extends StatefulWidget {
  const _HomeList({required this.children});

  final List<Widget> children;

  @override
  State<_HomeList> createState() => _HomeListState();
}

class _HomeListState extends State<_HomeList> {
  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    // A position that is not zero on the first frame is not somewhere the user
    // chose to be: the page starts at the top, once, before it can be touched.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients && _scroll.offset != 0) {
        _scroll.jumpTo(0);
      }
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListView(
    controller: _scroll,
    // Always draggable, even on a short list: a page that ignores a drag reads
    // as frozen, and this is the screen the app opens on.
    physics: const BouncingScrollPhysics(
      parent: AlwaysScrollableScrollPhysics(),
    ),
    // The grid is one child of this list, and a lazy list builds a child only
    // when it reaches the viewport's cache. On a first run the start-here card
    // fills the screen, so the grid sat past the default cache and was not
    // built at all — a card the owner cannot reach without a scroll, and a
    // phone test that looked for the first card and found nothing. Building
    // two screens ahead is cheap for ten cards and makes the grid ready.
    // The header, the start-here card and the grid are three children of
    // this list, and the grid is the tall one: at 200 % text the header alone
    // grew past an 800 pt cache and the first card was never built. 2000
    // covers the tallest case on the smallest phone; the grid is ten cards,
    // so building it early is cheap.
    cacheExtent: 2000,
    // The same bottom room `NexusPage` leaves: the bar is translucent and the
    // list scrolls under it, so a fixed 40 pt cut the last row — "Not paired
    // yet." and its Pair a device button — in half on a fresh install.
    padding: EdgeInsets.fromLTRB(
      NexusSpace.page,
      NexusSpace.xl,
      NexusSpace.page,
      NexusSpace.xxxl +
          NexusSpace.xxl +
          NexusSpace.lg +
          MediaQuery.paddingOf(context).bottom,
    ),
    children: widget.children,
  );
}

/// The first run: three things that work with no model, no network and nothing
/// paired, then the optional download, then Skip.
///
/// Every row opens a real screen with the work already started — a reminder in
/// the Chat field, the jobs this device can run, the pairing sheet — because a
/// first run that only explains is a first run the owner closes.
class _FirstRunCard extends StatefulWidget {
  const _FirstRunCard({
    required this.onAddReminder,
    required this.onOpenActions,
    required this.onOpenSettings,
    required this.onOpenChat,
    this.onPair,
  });

  final VoidCallback? onAddReminder;
  final VoidCallback onOpenActions;
  final VoidCallback? onOpenSettings;
  final VoidCallback onOpenChat;
  final VoidCallback? onPair;

  @override
  State<_FirstRunCard> createState() => _FirstRunCardState();
}

class _FirstRunCardState extends State<_FirstRunCard> {
  /// Skip is this session's answer only: the card is drawn on a first run and
  /// never again, so there is nothing to remember past the screen.
  bool _hidden = false;

  /// What the phone said about notifications, or null before it answered.
  ReminderPermission? _permission;

  @override
  void initState() {
    super.initState();
    // The reminder row promises when a reminder rings, so it asks the phone the
    // same question the Reminders sheet asks, and says what that answer means.
    // "It rings even when Nexus is closed" on an iPhone where notifications
    // were never allowed was the same untruth the sheet used to tell, in the
    // other place.
    ReminderAlarms().permission().then((ReminderPermission answer) {
      if (mounted) setState(() => _permission = answer);
    });
  }

  /// The true line for this phone's notification state.
  String get _reminderLine {
    final ReminderPermission? permission = _permission;
    if (permission == null) return 'It rings at the time you say it.';
    if (permission.canRing) {
      return 'It rings at the time you say it, even when Nexus is closed.';
    }
    return 'It rings while Nexus is open, until notifications are on.';
  }

  @override
  Widget build(BuildContext context) {
    if (_hidden) return const SizedBox.shrink();
    final NexusPalette palette = NexusPalette.of(context);
    final VoidCallback? reminder = widget.onAddReminder;
    final VoidCallback? pair = widget.onPair;
    return DecoratedBox(
      key: kNexusFirstRunCard,
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: NexusRadius.card,
        border: Border.all(color: palette.separator, width: 0.5),
      ),
      child: Padding(
        padding: const EdgeInsets.all(NexusSpace.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              'Start here. No download needed.',
              style: NexusType.rowTitle.copyWith(color: palette.textPrimary),
            ),
            const SizedBox(height: NexusSpace.xxs),
            Text(
              'Three things that work right now, with no download.',
              style: NexusType.caption.copyWith(color: palette.textSecondary),
            ),
            const SizedBox(height: NexusSpace.sm),
            _FirstRunRow(
              key: kNexusFirstRunReminder,
              icon: Icons.alarm_outlined,
              title: 'Add a reminder',
              subtitle: _reminderLine,
              onTap: reminder ?? widget.onOpenChat,
            ),
            _FirstRunRow(
              key: kNexusFirstRunActions,
              icon: Icons.bolt_outlined,
              title: 'Run a job this device can do',
              subtitle: 'Alarms, calls, apps — what this phone can really do.',
              onTap: widget.onOpenActions,
            ),
            _FirstRunRow(
              key: kNexusFirstRunPair,
              icon: Icons.devices_outlined,
              title: 'Pair a device',
              subtitle: pair == null
                  ? 'No mesh in this build.'
                  : 'Your PC or your phone, on the same Wi-Fi.',
              onTap: pair,
            ),
            const Divider(height: NexusSpace.xl),
            _FirstRunRow(
              key: kNexusFirstRunModel,
              icon: Icons.auto_awesome_outlined,
              title: 'Download the AI (optional)',
              subtitle: 'Optional. Opens Settings → Brain.',
              onTap: widget.onOpenSettings,
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                key: kNexusFirstRunSkip,
                onPressed: () => setState(() => _hidden = true),
                child: const Text('Skip'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// One example on the first-run card: a title, one line, and a chevron.
class _FirstRunRow extends StatelessWidget {
  const _FirstRunRow({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final NexusPalette palette = NexusPalette.of(context);
    return NexusPressable(
      onTap: onTap,
      enabled: onTap != null,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: NexusSpace.sm),
        child: Row(
          children: <Widget>[
            Icon(icon, size: 20, color: palette.accent),
            const SizedBox(width: NexusSpace.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    title,
                    style: NexusType.rowTitle.copyWith(
                      color: onTap == null
                          ? palette.textTertiary
                          : palette.textPrimary,
                    ),
                  ),
                  const SizedBox(height: NexusSpace.xxs),
                  Text(
                    subtitle,
                    style: NexusType.caption.copyWith(
                      color: palette.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            Icon(
              Icons.chevron_right_rounded,
              size: 20,
              color: palette.textTertiary,
            ),
          ],
        ),
      ),
    );
  }
}

/// What the app has learned, and what it could still learn, from its own log.
///
/// The dream pass is pure Dart over the query log (`lib/core/dream.dart`): no
/// model, no network, nothing leaves the device. This card is the only place
/// the shipped shell shows it, and the pass runs when Home is built or when the
/// owner taps — never on a timer, and never in the background.
///
/// The empty state is a sentence and a button, not an empty box: a card that
/// says nothing is a card the owner learns to ignore.
class _LearnCard extends StatefulWidget {
  const _LearnCard({required this.onOpenChat, this.onTryPhrase});

  /// Where a phrase goes to be tried again: the Chat tab, with the words in
  /// the field so the owner finishes the sentence instead of retyping it.
  final VoidCallback onOpenChat;

  /// The same, when the shell can also fill the field.
  final void Function(String phrase)? onTryPhrase;

  @override
  State<_LearnCard> createState() => _LearnCardState();
}

class _LearnCardState extends State<_LearnCard> {
  /// Null until the log has been read: the card says it is reading rather than
  /// claiming there is nothing to learn.
  List<DreamInsight>? _insights;

  @override
  void initState() {
    super.initState();
    unawaited(_read());
  }

  /// One pass over the log. Cheap, local, and safe to repeat: it parses lines
  /// this device wrote itself and keeps the phrases the interpreter still does
  /// not understand.
  Future<void> _read() async {
    List<DreamInsight> found = const <DreamInsight>[];
    try {
      final List<String> lines = await QueryLog.i.readAll();
      found = const DreamPass().unknownPhrases(lines);
    } on Object catch (error) {
      debugPrint('LEARN: could not read the log ($error)');
    }
    if (!mounted) return;
    setState(() => _insights = found);
  }

  /// The card's one line, in the three states it can honestly be in.
  ///
  /// "Review", not "teach" and not "pass": the card is about phrases this phone
  /// could not do, and the words a person reads have to say that without a word
  /// they would have to learn first.
  String get _line {
    final List<DreamInsight>? insights = _insights;
    if (insights == null) return 'Checking what you asked…';
    if (insights.isEmpty) return 'Nothing to review yet.';
    final int n = insights.length;
    return '$n to review. Tap to see.';
  }

  /// The review itself: the phrases, how often, and the way back to Chat.
  Future<void> _open() async {
    final List<DreamInsight> insights = _insights ?? const <DreamInsight>[];
    final NexusPalette palette = NexusPalette.of(context);
    await showNexusSheet<void>(
      context: context,
      builder: (BuildContext context, ScrollController controller) =>
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                NexusSpace.page,
                NexusSpace.sm,
                NexusSpace.page,
                NexusSpace.xl,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    'Phrases I did not understand',
                    style: NexusType.title.copyWith(
                      color: palette.textPrimary,
                    ),
                  ),
                  const SizedBox(height: NexusSpace.xs),
                  Text(
                    insights.isEmpty
                        ? 'Nothing to review yet.'
                        : 'Phrases I could not do. Say one again in Chat and I '
                              'will try it.',
                    style: NexusType.caption.copyWith(
                      color: palette.textSecondary,
                    ),
                  ),
                  const SizedBox(height: NexusSpace.md),
                  if (insights.isEmpty)
                    FilledButton(
                      key: kNexusLearnStartPass,
                      onPressed: () async {
                        Navigator.of(context).pop();
                        await _read();
                      },
                      child: const Text('Check again'),
                    )
                  else
                    Flexible(
                      child: ListView.builder(
                        controller: controller,
                        shrinkWrap: true,
                        itemCount: insights.length,
                        itemBuilder: (BuildContext context, int index) {
                          final DreamInsight insight = insights[index];
                          return Padding(
                            padding: const EdgeInsets.symmetric(
                              vertical: NexusSpace.xs,
                            ),
                            child: Row(
                              children: <Widget>[
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: <Widget>[
                                      Text(
                                        '"${insight.phrase}"',
                                        style: NexusType.rowTitle.copyWith(
                                          color: palette.textPrimary,
                                        ),
                                      ),
                                      Text(
                                        'asked ${insight.count} '
                                        '${insight.count == 1 ? 'time' : 'times'}',
                                        style: NexusType.caption.copyWith(
                                          color: palette.textTertiary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                TextButton(
                                  key: kNexusLearnTryInChat,
                                  onPressed: () {
                                    Navigator.of(context).pop();
                                    final void Function(String)? tryPhrase =
                                        widget.onTryPhrase;
                                    if (tryPhrase != null) {
                                      tryPhrase(insight.phrase);
                                    } else {
                                      widget.onOpenChat();
                                    }
                                  },
                                  child: const Text('Try in Chat'),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                  const SizedBox(height: NexusSpace.md),
                  Text(
                    'This reads only what this phone kept. No model, no '
                    'network.',
                    style: NexusType.caption.copyWith(
                      color: palette.textTertiary,
                    ),
                  ),
                ],
              ),
            ),
          ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final NexusPalette palette = NexusPalette.of(context);
    // The same chrome as every other card in the grid, to the letter: icon
    // tile at the top, words at the bottom, and the same least height. Learn is
    // the tenth tile, not a card of a different shape under the grid.
    return NexusPressable(
      key: kNexusLearnCard,
      onTap: () => unawaited(_open()),
      tint: palette.accentTint(0.08),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: kNexusCardMinHeight),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: palette.surface,
            borderRadius: NexusRadius.card,
            border: Border.all(color: palette.separator, width: 0.5),
          ),
          child: Padding(
            padding: const EdgeInsets.all(NexusSpace.lg),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: <Widget>[
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: palette.accentTint(0.14),
                    borderRadius: NexusRadius.row,
                  ),
                  child: Icon(
                    Icons.psychology_alt_outlined,
                    size: 20,
                    color: palette.accent,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(top: NexusSpace.md),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        'Learn',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NexusType.rowTitle.copyWith(
                          color: palette.textPrimary,
                        ),
                      ),
                      const SizedBox(height: NexusSpace.xxs),
                      Text(
                        _line,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: NexusType.caption.copyWith(
                          color: palette.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// One job, as data: the tile widget is the same for all of them.
class _JobTile {
  const _JobTile({
    required this.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final Key key;
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
}

class _Tile extends StatelessWidget {
  const _Tile({required this.job});

  final _JobTile job;

  @override
  Widget build(BuildContext context) {
    final NexusPalette palette = NexusPalette.of(context);
    return NexusPressable(
      key: job.key,
      onTap: job.onTap,
      tint: palette.accentTint(0.08),
      // A least height, so a card of one short line is still the card the grid
      // was drawn with. The row's tallest card overrides it where the words
      // need more; nothing here cuts them to fit.
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: kNexusCardMinHeight),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: palette.surface,
            borderRadius: NexusRadius.card,
            border: Border.all(color: palette.separator, width: 0.5),
          ),
          child: Padding(
            padding: const EdgeInsets.all(NexusSpace.lg),
            // No Expanded and no Flexible: every part is laid out at the
            // height it needs, so the subtitle is never handed a share of the
            // room and then squashed. The icon sits at the top and the words
            // at the bottom when the card has space to spare.
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: <Widget>[
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: palette.accentTint(0.14),
                    borderRadius: NexusRadius.row,
                  ),
                  child: Icon(job.icon, size: 20, color: palette.accent),
                ),
                Padding(
                  padding: const EdgeInsets.only(top: NexusSpace.md),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        job.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NexusType.rowTitle.copyWith(
                          color: palette.textPrimary,
                        ),
                      ),
                      const SizedBox(height: NexusSpace.xxs),
                      // Two lines, room for two lines: the line height is the
                      // style's own (1.38 of the size), so the words are laid
                      // out in the height the column already counted. At a
                      // text size where two lines cannot hold them, the second
                      // line ends in an ellipsis — shortened, never cut.
                      Text(
                        job.subtitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: NexusType.caption.copyWith(
                          color: palette.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
