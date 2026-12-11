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
      _say(
        context,
        'Saved $lines chat lines, ${_failures.entries.length} failures and '
        '${store.agentLearned.length} phrases.',
      );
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
      final StringBuffer said = StringBuffer('Imported $addedLines chat');
      said.write(addedLines == 1 ? ' line' : ' lines');
      said.write(
        ', $addedFailures '
        '${addedFailures == 1 ? 'failure' : 'failures'} and $addedPhrases '
        '${addedPhrases == 1 ? 'phrase' : 'phrases'}',
      );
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
        padding: const EdgeInsets.symmetric(
          horizontal: NexusSpace.page,
          vertical: NexusSpace.md,
        ),
        child: Row(
          children: <Widget>[
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: palette.surfaceSecondary,
                borderRadius: BorderRadius.circular(NexusRadius.sm),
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
                      color: palette.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: NexusType.caption1.copyWith(
                      color: palette.textSecondary,
                      height: 1.35,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: NexusSpace.sm),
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
