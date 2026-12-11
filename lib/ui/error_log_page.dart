// The error log: what failed on this device lately, newest first, in words the
// owner can act on.
//
// This is a page, not a developer tool. The sentence on each row is what went
// wrong; the technical detail sits behind one tap because it is what he sends
// on, not what he reads first. Every row ends in a way forward — try again,
// open the setting that fixes it, copy the detail — and no row shows a stack
// trace.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../core/failure_log.dart';
import '../core/incognito.dart';
import 'theme.dart';

/// The page itself.
const Key kNexusErrorLogPage = Key('nexus-error-log-page');

/// The list of rows. Every row also has its own key — [nexusErrorLogRowKey] —
/// because two widgets with one key in a list is how a rebuild picks the wrong
/// row.
const Key kNexusErrorLogRow = Key('nexus-error-log-row');

/// The Clear control in the app bar, and the button that confirms it.
const Key kNexusErrorLogClear = Key('nexus-error-log-clear');
const Key kNexusErrorLogClearConfirm = Key('nexus-error-log-clear-confirm');

/// What the page says when there is nothing to show.
const Key kNexusErrorLogEmpty = Key('nexus-error-log-empty');

/// The row that reveals the technical detail, by position (0 is newest).
Key nexusErrorLogRowKey(int index) => Key('nexus-error-log-row-$index');
Key nexusErrorLogDetailKey(int index) => Key('nexus-error-log-detail-$index');
Key nexusErrorLogActionKey(int index) => Key('nexus-error-log-action-$index');
Key nexusErrorLogDetailToggleKey(int index) =>
    Key('nexus-error-log-detail-toggle-$index');

/// The words on the empty screen.
const String kNexusErrorLogEmptyText = 'Nothing has failed on this device yet.';

/// The panel that stands in for the list while incognito is on.
const Key kNexusErrorLogIncognito = Key('nexus-error-log-incognito');

/// What the closed log says. It names the switch, says the entries are still
/// there, and does not pretend they were deleted.
const String kNexusErrorLogIncognitoText =
    'Incognito is on, so this log is closed while it stays on. Nothing new is '
    'written with the words of that chat, and the failures already in the log '
    'are not shown. Turn Incognito off in Settings to read them again — they '
    'were not deleted.';

/// The page.
class ErrorLogPage extends StatefulWidget {
  const ErrorLogPage({
    super.key,
    required this.log,
    this.onRetry,
    this.onOpenSettings,
  });

  final FailureLog log;

  /// What "Try again" does. Null in a build with nothing to retry, and the
  /// button is then not drawn rather than drawn and inert.
  final Future<void> Function(FailureEntry entry)? onRetry;

  /// What "Open Settings" does — the system page where a refused permission is
  /// turned back on. Null when this build cannot open it.
  final Future<void> Function()? onOpenSettings;

  @override
  State<ErrorLogPage> createState() => _ErrorLogPageState();
}

class _ErrorLogPageState extends State<ErrorLogPage> {
  /// Which rows have their detail open. A set rather than one index: comparing
  /// two failures is the reason somebody opens a log.
  final Set<int> _open = <int>{};

  @override
  void initState() {
    super.initState();
    // Reading what the device kept is not a reason to show a spinner: the list
    // is empty for the frame it takes, and fills as soon as the file answers.
    unawaited(widget.log.load());
  }

  Future<void> _copyDetail(FailureEntry entry) async {
    await Clipboard.setData(ClipboardData(text: entry.detail));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(const SnackBar(content: Text('Detail copied.')));
  }

