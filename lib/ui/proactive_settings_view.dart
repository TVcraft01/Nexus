part of '../main_ui.dart';

/// Keys for the three proactive help controls on Settings.
const Key kNexusProactiveHelpSection = Key('nexus-proactive-help-section');
const Key kNexusProactiveHelpToggle = Key('nexus-proactive-help-toggle');
const Key kNexusQuietHoursRow = Key('nexus-quiet-hours-row');
const Key kNexusHelpLogRow = Key('nexus-help-log-row');
const Key kNexusProactiveHelpUnpaired = Key('nexus-proactive-help-unpaired');
const Key kNexusQuietHoursStart = Key('nexus-quiet-hours-start');
const Key kNexusQuietHoursEnd = Key('nexus-quiet-hours-end');
const Key kNexusQuietHoursSheet = Key('nexus-quiet-hours-sheet');
const Key kNexusHelpLogPage = Key('nexus-help-log-page');

/// Reads and changes the proactive help state owned by the paired PC.
///
/// Unpaired, it holds no values and reports [isPaired] false so the rows say
/// so in one plain line and stay off. Paired, it polls the PC while it has a
/// listener, so a change made on the PC appears here without a manual refresh.
class ProactiveHelpController extends ChangeNotifier {
  MeshService? _mesh;
  ProactiveSnapshot? _snapshot;
  String? _error;
  String? _actionError;
  bool _loading = false;
  bool _saving = false;
  bool _inFlight = false;
  bool _disposed = false;
  String? _lastPairedId;
  Timer? _poll;

  ProactiveSnapshot? get snapshot => _snapshot;
  bool get isPaired => _mesh?.pairedPc != null;
  bool get loading => _loading;
  bool get saving => _saving;
  String? get error => _error;
  String? get actionError => _actionError;
  bool get canControl =>
      isPaired && _snapshot != null && _error == null && !_saving;

  void bind(MeshService? mesh) {
    if (identical(_mesh, mesh)) return;
    _mesh?.removeListener(_onMeshChanged);
    _mesh = mesh;
    mesh?.addListener(_onMeshChanged);
    _lastPairedId = mesh?.pairedPc?.id;
    _syncTimer();
    if (_lastPairedId == null) {
      _snapshot = null;
      _error = null;
      _loading = false;
    } else {
      unawaited(refresh());
    }
    notifyListeners();
  }

  void _onMeshChanged() {
    if (_disposed) return;
    final String? id = _mesh?.pairedPc?.id;
    if (id != _lastPairedId) {
      _lastPairedId = id;
      _snapshot = null;
      _error = null;
      _actionError = null;
      _inFlight = false;
      _loading = id != null;
      _syncTimer();
      if (id != null) unawaited(refresh());
      notifyListeners();
      return;
    }
    notifyListeners();
  }

  void _syncTimer() {
    if (isPaired) {
      _poll ??= Timer.periodic(const Duration(seconds: 2), (_) {
        unawaited(refresh());
      });
    } else {
      _poll?.cancel();
      _poll = null;
    }
  }

  /// Re-reads the state and log from the PC. Safe to call often: one request
  /// is in flight at a time, and a save is never overlapped by a read.
  Future<void> refresh() async {
    final MeshService? mesh = _mesh;
    if (_disposed || mesh == null) return;
    if (mesh.pairedPc == null) {
      final bool changed = _snapshot != null || _error != null || _loading;
      _snapshot = null;
      _error = null;
      _loading = false;
      if (changed) notifyListeners();
      return;
    }
    if (_inFlight || _saving) return;
    _inFlight = true;
    if (_snapshot == null) {
      _loading = true;
      notifyListeners();
    }
    final ProactiveHelpReply reply = await mesh.requestProactiveState();
    _inFlight = false;
    if (_disposed) return;
    _loading = false;
    if (reply.state != null) _snapshot = reply.state;
    if (reply.error == 'timeout') {
      _error = 'timeout';
    } else if (reply.error != null) {
      _error = 'rejected';
    } else {
      _error = null;
    }
    notifyListeners();
  }

  Future<bool> setEnabled(bool value) async {
    final MeshService? mesh = _mesh;
    if (_disposed || mesh == null || !canControl) return false;
    _saving = true;
    _actionError = null;
    notifyListeners();
    final ProactiveHelpReply reply = await mesh.setProactiveState(
      enabled: value,
    );
    _saving = false;
    if (_disposed) return false;
    if (reply.state != null) _snapshot = reply.state;
    if (reply.error == 'timeout') {
      _error = 'timeout';
    } else if (reply.ok) {
      _error = null;
      _actionError = null;
    } else if (reply.error != null) {
      _error = null;
      _actionError = reply.error;
    }
    notifyListeners();
    return reply.ok;
  }

