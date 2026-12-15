// What happens when a sentence looks like a command but no local reader
// understands it.
//
// A command must never be handed to the assistant model just because the
// reader missed a word: on a phone with no model that answer is "Chat needs a
// model to answer", which is not an answer to the command. The shell answers
// with one fixed sentence instead, and only a real question (or an open-ended
// request for the assistant) reaches the model.
library;

import 'jev_slots.dart';

/// The one plain sentence for a command nothing understood.
const String kJevUnknownCommandReply =
    "I did not get that. Try 'set a timer for 5 minutes'.";

/// Starts that make a sentence a device/app command rather than a question or
/// a request for the assistant. Deliberately narrow: "make me a page",
/// "remember this", "draft above the keys" and "do something silly" are
/// assistant requests, while "set ...", "open ...", "turn ..." are commands.
const List<String> _commandStarts = <String>[
  'set',
  'start',
  'begin',
  'cancel',
  'stop',
  'turn',
  'switch',
  'toggle',
  'open',
  'launch',
  'play',
  'pause',
  'resume',
  'skip',
  'next',
  'previous',
  'volume',
  'brightness',
  'mute',
  'unmute',
  'flashlight',
  'torch',
  'flash',
  'airplane',
  'flight',
  'timer',
  'alarm',
  'remind',
  'wake',
  'text',
  'email',
  'call',
  'dial',
  'enable',
  'disable',
  'connect',
  'disconnect',
  'increase',
  'decrease',
  'lower',
  'raise',
  'dim',
  'brighten',
  'delete',
  'remove',
];

/// True when [input] looks like a command no reader understands.
///
/// Strips "please" and "can/could/would/will you" first, then checks the
/// opening verb. A leading question word ("what ...", "how ...") is a real
/// question, not a command, even when it ends without a question mark.
bool jevLooksLikeCommand(String input) {
  final String raw = input.trim();
  if (raw.isEmpty) return false;
  var s = jevNormalize(raw);
  if (s.isEmpty) return false;
  s = s.replaceFirst(RegExp(r'^(?:please|pls)\s+'), '');
  s = s.replaceFirst(
    RegExp(r'^(?:can|could|would|will)\s+you(?:\s+please)?\s+'),
    '',
  );
  if (RegExp(
    r'^(?:what|whats|when|where|who|whom|whose|why|how|which)\b',
  ).hasMatch(s)) {
    return false;
  }
  final String first = s.split(' ').first;
  return _commandStarts.contains(first);
}
