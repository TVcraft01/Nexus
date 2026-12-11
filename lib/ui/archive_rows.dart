// The two rows that take everything off this phone, and put it back.
//
// Settings had no answer to "what do you actually hold about me, and can I take
// it with me". This is that answer: one file, chosen through the system sheet,
// and the same file accepted back on a new install. The rows are here rather
// than on a page of their own because they are about this device's own data,
// which is what Settings is.
//
// The lines under the rows are the promise. "No keys, no tokens and no secrets"
// is not a footnote: the paired list stores each peer's key and pairing code,
// this file stores neither, and after an import a device has to be paired again.
// Saying that on the row is the difference between a backup and a lie.
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../core/archive.dart';
import '../core/chat_log.dart';
import '../core/failure_log.dart';
import '../core/paired_devices.dart';
import '../core/store.dart';
import '../core/tool_switches.dart';
import 'theme.dart';

/// The line that says what is not in the file. Defined in `core/archive.dart`,
/// because the archive writes it into the file itself.
export '../core/archive.dart' show kArchiveNoSecretsLine;

/// The row that writes the archive, and the row that reads one.
const Key kNexusArchiveExportRow = Key('nexus-archive-export-row');
const Key kNexusArchiveImportRow = Key('nexus-archive-import-row');

const String kArchiveExportTitle = 'Export everything';
const String kArchiveImportTitle = 'Import from a file';

/// What the export row promises, above and below [kArchiveNoSecretsLine].
const String kArchiveExportLine =
    'Chat log, error log, learned phrases, switches and device names, in one '
    'file.';

/// What the import row promises.
const String kArchiveImportLine =
    'Takes a Nexus archive onto this phone. Nothing is added twice.';

/// The two rows, as one block Settings can drop into its list.
class ArchiveSection extends StatelessWidget {
  const ArchiveSection({
    super.key,
    required this.store,
    this.chat,
    this.failures,
    this.devices,
  });

  /// The device's own settings: the phrases it learned and the tool switches.
  final NexusStore store;