  Future<bool> setQuietHours({int? start, int? end}) async {
    final MeshService? mesh = _mesh;
    final ProactiveSnapshot? current = _snapshot;
    if (_disposed || mesh == null || current == null || !canControl) {
      return false;
    }
    final int nextStart = start ?? current.quietStart;
    final int nextEnd = end ?? current.quietEnd;
    if (nextStart < 0 || nextStart > 23 || nextEnd < 0 || nextEnd > 23) {
      _actionError = 'invalid';
      notifyListeners();
      return false;
    }
    if (nextStart == nextEnd) {
      _actionError = 'same_time';
      notifyListeners();
      return false;
    }
    _saving = true;
    _actionError = null;
    notifyListeners();
    final ProactiveHelpReply reply = await mesh.setProactiveState(
      quietStart: start,
      quietEnd: end,
    );
    _saving = false;
    if (_disposed) return false;
    if (reply.state != null) _snapshot = reply.state;
    if (reply.error == 'timeout') {
      _error = 'timeout';
    } else if (reply.ok) {
      _error = null;
      _actionError = null;
    } else if (reply.error != null) {
      _error = null;
      _actionError = reply.error;
    }
    notifyListeners();
    return reply.ok;
  }

  /// Puts proactive help back to its safe defaults: off, quiet 23:00 to 08:00.
  Future<bool> resetToDefaults() async {
    final MeshService? mesh = _mesh;
    if (_disposed || mesh == null || !canControl) return false;
    _saving = true;
    _actionError = null;
    notifyListeners();
    final ProactiveHelpReply reply = await mesh.resetProactiveDefaults();
    _saving = false;
    if (_disposed) return false;
    if (reply.state != null) _snapshot = reply.state;
    if (reply.error == 'timeout') {
      _error = 'timeout';
    } else if (reply.ok) {
      _error = null;
      _actionError = null;
    } else if (reply.error != null) {
      _error = null;
      _actionError = reply.error;
    }
    notifyListeners();
    return reply.ok;
  }

  void clearActionError() {
    if (_actionError == null) return;
    _actionError = null;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _poll?.cancel();
    _poll = null;
    _mesh?.removeListener(_onMeshChanged);
    super.dispose();
  }
}

String _twoDigitHour(int hour) => hour.clamp(0, 23).toString().padLeft(2, '0');

String _quietRangeText(BuildContext context, int start, int end) =>
    '${_twoDigitHour(start)}:00 ${context.tr('to')} '
    '${_twoDigitHour(end)}:00';

/// The three rows under Settings, in the same order and words as the PC.
class ProactiveHelpRows extends StatelessWidget {
  const ProactiveHelpRows({
    super.key,
    required this.controller,
    required this.mesh,
  });

