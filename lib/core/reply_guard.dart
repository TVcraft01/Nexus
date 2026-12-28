// Guards a model reply before it can reach the user or run an action.
//
// A small model can repeat its system prompt, leak a chat template, or return
// nothing at all. None of those is an answer, and a reply like that must never
// be shown, logged as the assistant's text, or allowed to run an action it
// happened to contain. The shell drops it, retries once, and then says one
// short honest line.
library;

/// What the shell says when a reply is still bad after one retry.
const String kNexusBadReplyText = 'I did not get a good answer. Try again.';

/// Distinct pieces of the system prompts the app gives its models. A reply
/// that repeats one of these is a prompt echo, not an answer.
const List<String> _promptMarkers = <String>[
  "i'm nexus, a private assistant",
  'you are nexus, a private assistant',
  'you are nexus, looking at a photo',
  'answer in two or three short sentences',
  'never say you did something yourself',
  'before answering, think step-by-step',
  'put reasoning inside <thought>',
  'when the answer is a phone action',
  'you can ask this phone to do a few things',
  'when the user asks for one of them',
  'those thirteen are the only actions',
  'only set an alarm if the user explicitly asks',
  'you are an ai assistant. do not use tools to do math',
  'if the user is just talking, answer normally',
  'do not output key-value pairs',
  'you are a helpful coding assistant',
  'never mention the tags',
  "standing instructions from the user",
  "when the user shares a personal fact",
];

/// Pieces of a chat template or a prompt envelope. Never a normal sentence.
const List<String> _templateMarkers = <String>[
  '<|im_start|>',
  '<|im_end|>',
  '<|system|>',
  '<|user|>',
  '<|assistant|>',
  '[inst]',
  '[/inst]',
  '<<sys>>',
  '</sys>',
  '### instruction',
  '### system',
  '### response',
  '"role": "system"',
  '"role":"system"',
  'system prompt:',
];

final RegExp _templatePlaceholder = RegExp(r'\{\{[^{}]+\}\}');
final RegExp _envelopeToken = RegExp(r'<\|[^|>]{1,40}\|>');
final RegExp _roleLine = RegExp(
  r'(^|\n)\s*(system|assistant|user)\s*:',
  caseSensitive: false,
);

/// True when [reply] is empty, a prompt echo, or a chat template. The caller
/// must drop it and never run an action from it.
bool nexusReplyLooksBad(String reply) {
  final String text = reply.trim();
  if (text.isEmpty) return true;
  final String lower = text.toLowerCase();
  for (final String marker in _promptMarkers) {
    if (lower.contains(marker)) return true;
  }
  for (final String marker in _templateMarkers) {
    if (lower.contains(marker)) return true;
  }
  if (_templatePlaceholder.hasMatch(text)) return true;
  if (_envelopeToken.hasMatch(text)) return true;
  if (_roleLine.hasMatch(text)) return true;
  return false;
}

/// How a streaming prefix looks while the model is still writing.
enum NexusReplyStreamState {
  /// Safe to paint: it has diverged from every prompt/template prefix.
  ok,

  /// Still could become a prompt echo or template; keep the placeholder and
  /// do not paint these words yet.
  hold,

  /// Definite prompt or template; drop the whole reply.
  bad,
}

/// Classifies a partial reply so a prompt echo is never painted even for one
/// frame. Normal text is [NexusReplyStreamState.ok] immediately.
NexusReplyStreamState nexusReplyStreamState(String reply) {
  final String text = reply.trim();
  if (text.isEmpty) return NexusReplyStreamState.hold;
  final String lower = text.toLowerCase();
  for (final String marker in _promptMarkers) {
    if (lower.contains(marker)) return NexusReplyStreamState.bad;
    if (marker.startsWith(lower)) return NexusReplyStreamState.hold;
  }
  for (final String marker in _templateMarkers) {
    if (lower.contains(marker)) return NexusReplyStreamState.bad;
    if (marker.startsWith(lower)) return NexusReplyStreamState.hold;
  }
  if (_templatePlaceholder.hasMatch(text) || _envelopeToken.hasMatch(text)) {
    return NexusReplyStreamState.bad;
  }
  if (_roleLine.hasMatch(text)) return NexusReplyStreamState.bad;
  return NexusReplyStreamState.ok;
}
