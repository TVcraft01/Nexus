// Per-device permissions: what one paired device may do on another.
//
// Nexus's rule is that every device says yes before Nexus stays or acts on it.
// Pairing is a connection, not consent: a newly paired device starts with no
// permissions at all, and nothing runs on the serving side until its owner
// grants the one permission that action needs. The same catalogue is shown on
// both devices — the serving device grants it with switches, and the paired
// device sees what it was granted.
//
// This file owns the words and the mapping from an action to its permission. It
// has no sockets and no widgets, so every rule here can be unit-tested.
library;

import 'agent_contract.dart';

/// One thing the owner of a device can let a paired device do on it.
enum NexusPermission {
  /// Open apps, flashlight, timers, calls, media — or the PC's controls.
  /// The label follows the platform of the device that grants it.
  controlActions,

  /// Take screenshots and read what is on the screen.
  readScreen,

  /// Browse, fetch and manage files in the shared folders.
  readFiles,

  /// Let the paired device ask this device's Nexus to answer questions.
  answerHere,

  /// Let paired devices send questions to this device's AI model.
  shareAiModel,

  /// Let paired devices see and update the conversations marked for sync.
  /// Local-only and incognito chats are never part of it.
  syncChats,

  /// Let a paired device use this device as the last stage of a split model
  /// in the Model split lab. Never implied by [shareAiModel]: normal chat
  /// does not use the lab, and this permission does not open the chat brain.
  runSplitModels,
}

/// How the owner answered a permission request.
enum PermissionAnswer { allowed, notNow }

bool _isPhone(String platform) => platform == 'android' || platform == 'ios';
bool _isDesktop(String platform) =>
    platform == 'linux' || platform == 'windows' || platform == 'macos';

extension NexusPermissionInfo on NexusPermission {
  /// The stable name that travels over the mesh and is stored on disk.
  String get wireName => name;

  /// The short name a person reads on a switch.
  ///
  /// [platform] is the device that would grant the permission, because "control
  /// phone actions" and "control the PC" are the same permission asked about
  /// different machines.
  String labelFor(String platform) => switch (this) {
    NexusPermission.controlActions when _isPhone(platform) =>
      'Control phone actions',
    NexusPermission.controlActions when _isDesktop(platform) =>
      'Control the PC',
    NexusPermission.controlActions => 'Control this device',
    NexusPermission.readScreen => 'Read the screen',
    NexusPermission.readFiles => 'Read files',
    NexusPermission.answerHere => 'Let Nexus answer here',
    NexusPermission.shareAiModel => "Share this device's AI model",
    NexusPermission.syncChats => 'Sync chats',
    NexusPermission.runSplitModels => 'Help run split AI models',
  };

  /// What granting it will allow, in plain words.
  String descriptionFor(String platform) => switch (this) {
    NexusPermission.controlActions when _isPhone(platform) =>
      'Open apps, use the flashlight, set timers and alarms, make calls, '
          'play music, and change volume or brightness.',
    NexusPermission.controlActions when _isDesktop(platform) =>
      'Open apps, play or pause media, change the volume, lock the screen, '
          'and take screenshots.',
    NexusPermission.controlActions =>
      'Run actions like opening apps, setting timers, and changing device '
          'settings.',
    NexusPermission.readScreen =>
      'Take screenshots and read what is on this device’s screen.',
    NexusPermission.readFiles =>
      'Browse, fetch, and manage files in this device’s shared folders.',
    NexusPermission.answerHere =>
      'Let this device’s Nexus answer questions from a paired device, like '
          'searches, weather, notes and look-ups.',
    NexusPermission.shareAiModel =>
      'Let paired devices send questions to this device’s AI model and get '
          'the answer back.',
    NexusPermission.syncChats =>
      'See and update your normal chats on this device. Chats marked “Keep '
          'this chat on this device only” and incognito chats are never shared.',
    NexusPermission.runSplitModels =>
      'Let a paired device use this device as the last stage of a split '
          'model in the Model split lab. Normal chat never uses it.',
  };

