// Bounds for what a person can send and what a model is asked to read.
//
// A phone model has a 2K-token context and the PC model is capped to the same
// size, so a giant paste or an old conversation that grew without limit is not
// only a slow prompt: it walks the model off the end of its context, fills the
// KV cache and can leave the app to be killed by the OS. These limits are shared
// by the composer, history builders and every model call so no caller can send
// an unbounded prompt by accident.
library;

import 'brain.dart' show ChatTurn;

/// Longest single message a person may send. The field refuses more and the
/// send path trims anything that arrived by another route (dictation, a test,
/// a restored draft).
const int kMaxUserMessageChars = 3000;

/// Longest one earlier turn may contribute to a model prompt.
const int kMaxHistoryTurnChars = 1200;

/// Total characters of earlier turns handed to a model.
const int kMaxHistoryTotalChars = 3600;

/// Longest system prompt (persona, memory, standing instructions) sent. Large
/// enough for the built-in persona and action rules plus memory; the model
/// total below still bounds what reaches a model.
const int kMaxSystemPromptChars = 6000;

/// Longest memory block appended to the system prompt.
const int kMaxSystemMemoryChars = 1000;

/// Hard ceiling for one model message and for the whole prompt.
const int kMaxModelTurnChars = 3000;
const int kMaxModelTotalChars = 7000;

/// Keeps at most [maxChars] code units, cutting at the limit with an ellipsis.
String clipForModel(String text, int maxChars) {
  if (maxChars <= 0) return '';
  if (text.length <= maxChars) return text;
  if (maxChars == 1) return '…';
  return '${text.substring(0, maxChars - 1)}…';
}

/// What the composer accepts as a user message.
String capUserMessage(String text) => clipForModel(text, kMaxUserMessageChars);

/// Bounds a whole model prompt. The newest message is kept first (clipped to
/// [kMaxModelTurnChars]), then the system turn, then earlier turns newest-first
/// while they fit in [kMaxModelTotalChars]. Older history is dropped before the
/// newest question is cut.
List<ChatTurn> boundChatTurns(List<ChatTurn> messages) {
  if (messages.isEmpty) return const <ChatTurn>[];
  final ChatTurn last = messages.last;
  final String lastText = clipForModel(last.content, kMaxModelTurnChars);
  int remaining = kMaxModelTotalChars - lastText.length;
  final int systemIndex = messages.indexWhere((ChatTurn t) => t.role == 'system');
  String? systemText;
  if (systemIndex >= 0 && systemIndex != messages.length - 1) {
    systemText = clipForModel(
      messages[systemIndex].content,
      kMaxSystemPromptChars < remaining
          ? kMaxSystemPromptChars
          : (remaining > 0 ? remaining : 0),
    );
    remaining -= systemText.length;
  }
  final List<ChatTurn> earlier = <ChatTurn>[];
  for (int i = messages.length - 2; i >= 0; i--) {
    if (i == systemIndex) continue;
    final ChatTurn turn = messages[i];
    final String text = clipForModel(turn.content, kMaxHistoryTurnChars);
    if (text.length > remaining) break;
    earlier.add((role: turn.role, content: text));
    remaining -= text.length;
  }
  final List<ChatTurn> out = <ChatTurn>[
    if (systemText != null) (role: 'system', content: systemText),
    ...earlier.reversed,
    (role: last.role, content: lastText),
  ];
  // A conversation template expects history to start on a user turn (after the
  // optional system turn). Dropping a leading assistant turn is safer than
  // feeding a template a shape it refuses.
  while (out.length > (systemText != null ? 2 : 1)) {
    final int first = systemText != null ? 1 : 0;
    if (out[first].role != 'assistant') break;
    out.removeAt(first);
  }
  return out;
}

/// Bounds an earlier-turn list (as [AiTurn] text) to the same character budget.
List<({bool fromUser, String text})> boundHistoryText(
  List<({bool fromUser, String text})> turns, {
  int maxTurnChars = kMaxHistoryTurnChars,
  int maxTotalChars = kMaxHistoryTotalChars,
}) {
  final List<({bool fromUser, String text})> kept = <({bool fromUser, String text})>[];
  int remaining = maxTotalChars;
  for (int i = turns.length - 1; i >= 0; i--) {
    final ({bool fromUser, String text}) turn = turns[i];
    final String text = clipForModel(turn.text, maxTurnChars);
    if (text.length > remaining) break;
    kept.add((fromUser: turn.fromUser, text: text));
    remaining -= text.length;
  }
  return kept.reversed.toList();
}
