// The exact shape of every chat diagnostic line, in one place so the chat, the
// live voice page and the tests cannot drift into three formats.
library;

import 'package:flutter/foundation.dart' show immutable;

import 'nexus_log.dart';

/// Which side answered. Phone is the on-device model, pc is the paired PC or
/// mesh brain, and local is the shell's own deterministic reply.
@immutable
class ChatRoute {
  const ChatRoute({required this.endpoint, required this.model, this.note});

  final String endpoint;

  final String model;

  /// Extra facts for the reply line, such as a fallback or a local small model.
  final String? note;

  ChatRoute withNote(String? value) =>
      ChatRoute(endpoint: endpoint, model: model, note: value);

  @override
  String toString() => 'ChatRoute($endpoint, $model, note: $note)';
}

/// The cause named in a failure line.
enum ChatFailureKind {
  no_endpoint,
  empty_reply,
  timeout,
  http,
  decode,
  model,
  tts,
}

/// Formats and writes every `NEXUS chat:` line.
class ChatDiagnostics {
  ChatDiagnostics._();

  static const int requestTextLimit = 200;
  static const int replyTextLimit = 500;

  static String _oneLine(String text) =>
      text.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();

  /// `NEXUS chat: request "<first 200 chars>" model=<id> endpoint=<side> surface=<chat|voice>`
  static void request(String text, ChatRoute route, String surface) {
    final String clean = _oneLine(text);
    final String preview = clean.length > requestTextLimit
        ? clean.substring(0, requestTextLimit)
        : clean;
    NexusLog.line(
      'NEXUS chat: request "$preview" model=${route.model} '
      'endpoint=${route.endpoint} surface=$surface',
    );
  }

  /// `NEXUS chat: reply model=<id> chars=<n> ms=<elapsed>` followed by the
  /// capped text line. [note] names a fallback or a local small model.
  static void reply({
    required String model,
    required int chars,
    required int ms,
    required String text,
    String? note,
  }) {
    final String suffix = note == null || note.trim().isEmpty
        ? ''
        : ' ${note.trim()}';
    NexusLog.line('NEXUS chat: reply model=$model chars=$chars ms=$ms$suffix');
    final String clean = _oneLine(text);
    final String preview = clean.length > replyTextLimit
        ? clean.substring(0, replyTextLimit)
        : clean;
    NexusLog.line('NEXUS chat: text $preview');
  }

  /// `NEXUS chat: error kind=<kind> detail=<short reason>`
  static void error(ChatFailureKind kind, String detail) {
    final String clean = _oneLine(detail);
    final String short = clean.length > 160 ? clean.substring(0, 160) : clean;
    NexusLog.line('NEXUS chat: error kind=${kind.name} detail=$short');
  }
}