  /// The three lists an archive carries. Null means the app-wide one, which is
  /// what the real Settings screen always uses; a test states its own.
  final ChatLog? chat;
  final FailureLog? failures;
  final PairedDevices? devices;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _ArchiveRow(
          rowKey: kNexusArchiveExportRow,
          icon: Icons.ios_share_rounded,
          title: kArchiveExportTitle,
          subtitle: '$kArchiveExportLine $kArchiveNoSecretsLine',
          onTap: () => unawaited(_export(context)),
        ),
        _ArchiveRow(
          rowKey: kNexusArchiveImportRow,
          icon: Icons.file_download_outlined,
          title: kArchiveImportTitle,
          subtitle: kArchiveImportLine,
          onTap: () => unawaited(_import(context)),
        ),
      ],
    );
  }

  ChatLog get _chat => chat ?? ChatLog.instance;

  FailureLog get _failures => failures ?? FailureLog.instance;

  PairedDevices get _devices => devices ?? PairedDevices.instance;

  /// One tap, one file. The counts in the notice are the proof that what was
  /// promised on the row is what was written.
  Future<void> _export(BuildContext context) async {
    if (_busy) return;
    _busy = true;
    try {
      await _chat.attach();
      await _failures.load();
      final String contents = NexusArchive.build(
        chat: <String, dynamic>{
          'sessions': <Map<String, Object?>>[
            for (final ChatSession session in _chat.sessions) session.toJson(),
          ],
        },
        failureLog: <String, dynamic>{
          'entries': <Map<String, dynamic>>[
            for (final FailureEntry entry in _failures.entries) entry.toJson(),
          ],
        },
        phrases: store.agentLearned,
        tools: ArchiveMerge.readTools(
          (ToolKind tool) => ToolSwitches.of(store).isOn(tool),
        ),
        devices: <Map<String, String>>[
          for (final PairedDevice device in _devices.devices)
            <String, String>{'name': device.name, 'id': device.id},
        ],
      );
      final String? path = await ArchiveIo.save(kArchiveFileName, contents);
      if (!context.mounted) return;
      if (path == null) {
        _say(context, 'Nothing was saved.');
        return;
      }
      final int lines = _chat.sessions.fold<int>(
        0,
        (int sum, ChatSession session) => sum + session.entries.length,
      );
      // "Messages", not "chat lines": what the person wrote is a message, and
      // the count says what went into the file in the words the chat uses.
      final String said = 'Saved ${_count(lines, 'message')}, '
          '${_count(_failures.entries.length, 'failure')} and '
          '${_count(store.agentLearned.length, 'phrase')}.';
      _say(context, said);
    } finally {
      _busy = false;
    }
  }

  /// Reads a chosen file and merges it, one section at a time. A file that is
  /// not ours is refused before anything is written, so a wrong pick costs a
  /// notice and not half a restore.
  Future<void> _import(BuildContext context) async {
    if (_busy) return;
    _busy = true;
    try {
      final String? raw = await ArchiveIo.open();
      if (!context.mounted) return;
      if (raw == null) {
        _say(context, 'Nothing was imported.');
        return;
      }
      final ArchiveData data;
      try {
        data = ArchiveData.parse(raw);
      } on ArchiveFormatException catch (error) {
        _say(context, error.message);
        return;
      }

      // Conversations: matched by session id and by what was said, so the same
      // file twice adds nothing.
      await _chat.attach();
      final int addedLines = _chat.mergeSessions(data.sessions);

      // Failures: merged by time, tool and sentence, then written back newest
      // first. `record` prepends, so the merged list goes in oldest first.
      final List<FailureEntry> haveFailures = _failures.entries;
      final List<FailureEntry> mergedFailures = ArchiveMerge.failures(
        haveFailures,
        data.failures,
      );
      final int addedFailures = mergedFailures.length - haveFailures.length;
      if (data.failures.isNotEmpty) {
        _failures.clear();
        for (final FailureEntry entry in mergedFailures.reversed) {
          _failures.record(
            tool: entry.tool,
            sentence: entry.sentence,
            detail: entry.detail,
            action: entry.action,
            actionLabel: entry.actionLabel,
            time: entry.time,
          );
        }
      }

      // Phrases: the phone keeps what it already knows.
      final Map<String, String> havePhrases = store.agentLearned;
      final Map<String, String> mergedPhrases = ArchiveMerge.phrases(
        havePhrases,
        data.phrases,
      );
      final int addedPhrases = mergedPhrases.length - havePhrases.length;
      if (addedPhrases > 0) {
        store.agentLearned = mergedPhrases;
        await store.save();
      }

      // Switches: only the ones this phone has never had set.
      final Map<String, bool> current = ArchiveMerge.readTools(
        (ToolKind tool) => ToolSwitches.of(store).isOn(tool),
      );
      final Map<String, bool> apply = ArchiveMerge.toolsToApply(
        current,
        data.tools,
      );
      for (final MapEntry<String, bool> entry in apply.entries) {
        await ToolSwitches.of(store).set(
          ToolKind.values.firstWhere((ToolKind tool) => tool.name == entry.key),
          entry.value,
        );
      }

      if (!context.mounted) return;
      final StringBuffer said = StringBuffer('Imported ');
      said.write(_count(addedLines, 'message'));
      said.write(', ${_count(addedFailures, 'failure')}');
      said.write(' and ${_count(addedPhrases, 'phrase')}');
      said.write('.');
      if (apply.isNotEmpty) {
        said.write(' ${apply.length} switches were set from the file.');
      }
      if (data.devices.isNotEmpty) {
        // The honest half: a name is not a way in, and saying so here is why
        // the archive can be safe to keep.
        said.write(
          ' ${data.devices.length} '
          '${data.devices.length == 1 ? 'device needs' : 'devices need'} '
          'pairing again — the file keeps names, not keys.',
        );
      }
      _say(context, said.toString());
    } finally {
      _busy = false;
    }
  }

  /// One number and its noun: "1 message", "0 failures". A count the reading
  /// eye stumbles over ("1 failures") makes the whole notice read as machine
  /// output, and these notices are the proof of what the file holds.
  static String _count(int n, String noun) =>
      n == 1 ? '1 $noun' : '$n ${noun}s';

  /// One notice at a time: two stacked snack bars hide the first one's counts.
  static void _say(BuildContext context, String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }
}

/// Guards against a second tap landing while the sheet or the write is still
/// running — the file would be written twice and the notice shown twice.
bool _busy = false;

/// One row in the Settings list, in the same shape as the rows around it.
///
/// Local rather than the shell's row widget on purpose: `settings_tab.dart` is
/// part of the shell's library and this file is imported by it, so reaching back
/// into it would make the two libraries depend on each other.
///
/// The numbers below are not stylistic choices: they are the shell's own
/// `NexusRow` values (4/12 row inset, a 40 pt tile, a 12 pt gap, 15 pt title,
/// 3 pt gap, 12.5 pt second line). They were different once — a 38 pt tile, a
/// 17 pt title, 16 pt of page padding inside a list that already had its own
/// gutter — and the two rows sat lower and further right than everything
/// around them. A row in a list is aligned to the list, not to its own taste.
class _ArchiveRow extends StatelessWidget {
  const _ArchiveRow({
    required this.rowKey,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final Key rowKey;
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final NexusPalette palette = NexusPalette.of(context);
    return InkWell(
      key: rowKey,
      onTap: onTap,
      child: Padding(
        // The list already carries its gutter; a row adds 4, like every other
        // row in Settings.
        padding: const EdgeInsets.symmetric(
          horizontal: NexusSpace.xs,
          vertical: NexusSpace.md,
        ),
        child: Row(
          children: <Widget>[
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: palette.surfaceSecondary,
                borderRadius: BorderRadius.circular(NexusRadius.md),
              ),
              child: Icon(icon, size: 20, color: palette.textSecondary),
            ),
            const SizedBox(width: NexusSpace.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    title,
                    style: NexusType.rowTitle.copyWith(
                      fontSize: 15,
                      fontWeight: FontWeight.w500,
                      height: 1.25,
                      letterSpacing: 0,
                      color: palette.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    style: NexusType.caption1.copyWith(
                      fontSize: 12.5,
                      color: palette.textSecondary,
                      height: 1.3,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: NexusSpace.md),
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