  /// Asks first, and answers no to every way out that is not the button.
  ///
  /// A dialog of its own rather than the shell's `showNexusConfirm`: this page
  /// is imported by the shell, and importing the shell back would make the two
  /// libraries depend on each other for one dialog.
  Future<void> _clear() async {
    // The button is disabled while the log is closed, and this is the same rule
    // in the one place a stale build cannot reach.
    if (widget.log.isEmpty || Incognito.instance.isOn) return;
    final NexusPalette palette = NexusPalette.of(context);
    final bool? yes = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialog) => AlertDialog(
        backgroundColor: palette.surface,
        title: Text(
          'Clear the log?',
          style: NexusType.rowTitle.copyWith(color: palette.textPrimary),
        ),
        content: Text(
          'Every entry goes. This does not change anything that failed — only '
          'the record of it.',
          style: NexusType.body.copyWith(
            color: palette.textSecondary,
            height: 1.4,
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialog).pop(false),
            child: Text(
              'Cancel',
              style: TextStyle(color: palette.textSecondary),
            ),
          ),
          TextButton(
            key: kNexusErrorLogClearConfirm,
            onPressed: () => Navigator.of(dialog).pop(true),
            child: Text(
              'Clear',
              style: TextStyle(
                color: palette.danger,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
    if (yes != true) return;
    widget.log.clear();
  }

  @override
  Widget build(BuildContext context) {
    final NexusPalette palette = NexusPalette.of(context);
    // The page listens to the switch around the whole Scaffold, not only the
    // body: the Clear button is in the app bar, and a Clear that stayed live on
    // a log nobody can read is the one control here that must not lag.
    return ListenableBuilder(
      listenable: Incognito.instance,
      builder: (BuildContext context, Widget? _) => _scaffold(palette),
    );
  }

  Widget _scaffold(NexusPalette palette) {
    return Scaffold(
      backgroundColor: palette.bg,
      appBar: AppBar(
        backgroundColor: palette.bg,
        foregroundColor: palette.textPrimary,
        title: Text(
          'Error log',
          style: NexusType.title.copyWith(color: palette.textPrimary),
        ),
        actions: <Widget>[
          TextButton(
            key: kNexusErrorLogClear,
            // Closed means closed: emptying a log you cannot read is not a
            // choice this screen offers.
            onPressed: widget.log.isEmpty || Incognito.instance.isOn
                ? null
                : _clear,
            child: Text(
              'Clear',
              style: TextStyle(
                color: widget.log.isEmpty ? palette.textTertiary : palette.accent,
              ),
            ),
          ),
        ],
      ),
      body: AnimatedBuilder(
        // The switch can move while this page is open (Settings is one back
        // tap away), so the page watches it as well as the log.
        animation: Listenable.merge(<Listenable>[widget.log, Incognito.instance]),
        builder: (BuildContext context, Widget? _) => _body(palette),
      ),
    );
  }

  Widget _body(NexusPalette palette) {
    // Nothing in the log is readable while the conversation is incognito: the
    // entries written before it are the ones with words in them. They are not
    // deleted, and the panel says so.
    if (Incognito.instance.isOn) {
      return ListView(
        key: kNexusErrorLogPage,
        padding: const EdgeInsets.fromLTRB(
          NexusSpace.page,
          NexusSpace.lg,
          NexusSpace.page,
          NexusSpace.huge,
        ),
        children: <Widget>[
          Container(
            key: kNexusErrorLogIncognito,
            padding: const EdgeInsets.all(NexusSpace.md),
            decoration: BoxDecoration(
              color: palette.surface,
              borderRadius: BorderRadius.circular(NexusRadius.sm),
              border: Border.all(color: palette.separator, width: 1),
            ),
            child: Text(
              kNexusErrorLogIncognitoText,
              style: NexusType.body.copyWith(
                color: palette.textSecondary,
                height: 1.45,
              ),
            ),
          ),
        ],
      );
    }
    final List<FailureEntry> entries = widget.log.entries;
    if (entries.isEmpty) {
      return ListView(
        key: kNexusErrorLogPage,
        padding: const EdgeInsets.fromLTRB(
          NexusSpace.page,
          NexusSpace.lg,
          NexusSpace.page,
          NexusSpace.huge,
        ),
        children: <Widget>[
          Text(
            kNexusErrorLogEmptyText,
            key: kNexusErrorLogEmpty,
            style: NexusType.body.copyWith(color: palette.textSecondary),
          ),
        ],
      );
    }
    return ListView.separated(
      key: kNexusErrorLogPage,
      padding: const EdgeInsets.fromLTRB(
        NexusSpace.page,
        NexusSpace.sm,
        NexusSpace.page,
        NexusSpace.huge,
      ),
      itemCount: entries.length,
      separatorBuilder: (BuildContext context, int index) => Divider(
        color: palette.separator,
        height: 1,
        thickness: 1,
      ),
      itemBuilder: (BuildContext context, int index) =>
          _row(entries[index], index, palette),
    );
  }

  Widget _row(FailureEntry entry, int index, NexusPalette palette) {
    final bool open = _open.contains(index);
    return Padding(
      key: nexusErrorLogRowKey(index),
      padding: const EdgeInsets.symmetric(vertical: NexusSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  entry.tool,
                  style: NexusType.rowTitle.copyWith(
                    color: palette.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: NexusSpace.sm),
              Text(
                errorLogWhen(entry.time),
                style: NexusType.caption1.copyWith(color: palette.textTertiary),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            entry.sentence,
            style: NexusType.body.copyWith(color: palette.textSecondary),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: NexusSpace.md,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              TextButton(
                key: nexusErrorLogDetailToggleKey(index),
                onPressed: () => setState(() {
                  if (open) {
                    _open.remove(index);
                  } else {
                    _open.add(index);
                  }
                }),
                style: TextButton.styleFrom(
                  padding: EdgeInsets.zero,
                  minimumSize: const Size(0, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(
                  open ? 'Hide details' : 'Details',
                  style: TextStyle(color: palette.textTertiary, fontSize: 13),
                ),
              ),
              ..._actionButtons(entry, index, palette),
            ],
          ),
          if (open)
            Container(
              key: nexusErrorLogDetailKey(index),
              width: double.infinity,
              margin: const EdgeInsets.only(top: NexusSpace.sm),
              padding: const EdgeInsets.all(NexusSpace.md),
              decoration: BoxDecoration(
                color: palette.surface,
                borderRadius: BorderRadius.circular(NexusRadius.sm),
                border: Border.all(color: palette.separator, width: 1),
              ),
              child: SelectableText(
                entry.detail.isEmpty ? 'No more detail was recorded.' : entry.detail,
                style: NexusType.caption1.copyWith(
                  color: palette.textSecondary,
                  fontFamily: 'monospace',
                  height: 1.45,
                ),
              ),
            ),
        ],
      ),
    );
  }

  List<Widget> _actionButtons(
    FailureEntry entry,
    int index,
    NexusPalette palette,
  ) {
    Widget button(String label, VoidCallback onPressed) => TextButton(
      key: nexusErrorLogActionKey(index),
      onPressed: onPressed,
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: NexusSpace.sm),
        minimumSize: const Size(0, 32),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      child: Text(
        label,
        style: TextStyle(color: palette.accent, fontSize: 13),
      ),
    );

    // Every row ends in something that helps. When the page was opened without
    // the handler an entry asks for — a build that cannot retry, or cannot open
    // the system page — copying the detail takes its place rather than the row
    // offering nothing.
    final Widget copy = button(
      entry.actionLabel ?? 'Copy detail',
      () => unawaited(_copyDetail(entry)),
    );

    return switch (entry.action) {
      FailureAction.retry =>
        widget.onRetry == null
            ? <Widget>[copy]
            : <Widget>[
                button(
                  entry.actionLabel ?? 'Try again',
                  () => unawaited(widget.onRetry!(entry)),
                ),
              ],
      FailureAction.openSettings =>
        widget.onOpenSettings == null
            ? <Widget>[copy]
            : <Widget>[
                button(
                  entry.actionLabel ?? 'Open Settings',
                  () => unawaited(widget.onOpenSettings!()),
                ),
              ],
      FailureAction.copy => <Widget>[
        button(
          entry.actionLabel ?? 'Copy detail',
          () => unawaited(_copyDetail(entry)),
        ),
      ],
      FailureAction.none => const <Widget>[],
    };
  }
}
