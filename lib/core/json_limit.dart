// Limits for JSON read from a model, a peer, or a local file.
//
// A server that is hostile, broken, or just very confused can answer with a
// body far larger than any valid reply, or with JSON buried deep enough to
// exhaust the stack in `jsonDecode`. Every reader on the model/memory path
// goes through these helpers so the answer is a refused reply, never a crash.
import 'dart:convert';

/// Largest JSON body accepted from a model or local file, in bytes/chars.
const int kMaxJsonBytes = 1024 * 1024;

/// Deepest `{`/`[` nesting accepted before the text is refused.
const int kMaxJsonDepth = 64;

/// Reads a UTF-8 stream but stops as soon as it passes [maxBytes].
Future<String> readLimitedUtf8(
  Stream<List<int>> byteStream, {
  int maxBytes = kMaxJsonBytes,
}) async {
  final List<int> bytes = <int>[];
  await for (final List<int> chunk in byteStream) {
    if (bytes.length + chunk.length > maxBytes) {
      throw const FormatException('response too large');
    }
    bytes.addAll(chunk);
  }
  return utf8.decode(bytes, allowMalformed: true);
}

/// True when brackets nest deeper than [maxDepth], ignoring quoted strings.
bool jsonTooDeep(String text, {int maxDepth = kMaxJsonDepth}) {
  int depth = 0;
  bool inString = false;
  bool escaped = false;
  for (int i = 0; i < text.length; i++) {
    final String c = text[i];
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (c == r'\') {
        escaped = true;
      } else if (c == '"') {
        inString = false;
      }
      continue;
    }
    if (c == '"') {
      inString = true;
    } else if (c == '{' || c == '[') {
      depth++;
      if (depth > maxDepth) return true;
    } else if (c == '}' || c == ']') {
      if (depth > 0) depth--;
    }
  }
  return false;
}

/// `jsonDecode` with a size ceiling and a nesting ceiling.
Object? decodeLimitedJson(
  String text, {
  int maxChars = kMaxJsonBytes,
  int maxDepth = kMaxJsonDepth,
}) {
  if (text.length > maxChars) {
    throw const FormatException('payload too large');
  }
  if (jsonTooDeep(text, maxDepth: maxDepth)) {
    throw const FormatException('payload nested too deeply');
  }
  return jsonDecode(text);
}
