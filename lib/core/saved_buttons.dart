// Owner-made buttons: a phrase he wrote, and the action it stands for.
//
// The rule this file exists to keep: the phrase is a *label*, never a command
// sent to a model. What is saved is the registry action the owner picked and
// the arguments the registry's canonical example carried — parsed once, on the
// day he saved it, by the same deterministic interpreter the chat uses. Tapping
// the button later builds that stored request again; no sentence is re-read and
// nothing is generated, so a button cannot change meaning between two taps, and
// a button cannot become a way to send free text anywhere.
//
// It is stored in the app's own settings store (`NexusStore`), beside the
// reminders it resembles, and not in a new database.
import 'dart:convert';

import 'agent_contract.dart';
import 'command_interpreter.dart';
import 'store.dart';

/// One saved button.
class SavedButton {
  const SavedButton({
    required this.id,
    required this.phrase,
    required this.action,
    this.arguments = const <String, dynamic>{},
  });

  /// Stable identity, so rename and delete act on the same row after a reload.
  final String id;

  /// The owner's own words. Shown to him and to nobody else.
  final String phrase;

  /// One of [AgentActions]' ids, chosen from the registry.
  final String action;

  /// The fixed arguments the action was saved with.
  final Map<String, dynamic> arguments;

  /// The request a tap runs. Built from what was saved, never from what was
  /// typed: this is the whole safety of a button.
  AgentRequest request() => AgentRequest(
    requestId: 'button-$id',
    target: 'local',
    action: action,
    arguments: arguments,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'phrase': phrase,
    'action': action,
    'arguments': arguments,
  };

  /// Reads one stored button, or null when the entry is unreadable. A half
  /// written entry is skipped rather than trusted: a button that cannot say
  /// which action it runs must not be drawn.
  static SavedButton? fromJson(Object? json) {
    if (json is! Map) return null;
    final Object? id = json['id'];
    final Object? phrase = json['phrase'];
    final Object? action = json['action'];
    if (id is! String || phrase is! String || action is! String) return null;
    if (id.isEmpty || action.isEmpty) return null;
    final Object? arguments = json['arguments'];
    return SavedButton(
      id: id,
      phrase: phrase,
      action: action,
      arguments: arguments is Map
          ? Map<String, dynamic>.from(arguments)
          : const <String, dynamic>{},
    );
  }
}

/// The stored list, and the one function that makes a new button.
abstract final class SavedButtons {
  /// Reads every button the owner saved, skipping entries that cannot be read.
  static List<SavedButton> read(NexusStore? store) {
    if (store == null) return const <SavedButton>[];
    final List<SavedButton> out = <SavedButton>[];
    for (final String raw in store.savedButtons) {
      try {
        final SavedButton? button = SavedButton.fromJson(jsonDecode(raw));
        if (button != null) out.add(button);
      } catch (_) {
        // Unreadable entry: not a button anyone can tap.
      }
    }
    return out;
  }

  /// Writes the whole list back. One writer for this key: every change goes
  /// through here, so two screens cannot disagree about what is saved.
  static void write(NexusStore? store, List<SavedButton> buttons) {
    if (store == null) return;
    store.savedButtons = <String>[
      for (final SavedButton button in buttons) jsonEncode(button.toJson()),
    ];
    store.save();
  }

  /// A new button for [phrase] running [actionId], with the arguments that
  /// action's own canonical example carries — a button for "call mom" keeps
  /// the number it was saved with, not the words someone typed later.
  static SavedButton? create({
    required String id,
    required String phrase,
    required String actionId,
    String? example,
  }) {
    final String label = phrase.trim();
    if (label.isEmpty) return null;
    final String sentence = (example ?? '').trim();
    final InterpretResult result = sentence.isEmpty
        ? InterpretResult.unknown()
        : const CommandInterpreter().interpret(sentence);
    final ParsedCommand? command = result.command;
    // The example must parse to the action it was picked for; anything else is
    // a registry bug, and saving it would put a button on screen that does
    // something other than what its picker said.
    if (command == null ||
        result.outcome != InterpretOutcome.matched ||
        command.action != actionId) {
      return SavedButton(id: id, phrase: label, action: actionId);
    }
    return SavedButton(
      id: id,
      phrase: label,
      action: actionId,
      arguments: command.arguments,
    );
  }

  /// The same button under a new phrase. Its action and arguments do not
  /// change: renaming a button renames the label, not the thing it does.
  static SavedButton rename(SavedButton button, String phrase) => SavedButton(
    id: button.id,
    phrase: phrase.trim(),
    action: button.action,
    arguments: button.arguments,
  );
}