  final ProactiveHelpController controller;
  final MeshService? mesh;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable?>[controller, mesh]),
      builder: (BuildContext context, Widget? _) {
        final ProactiveHelpController c = controller;
        final bool paired = c.isPaired;
        final ProactiveSnapshot? snapshot = c.snapshot;
        final bool loading = paired && c.loading && snapshot == null;
        final bool unreachable = paired && c.error == 'timeout';
        final bool canControl = c.canControl;
        final String unpairedChange = context.tr(
          'Not paired with your PC — pair to change this.',
        );
        final String unpairedSee = context.tr(
          'Not paired with your PC — pair to see this.',
        );
        final String reading = context.tr('Reading from your PC…');
        final String noAnswer = context.tr('Your PC is not answering right now.');

        String subtitleFor(String pairedLine) {
          if (!paired) return unpairedChange;
          if (loading) return reading;
          if (unreachable) return noAnswer;
          return pairedLine;
        }

        final String proactiveLine = snapshot == null
            ? ''
            : (snapshot.enabled
                  ? context.tr(
                      'On — offers one short line when you ask a question out '
                      'loud or a command fails twice. It waits for your yes.',
                    )
                  : context.tr('Off — Nexus never offers help on its own.'));
        final String quietLine = snapshot == null
            ? ''
            : '${_quietRangeText(context, snapshot.quietStart, snapshot.quietEnd)} — '
                  '${context.tr('no offers in this time')}';
        final bool showProactiveValue = snapshot != null && !unreachable;

        return Column(
          key: kNexusProactiveHelpSection,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            NexusSectionLabel(context.tr('Proactive help')),
            NexusRow(
              key: kNexusProactiveHelpToggle,
              title: context.tr('Proactive help'),
              subtitle: !paired
                  ? unpairedChange
                  : loading
                  ? reading
                  : unreachable
                  ? noAnswer
                  : proactiveLine,
              leading: const NexusIconTile(Icons.record_voice_over_outlined),
              trailing: c.saving && paired
                  ? const SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Switch(
                      value: showProactiveValue && snapshot.enabled,
                      onChanged: canControl
                          ? (bool value) => unawaited(_toggle(context, value))
                          : null,
                    ),
              // Unpaired or unreachable, there is no switch to flip and the
              // row must not pretend otherwise.
              onTap: canControl ? () => unawaited(_toggle(context, !snapshot!.enabled)) : null,
            ),
            NexusRow(
              key: kNexusQuietHoursRow,
              title: context.tr('Quiet hours'),
              subtitle: subtitleFor(quietLine),
              leading: const NexusIconTile(Icons.bedtime_outlined),
              trailing: canControl ? const NexusChevron() : null,
              onTap: canControl
                  ? () => unawaited(showQuietHoursSheet(context, controller))
                  : null,
            ),
            NexusRow(
              key: kNexusHelpLogRow,
              title: context.tr('Help log'),
              subtitle: !paired
                  ? unpairedSee
                  : loading
                  ? reading
                  : unreachable
                  ? noAnswer
                  : context.tr('See why Nexus spoke'),
              leading: const NexusIconTile(Icons.receipt_long_outlined),
              trailing: canControl
                  ? const NexusChevron()
                  : null,
              onTap: canControl
                  ? () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => ProactiveHelpLogPage(
                          controller: controller,
                        ),
                      ),
                    )
                  : null,
            ),
          ],
        );
      },
    );
  }

  Future<void> _toggle(BuildContext context, bool value) async {
    final bool ok = await controller.setEnabled(value);
    if (ok || !context.mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(context.tr('Could not save on your PC.')),
          duration: const Duration(seconds: 3),
        ),
      );
  }
}

/// Taps the start or end time, chooses a whole hour from 00:00 to 23:00, and
/// saves at once. The other endpoint's hour is disabled so the two can never
/// be the same; the PC checks the same rule again.
Future<void> showQuietHoursSheet(
  BuildContext context,
  ProactiveHelpController controller,
) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: context.ui.surface,
    isScrollControlled: true,
    useSafeArea: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (BuildContext sheetContext) =>
        _QuietHoursSheet(controller: controller),
  );
}

class _QuietHoursSheet extends StatelessWidget {
  const _QuietHoursSheet({required this.controller});

  final ProactiveHelpController controller;

