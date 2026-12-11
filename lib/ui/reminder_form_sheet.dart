// A reminder form that needs no model, no network and no chat.
//
// "Add a reminder" used to put "Remind me to " in the Chat field, which on a
// fresh install answered "Chat needs a model to answer." The one job the card
// promised was the one job it could not do. This sheet is that job: a title, a
// time, and Save, written straight into the store the Reminders sheet already
// reads, and handed to the phone's own scheduler so it rings with Nexus closed.
import 'dart:convert';

import 'package:flutter/cupertino.dart' show CupertinoTextField;
import 'package:flutter/material.dart';

import '../core/reminder_alarms.dart'
    show ReminderAlarms, ReminderPermission;
import '../core/reminders.dart' show Reminder;
import '../core/store.dart' show NexusStore;
import 'components/nexus_ui.dart' show showNexusSheet;
import 'theme.dart';

/// The title field in the reminder form.
const Key kNexusReminderTitle = Key('nexus-reminder-title');

/// The row that opens the time picker.
const Key kNexusReminderTime = Key('nexus-reminder-time');

/// The button that saves the reminder.
const Key kNexusReminderSave = Key('nexus-reminder-save');

/// Opens the reminder form and answers the reminder it set, or null.
///
/// [store] is the same store the Chat and the Reminders sheet read, so a
/// reminder made here appears there at once and survives a restart. [alarms]
/// and [permission] are passed in so the sheet says the true thing about when
/// it will ring, instead of promising a notification the phone will keep quiet.
Future<Reminder?> showReminderFormSheet(
  BuildContext context, {
  required NexusStore store,
  ReminderAlarms? alarms,
  ReminderPermission? permission,
  DateTime? now,
}) {
  return showNexusSheet<Reminder>(
    context: context,
    builder: (BuildContext context, ScrollController controller) =>
        _ReminderForm(
          store: store,
          alarms: alarms,
          permission: permission,
          now: now,
        ),
  );
}

/// Reads every reminder the store holds, spent ones included, oldest first.
List<Reminder> remindersFromStore(NexusStore store) {
  final List<Reminder> found = <Reminder>[
    for (final String line in store.agentReminders)
      if (Reminder.fromJsonLine(line) case final Reminder reminder) reminder,
  ]..sort((Reminder a, Reminder b) => a.dueAt.compareTo(b.dueAt));
  return found;
}

/// Writes one reminder into [store] and asks the phone to ring it.
///
/// One writer for both the form and the timer in Chat: a second place that
/// wrote its own JSON would be a second way for the list and the phone's
/// alarms to disagree about what is set.
Future<Reminder> saveReminder(
  NexusStore store,
  String text,
  DateTime dueAt, {
  ReminderAlarms? alarms,
}) async {
  final Reminder reminder = Reminder(
    id: 'r-${DateTime.now().microsecondsSinceEpoch}',
    text: text,
    dueAt: dueAt,
  );
  final List<String> lines = <String>[
    for (final String line in store.agentReminders)
      if (Reminder.fromJsonLine(line) != null) line,
    jsonEncode(reminder.toJson()),
  ];
  store.agentReminders = lines;
  await store.save();
  final List<Reminder> pending = <Reminder>[
    for (final Reminder item in remindersFromStore(store))
      if (!item.fired) item,
  ];
  await (alarms ?? ReminderAlarms()).sync(pending);
  return reminder;
}

/// "17:30" for a due time, in the phone's own clock.
String reminderTimeLabel(DateTime dueAt) {
  final String hour = dueAt.hour.toString().padLeft(2, '0');
  final String minute = dueAt.minute.toString().padLeft(2, '0');
  return '$hour:$minute';
}

class _ReminderForm extends StatefulWidget {
  const _ReminderForm({
    required this.store,
    this.alarms,
    this.permission,
    this.now,
  });

  final NexusStore store;
  final ReminderAlarms? alarms;
  final ReminderPermission? permission;
  final DateTime? now;

  @override
  State<_ReminderForm> createState() => _ReminderFormState();
}

