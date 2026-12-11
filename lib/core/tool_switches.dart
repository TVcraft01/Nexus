// The six tools a person can switch off, in one place.
//
// Each switch is a fact about this device, stored with the rest of its settings
// and read by the code that does the work — not a preference the UI keeps to
// itself. A switch that only hides a button is a lie: the clipboard would still
// leave the phone, the reminder would still ring, the job would still run. So
// every entry here names the store flag that the *worker* checks, and the
// screens read the same flag to say what is off.
//
// Pairing is one switch over two flags on purpose: turning pairing off also
// stops this device announcing itself, because a device that cannot pair has
// nothing to gain from being visible.
import 'store.dart';

/// One tool, by the name the screens use.
enum ToolKind { clipboard, files, reminders, actions, screenCapture, pairing }

/// What one switch says, and how it is read and written.
class ToolSwitch {
  const ToolSwitch({
    required this.tool,
    required this.title,
    required this.onLine,
    required this.offLine,
    required this.read,
    required this.write,
  });

  final ToolKind tool;

  /// The row's title: the tool's own name, not a category.
  final String title;

  /// What the switch means in the state it is in, in one sentence. Shown under
  /// the switch, because a switch whose consequence is not on screen is a
  /// switch nobody can judge. Two sentences, not one: a row that said "Off: no
  /// reminder rings" under a switch that was on told the owner the opposite of
  /// what he could see.
  final String onLine;
  final String offLine;

  /// The line for the switch's current value.
  String line(bool on) => on ? onLine : offLine;

  final bool Function(NexusStore store) read;
  final void Function(NexusStore store, bool value) write;
}

/// The switches, read and written through the store the app already keeps.
class ToolSwitches {
  const ToolSwitches(this.store);

  final NexusStore store;

  static ToolSwitches of(NexusStore store) => ToolSwitches(store);

  bool isOn(ToolKind tool) => infoFor(tool).read(store);

  /// Writes one switch and saves. The save is awaited by the caller's gesture
  /// handler, so a switch that is on screen is on disk.
  Future<void> set(ToolKind tool, bool value) async {
    infoFor(tool).write(store, value);
    await store.save();
  }

  static ToolSwitch infoFor(ToolKind tool) =>
      all().firstWhere((ToolSwitch entry) => entry.tool == tool);

  static List<ToolSwitch> all() => <ToolSwitch>[
    ToolSwitch(
      tool: ToolKind.clipboard,
      title: 'Clipboard sharing',
      onLine: 'On. What you copy can reach your paired devices.',
      offLine: 'Off. Nothing you copy leaves this phone.',
      read: (NexusStore s) => s.clipboardSync,
      write: (NexusStore s, bool v) => s.clipboardSync = v,
    ),
    ToolSwitch(
      tool: ToolKind.files,
      title: 'File sharing',
      onLine: 'On. Paired devices can browse this phone’s files.',
      offLine: 'Off. Paired devices cannot browse this phone’s files.',
      read: (NexusStore s) => s.fileShare,
      write: (NexusStore s, bool v) => s.fileShare = v,
    ),
    ToolSwitch(
      tool: ToolKind.reminders,
      title: 'Reminders',
      onLine: 'On. A reminder rings at the time you set.',
      offLine: 'Off. No reminder rings, and the phone’s alarms are cleared.',
      read: (NexusStore s) => s.reminders,
      write: (NexusStore s, bool v) => s.reminders = v,
    ),
    ToolSwitch(
      tool: ToolKind.actions,
      title: 'Jobs and actions',
      onLine: 'On. A job can run here, from Home or from a paired device.',
      offLine: 'Off. No job runs here, from Home or from a paired device.',
      read: (NexusStore s) => s.actions,
      write: (NexusStore s, bool v) => s.actions = v,
    ),
    ToolSwitch(
      tool: ToolKind.screenCapture,
      title: 'Screen capture',
      onLine: 'On. Nexus may record this screen when you ask.',
      offLine: 'Off. Nexus never asks to record this screen.',
      read: (NexusStore s) => s.screenCapture,
      write: (NexusStore s, bool v) => s.screenCapture = v,
    ),
    ToolSwitch(
      tool: ToolKind.pairing,
      title: 'Pairing and discovery',
      onLine: 'On. This phone is visible, and a new device can pair.',
      offLine: 'Off. This phone is not visible, and nothing new can pair.',
      read: (NexusStore s) => s.pairingEnabled,
      write: (NexusStore s, bool v) {
        s.pairingEnabled = v;
        // A device that cannot pair has nothing to gain from being seen.
        s.broadcastDiscovery = v;
      },
    ),
  ];
}