  /// The verb phrase used in a sentence: "Allow Kit to control phone actions
  /// on this device?" and in the not-allowed message.
  String phraseFor(String platform) => switch (this) {
    NexusPermission.controlActions when _isPhone(platform) =>
      'control phone actions on this device',
    NexusPermission.controlActions when _isDesktop(platform) =>
      'control the PC',
    NexusPermission.controlActions => 'control this device',
    NexusPermission.readScreen => 'read the screen on this device',
    NexusPermission.readFiles => 'read files on this device',
    NexusPermission.answerHere => 'ask this device’s Nexus to answer questions',
    NexusPermission.shareAiModel => 'share its AI model with this device',
    NexusPermission.syncChats => 'sync chats with this device',
    NexusPermission.runSplitModels => 'help run split AI models on this device',
  };
}

/// Reads a permission name back, or null for a value this build does not know.
///
/// Null is the safe answer: an unknown name is never treated as granted, and a
/// stored list with an unreadable entry simply omits that entry.
NexusPermission? permissionFromWire(Object? raw) {
  if (raw is! String) return null;
  for (final NexusPermission permission in NexusPermission.values) {
    if (permission.name == raw) return permission;
  }
  return null;
}

/// The permission an incoming action needs on the device that serves it.
///
/// A screenshot asks to read the screen, a file fetch asks to read files, and
/// device-changing actions ask to control the device. Everything informational
/// — searches, weather, notes, look-ups — is Nexus answering here.
NexusPermission permissionForAction(String action) {
  switch (action) {
    case AgentActions.screenshot:
      return NexusPermission.readScreen;
    case AgentActions.fileFetch:
      return NexusPermission.readFiles;
    case AgentActions.appOpen:
    case AgentActions.musicFolderOpen:
    case AgentActions.audioFileOpen:
    case AgentActions.appClose:
    case AgentActions.volumeSet:
    case AgentActions.brightnessSet:
    case AgentActions.flashlightToggle:
    case AgentActions.airplaneModeSet:
    case AgentActions.wifiToggle:
    case AgentActions.bluetoothToggle:
    case AgentActions.lockScreen:
    case AgentActions.deviceRestart:
    case AgentActions.callPlace:
    case AgentActions.messageSend:
    case AgentActions.emailSend:
    case AgentActions.mediaPlay:
    case AgentActions.musicPlay:
    case AgentActions.mediaPause:
    case AgentActions.mediaNext:
    case AgentActions.mediaPrev:
    case AgentActions.mediaShuffle:
    case AgentActions.mediaRepeat:
    case AgentActions.alarmSet:
    case AgentActions.alarmDismiss:
    case AgentActions.alarmShow:
    case AgentActions.timerSet:
    case AgentActions.timerCancel:
    case AgentActions.reminderSet:
    case AgentActions.navOpen:
    case AgentActions.openUrl:
    case AgentActions.calendarAdd:
    case AgentActions.darkModeSet:
      return NexusPermission.controlActions;
    default:
      return NexusPermission.answerHere;
  }
}

/// The opening words of every "not allowed yet" answer. Pinned because the
/// sender's screen looks for it to offer a direct Ask button, and because the
/// message is a product promise: a missing permission is a question, not a
/// broken feature.
const String kNexusNotAllowedYet = 'Not allowed yet';

/// The sentence a serving device answers with when the permission is off.
///
/// It says what is missing, names the device that must agree, and offers the
/// way to ask. The sending device shows it to the user and, when the permission
/// id travels with it, offers an Ask button that sends the request.
String notAllowedYetMessage({
  required String ownerName,
  required String platform,
  required NexusPermission permission,
}) =>
    '$kNexusNotAllowedYet — $ownerName has not allowed Nexus to '
    '${permission.phraseFor(platform)}. Ask $ownerName in Settings → '
    'Permissions, then try again.';