class _ReminderFormState extends State<_ReminderForm> {
  final TextEditingController _title = TextEditingController();
  late TimeOfDay _time;
  String? _error;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final DateTime now = widget.now ?? DateTime.now();
    // Five minutes from now, not a fixed hour: the shortest useful reminder is
    // the one the user is about to want, and a picker that opens at 09:00 when
    // it is 21:00 is a form that starts by being wrong.
    final DateTime soon = now.add(const Duration(minutes: 5));
    _time = TimeOfDay(hour: soon.hour, minute: soon.minute);
  }

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  /// The due time: today at [time], or tomorrow when that moment has passed.
  DateTime _due() {
    final DateTime now = widget.now ?? DateTime.now();
    DateTime due = DateTime(
      now.year,
      now.month,
      now.day,
      _time.hour,
      _time.minute,
    );
    if (!due.isAfter(now)) due = due.add(const Duration(days: 1));
    return due;
  }

  Future<void> _pickTime() async {
    final TimeOfDay? picked = await showTimePicker(
      context: context,
      initialTime: _time,
    );
    if (picked != null && mounted) setState(() => _time = picked);
  }

  Future<void> _save() async {
    final String text = _title.text.trim();
    if (text.isEmpty) {
      setState(() => _error = 'Write what I should remind you about.');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final Reminder made;
    try {
      made = await saveReminder(
        widget.store,
        text,
        _due(),
        alarms: widget.alarms,
      );
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = 'The reminder could not be saved ($error).';
      });
      return;
    }
    if (!mounted) return;
    Navigator.of(context).pop(made);
  }

  @override
  Widget build(BuildContext context) {
    final NexusPalette palette = NexusPalette.of(context);
    final bool canRing =
        (widget.permission ?? ReminderPermission.unknown).canRing;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(
          NexusSpace.page,
          NexusSpace.sm,
          NexusSpace.page,
          NexusSpace.xl,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              'Add a reminder',
              style: NexusType.title.copyWith(color: palette.textPrimary),
            ),
            const SizedBox(height: NexusSpace.xxs),
            Text(
              'No model needed. It rings on this phone.',
              style: NexusType.caption.copyWith(color: palette.textSecondary),
            ),
            const SizedBox(height: NexusSpace.lg),
            CupertinoTextField(
              key: kNexusReminderTitle,
              controller: _title,
              autofocus: true,
              placeholder: 'What should I remind you about?',
              style: NexusType.body.copyWith(color: palette.textPrimary),
              decoration: const BoxDecoration(
                color: Color(0xFFFFFFFF),
                borderRadius: BorderRadius.all(Radius.circular(10)),
              ),
              padding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 12,
              ),
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _save(),
            ),
            const SizedBox(height: NexusSpace.md),
            Material(
              color: palette.surface,
              borderRadius: NexusRadius.row,
              child: InkWell(
                key: kNexusReminderTime,
                borderRadius: NexusRadius.row,
                onTap: _pickTime,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: NexusSpace.md,
                    vertical: NexusSpace.md,
                  ),
                  child: Row(
                    children: <Widget>[
                      Icon(
                        Icons.schedule_rounded,
                        size: 20,
                        color: palette.accent,
                      ),
                      const SizedBox(width: NexusSpace.sm),
                      Expanded(
                        child: Text(
                          'Time',
                          style: NexusType.rowTitle.copyWith(
                            color: palette.textPrimary,
                          ),
                        ),
                      ),
                      Text(
                        _time.format(context),
                        style: NexusType.rowTitle.copyWith(
                          color: palette.accent,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (_error != null) ...<Widget>[
              const SizedBox(height: NexusSpace.sm),
              Text(
                _error!,
                style: NexusType.caption.copyWith(
                  color: palette.textSecondary,
                ),
              ),
            ],
            const SizedBox(height: NexusSpace.sm),
            Text(
              canRing
                  ? 'It rings at the time you say it, even when Nexus is '
                        'closed.'
                  : 'It rings while Nexus is open, until notifications are on '
                        'for Nexus.',
              style: NexusType.caption.copyWith(color: palette.textTertiary),
            ),
            const SizedBox(height: NexusSpace.lg),
            FilledButton(
              key: kNexusReminderSave,
              onPressed: _saving ? null : _save,
              child: Text(_saving ? 'Saving…' : 'Set reminder'),
            ),
          ],
        ),
      ),
    );
  }
}
