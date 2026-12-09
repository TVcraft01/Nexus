// The phone's side of "control my PC": ask, wait, and say what the PC said.
//
// Two rules shape this file.
//
//   1. The answer on screen is the PC's own sentence. A request that did not
//      reach the PC never shows success: [send] returning null (not delivered,
//      or the peer closed the channel) and a timeout both answer in plain words
//      that nothing was run.
//   2. The phone sends three keyed arguments and nothing else. There is no field
//      here that carries a command line — the id of a command saved on the PC is
//      the only way to run one.
import 'dart:async';

import 'agent_contract.dart';
import 'pc_control.dart';
import 'pc_gateway.dart' show PcActions;

/// Sends one request to the paired PC and resolves with its typed answer, or
/// null when it could not be delivered.
typedef PcSender = Future<AgentDispatchResult?> Function(AgentRequest request);

/// The seconds a person waits before being told the PC did not answer.
const int kPcRemoteTimeoutSeconds = 15;

/// What the phone says when the PC answered a listing with something this build
/// cannot read. Half a list is worse than none: a picker that silently drops
/// commands looks like a PC that has none.
const String kPcUnreadableList =
    'The PC answered, but Nexus could not read the list it sent. Update Nexus '
    'on both devices.';

/// What the phone says when the PC never answered.
String kPcNoAnswer(String pcName) =>
    'The PC did not answer within $kPcRemoteTimeoutSeconds seconds, so nothing '
    'was run. Check that Nexus is open on $pcName and try again.';

/// A paired PC, as the phone reaches it.
class PcRemote {
  PcRemote({
    required this.pcName,
    required this.send,
    this.timeout = const Duration(seconds: kPcRemoteTimeoutSeconds),
  });

  final String pcName;
  final PcSender send;
  final Duration timeout;

  Future<PcOutcome> openPath(String path) =>
      _ask(PcActions.openPath, <String, dynamic>{'path': path});

  Future<PcOutcome> focusWindow(String title) =>
      _ask(PcActions.focusWindow, <String, dynamic>{'title': title});

  Future<PcOutcome> runSaved(String id) =>
      _ask(PcActions.runSaved, <String, dynamic>{'id': id});

  /// Asks the PC what it shares. Read-only: nothing on the PC changes.
  Future<PcOutcome> listShared() => _ask(PcActions.listShared, const {});

  /// Asks the PC to list one level of a shared folder. Read-only.
  Future<PcOutcome> browse(String path) =>
      _ask(PcActions.browseFolder, <String, dynamic>{'path': path});

  Future<PcOutcome> _ask(String action, Map<String, dynamic> arguments) async {
    final AgentRequest request = AgentRequest(
      requestId: 'pc-${DateTime.now().microsecondsSinceEpoch}',
      target: 'peer',
      action: action,
      arguments: arguments,
    );
    AgentDispatchResult? result;
    try {
      result = await send(request).timeout(timeout);
    } on TimeoutException {
      return PcOutcome.refused(kPcNoAnswer(pcName));
    } catch (error) {
      // A dead channel is not a refusal by the PC, and it is not a success
      // either: the honest answer is that nothing came back.
      return PcOutcome.refused(
        '$pcName could not be reached, so nothing was run ($error).',
      );
    }
    if (result == null) {
      return PcOutcome.refused(
        '$pcName did not confirm the request, so nothing was run.',
      );
    }
    final String words = result.message.trim();
    if (result.status == AgentResultStatus.succeeded) {
      return PcOutcome.ok(
        words.isEmpty ? 'Done on $pcName.' : words,
        data: result.data,
      );
    }
    return PcOutcome.refused(
      words.isEmpty ? '$pcName refused that request.' : words,
    );
  }
}
