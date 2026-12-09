// The PC's side of "control my PC from the phone".
//
// One place decides whether a request that arrived over the mesh may run here.
// It maps the wire request onto [PcControl] — the rules about shell text, shared
// folders, open windows and saved commands live there — and adds the one rule
// that is about the owner rather than the platform: a saved command runs without
// a prompt only after he has said yes to it once, on this machine.
//
// Nothing here answers the peer. The shell does that, through the same
// non-optional reply every peer request has (see `IncomingAgentAction`), so this
// stays a decision and not a transport.
import 'agent_contract.dart';
import 'pc_control.dart';

/// The PC-control action ids the mesh already carries; this is what the PC does
/// with them. Two of the five only read.
abstract final class PcActions {
  static const String openPath = AgentActions.pcOpenPath;
  static const String focusWindow = AgentActions.pcFocusWindow;
  static const String runSaved = AgentActions.pcRunSaved;
  static const String listShared = AgentActions.pcList;
  static const String browseFolder = AgentActions.pcBrowse;

  static const Set<String> all = <String>{
    openPath,
    focusWindow,
    runSaved,
    listShared,
    browseFolder,
  };

  static PcVerb? verbOf(String action) => switch (action) {
    openPath => PcVerb.openPath,
    focusWindow => PcVerb.focusWindow,
    runSaved => PcVerb.runSavedCommand,
    listShared => PcVerb.listShared,
    browseFolder => PcVerb.browseFolder,
    _ => null,
  };
}

/// What a phone is told while the PC's owner is being asked.
String pcConfirmText(PcSavedCommand command) =>
    'Run "${command.name}" on the PC? The phone asked for it.';

/// The PC's decision on one request.
class PcGateway {
  PcGateway({
    required this.control,
    required Set<String> approved,
    void Function(String id)? remember,
  }) : _approved = <String>{...approved},
       _remember = remember;

  final PcControl control;

  /// Commands the owner has already said yes to.
  final Set<String> _approved;

  /// Called with the id when the owner says yes, so the yes outlives the ask.
  final void Function(String id)? _remember;

  static bool handles(String action) => PcActions.all.contains(action);

  /// The request as the wire described it, with any shell text marked.
  ///
  /// Only the three named keys are ever read. Anything else a caller puts in
  /// `arguments` is not looked at, and a `command`/`script`/`shell` key is
  /// carried through as [PcRequest.carriedText] so it is refused rather than
  /// ignored — a refusal is something the sender can read and act on.
  PcRequest? requestFor(AgentRequest request) {
    final PcVerb? verb = PcActions.verbOf(request.action);
    if (verb == null) return null;
    final Map<String, dynamic> args = request.arguments;
    return PcRequest(
      verb: verb,
      id: args['id']?.toString() ?? '',
      path: args['path']?.toString() ?? '',
      title: args['title']?.toString() ?? '',
      carriedText:
          args.containsKey('command') ||
          args.containsKey('script') ||
          args.containsKey('shell'),
    );
  }

  /// Runs the request, refuses it, or asks the owner first.
  ///
  /// The two read-only verbs never ask: nothing can happen because of them, and
  /// a prompt for "show me your folders" would train the owner to tap yes
  /// without reading.
  Future<PcOutcome> handle(AgentRequest request) async {
    final PcRequest? pcRequest = requestFor(request);
    if (pcRequest == null) {
      return const PcOutcome.refused('That is not a request this PC answers.');
    }
    final String? refusal = control.refuse(pcRequest);
    if (refusal != null) return PcOutcome.refused(refusal);
    if (pcRequest.verb == PcVerb.runSavedCommand) {
      final PcSavedCommand? command = _command(pcRequest.id);
      if (command == null) {
        return const PcOutcome.refused(
          'That command is not saved on this PC, so it cannot run here.',
        );
      }
      if (!_approved.contains(command.id)) {
        return PcOutcome.needsConfirm(pcConfirmText(command));
      }
    }
    return control.run(pcRequest);
  }

  /// The owner said yes: remember it, and run the request he said yes to.
  Future<PcOutcome> confirmed(AgentRequest request) async {
    final PcRequest? pcRequest = requestFor(request);
    if (pcRequest == null || pcRequest.verb != PcVerb.runSavedCommand) {
      return const PcOutcome.refused('There is nothing to confirm.');
    }
    final PcSavedCommand? command = _command(pcRequest.id);
    if (command == null) {
      return const PcOutcome.refused(
        'That command is not saved on this PC, so it cannot run here.',
      );
    }
    _approved.add(command.id);
    _remember?.call(command.id);
    return control.run(pcRequest);
  }

  PcSavedCommand? _command(String id) {
    for (final PcSavedCommand command in control.commands) {
      if (command.id == id) return command;
    }
    return null;
  }
}
