import 'device_permissions.dart';

/// The six tick boxes a person answers right after pairing: what the new
/// device may do here. A separate layer from the older [NexusPermission]
/// catalogue, which is kept unchanged for existing devices and tests.
enum PairScope { chat, files, screen, pcActions, memoryRoutines, modelFiles }

extension PairScopeInfo on PairScope {
  String get wire => name;

  String get label {
    switch (this) {
      case PairScope.chat:
        return 'Send and read chat';
      case PairScope.files:
        return 'Send and receive files';
      case PairScope.screen:
        return 'Read PC screen and OCR actions';
      case PairScope.pcActions:
        return 'Run PC actions';
      case PairScope.memoryRoutines:
        return 'Share memory and routines';
      case PairScope.modelFiles:
        return 'Push model files';
    }
  }

  String get description {
    switch (this) {
      case PairScope.chat:
        return 'Let this device read and sync your chats';
      case PairScope.files:
        return 'Let this device browse, pull and push files';
      case PairScope.screen:
        return 'Let this device see the screen and OCR actions';
      case PairScope.pcActions:
        return 'Let this device click, type and run actions';
      case PairScope.memoryRoutines:
        return 'Let this device share facts, reminders and routines';
      case PairScope.modelFiles:
        return 'Let this device share and push AI model files';
    }
  }

  String labelFor(String platform) => label;
  String descriptionFor(String platform) => description;

  NexusPermission get permission {
    switch (this) {
      case PairScope.chat:
        return NexusPermission.syncChats;
      case PairScope.files:
        return NexusPermission.readFiles;
      case PairScope.screen:
        return NexusPermission.readScreen;
      case PairScope.pcActions:
        return NexusPermission.controlActions;
      case PairScope.memoryRoutines:
        return NexusPermission.answerHere;
      case PairScope.modelFiles:
        return NexusPermission.shareAiModel;
    }
  }

  /// A refusal sentence in plain words, saying which tick box is off and
  /// where the owner can change it.
  String get refusalMessage =>
      'Not allowed: "$label" is not ticked for this device. The owner can '
      'change this in Devices on the device that owns this one.';
}

PairScope? pairScopeForWire(Object? raw) {
  if (raw is! String) return null;
  for (final PairScope scope in PairScope.values) {
    if (scope.wire == raw) return scope;
  }
  return null;
}

/// Strict parser for a scope list on the wire or in storage. Returns null if
/// the field is missing, not a list, has a non-string/unknown/duplicate entry.
List<PairScope>? parsePairScopesStrict(Object? raw) {
  if (raw is! List) return null;
  final Set<PairScope> out = <PairScope>{};
  for (final Object? item in raw) {
    final PairScope? scope = pairScopeForWire(item);
    if (scope == null) return null;
    if (!out.add(scope)) return null;
  }
  return PairScope.values.where(out.contains).toList();
}

PairScope? pairScopeForPermission(NexusPermission permission) {
  for (final PairScope scope in PairScope.values) {
    if (scope.permission == permission) return scope;
  }
  return null;
}

/// Maps an action name, permission wire name or message type to the tick box
/// that must be on for it.
PairScope? pairScopeForAction(String action) {
  final String a = action.trim();
  switch (a) {
    case 'chat':
    case 'chat.read':
    case 'chat.send':
    case 'chat.sync':
    case 'syncChats':
      return PairScope.chat;
    case 'file.list':
    case 'file.get':
    case 'file.push':
    case 'file.delete':
    case 'file.operation':
    case 'files':
    case 'readFiles':
      return PairScope.files;
    case 'screen':
    case 'screen.read':
    case 'ocr':
    case 'readScreen':
      return PairScope.screen;
    case 'pc':
    case 'pc.action':
    case 'agent.action':
    case 'controlActions':
      return PairScope.pcActions;
    case 'memory':
    case 'memory.sync':
    case 'routine':
    case 'agent.fact':
    case 'agent.reminder':
    case 'agent.routine':
    case 'agent.learned':
    case 'agent.default':
    case 'agent.profile':
    case 'answerHere':
    case 'memoryRoutines':
      return PairScope.memoryRoutines;
    case 'model':
    case 'model.push':
    case 'modelFiles':
    case 'shareAiModel':
    case 'runSplitModels':
    case 'brain.ask':
      return PairScope.modelFiles;
  }
  final NexusPermission? p = permissionFromWire(a);
  return p == null ? null : pairScopeForPermission(p);
}