  Future<void> _pickHour(
    BuildContext context, {
    required bool start,
  }) async {
    final ProactiveSnapshot? current = controller.snapshot;
    if (current == null || !controller.canControl) return;
    final int currentHour = start ? current.quietStart : current.quietEnd;
    final int otherHour = start ? current.quietEnd : current.quietStart;
    final int? picked = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: context.ui.surface,
      isScrollControlled: true,
      useSafeArea: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (BuildContext pickerContext) => _HourPickerSheet(
        title: start
            ? context.tr('Start time')
            : context.tr('End time'),
        selectedHour: currentHour,
        disabledHour: otherHour,
      ),
    );
    if (picked == null || !context.mounted) return;
    if (start) {
      await controller.setQuietHours(start: picked);
    } else {
      await controller.setQuietHours(end: picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable?>[
        controller,
        if (controller._mesh != null) controller._mesh,
      ]),
      builder: (BuildContext context, Widget? _) {
        final ProactiveSnapshot? snapshot = controller.snapshot;
        final bool paired = controller.isPaired;
        final bool canControl = controller.canControl;
        final String? actionError = controller.actionError;
        final String errorText = actionError == 'same_time'
            ? context.tr('Start and end must be different.')
            : actionError != null
            ? context.tr('Could not save on your PC.')
            : '';
        return SafeArea(
          key: kNexusQuietHoursSheet,
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              20,
              16,
              20,
              20 + MediaQuery.paddingOf(context).bottom,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          context.tr('Quiet hours'),
                          style: NexusType.rowTitle(c),
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: context.tr('Close'),
                      onPressed: () => Navigator.of(context).pop(),
                      icon: Icon(Icons.close_rounded, color: c.textMuted),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  context.tr(
                    'No proactive offers in this time. Local time on this PC.',
                  ),
                  style: NexusType.rowMeta(c).copyWith(height: 1.4),
                ),
                const SizedBox(height: 16),
                if (!paired)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      context.tr('Not paired with your PC — pair to change this.'),
                      style: NexusType.rowMeta(c),
                    ),
                  )
                else if (snapshot == null)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      controller.error == 'timeout'
                          ? context.tr('Your PC is not answering right now.')
                          : context.tr('Reading from your PC…'),
                      style: NexusType.rowMeta(c),
                    ),
                  )
                else ...<Widget>[
                  _QuietTimeRow(
                    key: kNexusQuietHoursStart,
                    label: context.tr('Start'),
                    hour: snapshot.quietStart,
                    enabled: canControl,
                    onTap: () => unawaited(_pickHour(context, start: true)),
                  ),
                  const SizedBox(height: 10),
                  _QuietTimeRow(
                    key: kNexusQuietHoursEnd,
                    label: context.tr('End'),
                    hour: snapshot.quietEnd,
                    enabled: canControl,
                    onTap: () => unawaited(_pickHour(context, start: false)),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    '${context.tr('Quiet hours now')}: '
                    '${_quietRangeText(context, snapshot.quietStart, snapshot.quietEnd)}',
                    style: NexusType.rowMeta(c),
                  ),
                ],
                if (controller.saving) ...<Widget>[
                  const SizedBox(height: 10),
                  Text(
                    context.tr('Saving…'),
                    style: NexusType.rowMeta(c),
                  ),
                ],
                if (errorText.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 10),
                  Text(
                    errorText,
                    style: NexusType.rowMeta(c).copyWith(color: c.danger),
                  ),
                ],
                const SizedBox(height: 12),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _QuietTimeRow extends StatelessWidget {
  const _QuietTimeRow({
    super.key,
    required this.label,
    required this.hour,
    required this.enabled,
    required this.onTap,
  });

  final String label;
  final int hour;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    return Row(
      children: <Widget>[
        Expanded(
          child: Text(label, style: NexusType.rowTitle(c)),
        ),
        const SizedBox(width: 12),
        ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 104, minHeight: 48),
          child: OutlinedButton(
            onPressed: enabled ? onTap : null,
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(104, 48),
              padding: const EdgeInsets.symmetric(horizontal: 16),
            ),
            child: Text(
              '${_twoDigitHour(hour)}:00',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: enabled ? c.textStrong : c.textMuted,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _HourPickerSheet extends StatelessWidget {
  const _HourPickerSheet({
    required this.title,
    required this.selectedHour,
    required this.disabledHour,
  });

  final String title;
  final int selectedHour;
  final int disabledHour;

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.72,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 8, 4),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(title, style: NexusType.rowTitle(c)),
                        const SizedBox(height: 3),
                        Text(
                          context.tr('24-hour time'),
                          style: NexusType.rowMeta(c),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: context.tr('Close'),
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(Icons.close_rounded, color: c.textMuted),
                  ),
                ],
              ),
            ),
            Flexible(
              child: GridView.builder(
                key: const ValueKey<String>('nexus-quiet-hour-grid'),
                padding: EdgeInsets.fromLTRB(
                  16,
                  8,
                  16,
                  16 + MediaQuery.paddingOf(context).bottom,
                ),
                itemCount: 24,
                gridDelegate:
                    const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 4,
                      mainAxisSpacing: 8,
                      crossAxisSpacing: 8,
                      mainAxisExtent: 48,
                    ),
                itemBuilder: (BuildContext context, int index) {
                  final bool disabled = index == disabledHour;
                  final bool selected = index == selectedHour;
                  return TextButton(
                    key: ValueKey<String>('nexus-quiet-hour-$index'),
                    onPressed: disabled
                        ? null
                        : () => Navigator.of(context).pop(index),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      padding: EdgeInsets.zero,
                      backgroundColor: selected
                          ? c.accent.withValues(alpha: 0.16)
                          : disabled
                          ? c.raised.withValues(alpha: 0.35)
                          : c.raised,
                      shape: RoundedRectangleBorder(
                        borderRadius: const BorderRadius.all(NexusLayout.tile),
                        side: BorderSide(
                          color: selected ? c.accent : c.hairline,
                        ),
                      ),
                    ),
                    child: Text(
                      '${_twoDigitHour(index)}:00',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: disabled
                            ? c.textMuted.withValues(alpha: 0.55)
                            : selected
                            ? c.accent
                            : c.textStrong,
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _proactiveEventLabel(BuildContext context, String event) {
  return switch (event) {
    'offer' => context.tr('Offer'),
    'yes' => context.tr('Yes'),
    'no' => context.tr('No'),
    'skip' => context.tr('Skipped'),
    _ => event.isEmpty ? '—' : event,
  };
}

String _proactiveReasonLabel(BuildContext context, String reason) {
  return switch (reason) {
    'loud_question' => context.tr('Loud question'),
    'command_failed_twice' => context.tr('Command failed twice'),
    'quiet_hours' => context.tr('Quiet hours'),
    'cooldown' => context.tr('Cooldown'),
    'hourly_limit' => context.tr('Hourly limit'),
    'guest_voice' => context.tr('Guest voice'),
    'no_voiceprint' => context.tr('No saved voiceprint'),
    'voiceprint_unavailable' => context.tr('Voiceprint unavailable'),
    'disabled' => context.tr('Proactive help turned off'),
    'declined' => context.tr('Declined'),
    'stop' => context.tr('Stop'),
    'never mind' => context.tr('Never mind'),
    'clear yes' => context.tr('Clear yes'),
    _ => reason.isEmpty ? '—' : reason,
  };
}

/// The phone's Help log: the same entries the PC keeps, in the same order.
class ProactiveHelpLogPage extends StatefulWidget {
  const ProactiveHelpLogPage({super.key, required this.controller});

  final ProactiveHelpController controller;

  @override
  State<ProactiveHelpLogPage> createState() => _ProactiveHelpLogPageState();
}

class _ProactiveHelpLogPageState extends State<ProactiveHelpLogPage> {
  @override
  void initState() {
    super.initState();
    unawaited(widget.controller.refresh());
  }

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    final ProactiveHelpController controller = widget.controller;
    return Scaffold(
      key: kNexusHelpLogPage,
      backgroundColor: c.background,
      appBar: AppBar(
        title: Text(context.tr('Proactive help log')),
      ),
      body: ListenableBuilder(
        listenable: Listenable.merge(<Listenable?>[
          controller,
          if (controller._mesh != null) controller._mesh,
        ]),
        builder: (BuildContext context, Widget? _) {
          final ProactiveSnapshot? snapshot = controller.snapshot;
          final bool paired = controller.isPaired;
          final bool loading = paired && controller.loading && snapshot == null;
          final bool unreachable = paired && controller.error == 'timeout';
          final List<ProactiveLogEntry> entries =
              snapshot?.entries ?? const <ProactiveLogEntry>[];
          return ListView(
            padding: EdgeInsets.fromLTRB(
              20,
              12,
              20,
              28 + MediaQuery.paddingOf(context).bottom,
            ),
            children: <Widget>[
              Text(
                context.tr(
                  'Each offer, yes and no is saved with its reason.',
                ),
                style: NexusType.rowMeta(c).copyWith(height: 1.4),
              ),
              const SizedBox(height: 16),
              if (!paired)
                Text(
                  context.tr('Not paired with your PC — pair to see this.'),
                  style: NexusType.rowMeta(c),
                )
              else if (loading)
                Text(
                  context.tr('Reading from your PC…'),
                  style: NexusType.rowMeta(c),
                )
              else if (unreachable)
                Text(
                  context.tr('Your PC is not answering right now.'),
                  style: NexusType.rowMeta(c),
                )
              else if (entries.isEmpty)
                Text(
                  context.tr('No proactive help events yet.'),
                  style: NexusType.rowMeta(c),
                )
              else
                for (int i = 0; i < entries.length; i++) ...<Widget>[
                  _ProactiveLogCard(entry: entries[i]),
                  if (i < entries.length - 1) const SizedBox(height: 10),
                ],
            ],
          );
        },
      ),
    );
  }
}

class _ProactiveLogCard extends StatelessWidget {
  const _ProactiveLogCard({required this.entry});

  final ProactiveLogEntry entry;

  @override
  Widget build(BuildContext context) {
    final c = context.ui;
    final String eventLabel = _proactiveEventLabel(context, entry.event);
    final String reasonLabel = _proactiveReasonLabel(context, entry.reason);
    String happened = eventLabel;
    if (entry.detail.trim().isNotEmpty) {
      happened = '$happened — ${entry.detail.trim()}';
    }
    if (entry.said.trim().isNotEmpty) {
      happened = '$happened — “${entry.said.trim()}”';
    }
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: const BorderRadius.all(NexusLayout.card),
        border: Border.all(color: c.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '${context.tr('Time')}: ${entry.at}',
            style: NexusType.rowMeta(c).copyWith(
              fontWeight: FontWeight.w600,
              color: c.textStrong,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '${context.tr('What happened')}: $happened',
            style: NexusType.rowMeta(c).copyWith(height: 1.4),
          ),
          const SizedBox(height: 6),
          Text(
            '${context.tr('Reason')}: $reasonLabel',
            style: NexusType.rowMeta(c).copyWith(height: 1.4),
          ),
        ],
      ),
    );
  }
}
