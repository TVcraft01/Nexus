// Jobs, not action ids.
//
// The registry (`capability.dart`) is the owner of *what* Nexus can do, and it
// names things by id — `comm.call`, `media.next`. That is the right vocabulary
// for a dispatcher and the wrong one for a person looking for the thing that
// dials a number. This file is the one translation: a small, explicit map from
// an id to the job somebody was trying to do, and the list of verified actions
// under each job for a platform.
//
// Only verified entries are offered (a capability with no canonical example has
// never been proved to parse), and only jobs that name a real thing: open,
// send, call or text, media, timers. An id in no job is not a gap — it is an
// action whose home is the chat, where a sentence can carry the detail it
// needs.
import 'agent_contract.dart';
import 'capability.dart';
import 'command_interpreter.dart';

/// What a person is trying to do, in their words.
enum ActionJob {
  open('Open something'),
  send('Send something'),
  call('Call or text'),
  media('Media'),
  timers('Timers and alarms');

  const ActionJob(this.label);

  /// The heading the actions page prints. A heading, not a category name: the
  /// words are what somebody would say, not what the registry calls it.
  final String label;
}

/// The job an action belongs to, or null when it belongs to none of them.
///
/// Explicit rather than derived from the id's prefix: `app.open` and
/// `calendar.read` share the word "open" in no useful way, and a prefix rule
/// would put "open the calendar" next to "open deezer" while missing the
/// navigation that opens a map.
ActionJob? jobOf(String id) => switch (id) {
  AgentActions.appOpen ||
  AgentActions.openUrl ||
  AgentActions.navOpen ||
  AgentActions.musicPlay ||
  AgentActions.alarmShow ||
  AgentActions.mediaPlay => ActionJob.open,
  AgentActions.callPlace ||
  AgentActions.messageSend ||
  AgentActions.emailSend => ActionJob.call,
  AgentActions.fileFetch || AgentActions.clipboardWrite => ActionJob.send,
  AgentActions.mediaPause ||
  AgentActions.mediaNext ||
  AgentActions.mediaPrev ||
  AgentActions.mediaShuffle ||
  AgentActions.mediaRepeat ||
  AgentActions.musicSearch => ActionJob.media,
  AgentActions.timerSet ||
  AgentActions.alarmSet ||
  AgentActions.reminderSet => ActionJob.timers,
  _ => null,
};

/// One action as it is offered: the id, the sentence a person would say, and
/// the job it serves.
class JobAction {
  const JobAction({
    required this.id,
    required this.sentence,
    required this.job,
  });

  final String id;

  /// The registry's canonical example — the phrase the catalogue already
  /// proved parses back to [id].
  final String sentence;

  /// The job it serves, or null when it serves none of [ActionJob]'s — an
  /// action the actions page does not list, still offered by the picker when
  /// the owner builds a button of his own.
  final ActionJob? job;
}

/// Every verified action this platform can run, in registry order.
///
/// "Verified" means the registry has a canonical example for it; "can run"
/// means the platform is in the capability's own set. An action that runs on a
/// phone and not on this desktop is left out rather than drawn and refused.
List<JobAction> verifiedActions({required String platform}) {
  final List<JobAction> out = <JobAction>[];
  for (final Capability capability in kCapabilities) {
    final String? example = capability.example;
    if (example == null) continue;
    if (!capability.platforms.contains(platform)) continue;
    out.add(
      JobAction(
        id: capability.id,
        sentence: example,
        job: jobOf(capability.id),
      ),
    );
  }
  return out;
}

/// The same list, grouped and ordered, for the actions page.
///
/// A job with nothing in it is not returned: an empty heading is an offer with
/// no action behind it.
List<(ActionJob, List<JobAction>)> actionsByJob({required String platform}) {
  final List<JobAction> all = verifiedActions(platform: platform)
      .where((JobAction action) => jobOf(action.id) != null)
      .toList();
  final List<(ActionJob, List<JobAction>)> groups =
      <(ActionJob, List<JobAction>)>[];
  for (final ActionJob job in ActionJob.values) {
    final List<JobAction> inJob =
        all.where((JobAction action) => action.job == job).toList();
    if (inJob.isEmpty) continue;
    groups.add((job, inJob));
  }
  return groups;
}

/// The request an action's own sentence turns into, or null when the sentence
/// does not parse.
///
/// No model is involved anywhere on this path: the interpreter is the same
/// deterministic parser the chat runs typed input through before it reaches a
/// model, and every sentence offered here has already been proved to parse (see
/// `test/capability_test.dart`).
AgentRequest? requestForSentence(String sentence, {String requestId = 'action'}) {
  final InterpretResult result = const CommandInterpreter().interpret(sentence);
  final ParsedCommand? command = result.command;
  if (result.outcome != InterpretOutcome.matched || command == null) return null;
  return AgentRequest(
    requestId: requestId,
    target: command.target.isEmpty ? 'local' : command.target,
    action: command.action,
    arguments: command.arguments,
  );
}
