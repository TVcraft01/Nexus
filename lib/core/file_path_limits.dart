// File names and paths Nexus will act on, shared by the phone UI and the mesh
// file handler.
//
// A name is a single plain basename, never a path. A path sent over the mesh is
// capped in length and depth before it is resolved, so a paired peer cannot
// create deep trees or spend the CPU normalising a megabyte-long path.
library;

import 'dart:convert' show utf8;
import 'dart:io' show Platform;

const int kMaxEntryNameBytes = 255;
const int kMaxEntryNameChars = 180;
const int kMaxServedPathChars = 1024;
const int kMaxServedPathDepth = 32;

/// True when [name] is a single safe file or folder name: non-empty, not `.` or
/// `..`, within byte and character limits, no separators, no NUL and no control
/// characters.
bool isSafeEntryName(String name) {
  if (name.isEmpty || name == '.' || name == '..') return false;
  if (name.length > kMaxEntryNameChars) return false;
  if (utf8.encode(name).length > kMaxEntryNameBytes) return false;
  if (name.contains('/') || name.contains('\\') || name.contains('\u0000')) {
    return false;
  }
  if (name.runes.any((int r) => r < 0x20 || r == 0x7f)) return false;
  return true;
}

/// Resolves a peer-supplied [path] under [root], collapsing `.`/`..` and
/// refusing anything that escapes [root] or exceeds the length/depth limits.
/// Returns null for an unsafe path. An empty path or `/` means [root].
String? resolveInsideRoot(String path, String root) {
  final String separator = Platform.pathSeparator;
  final String requested =
      path.replaceAll(separator == '/' ? '\\' : '/', separator);
  if (requested.length > kMaxServedPathChars) return null;
  if (requested.isEmpty || requested == separator) return root;
  final String candidate = requested.startsWith(separator)
      ? requested
      : '$root$separator$requested';
  if (candidate.length > kMaxServedPathChars + root.length) return null;
  final List<String> parts = <String>[];
  for (final String seg in candidate.split(separator)) {
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      if (parts.isNotEmpty) parts.removeLast();
    } else {
      if (utf8.encode(seg).length > kMaxEntryNameBytes) return null;
      parts.add(seg);
    }
  }
  final String prefix =
      candidate.startsWith(separator) ? separator : '';
  final int rootDepth = root
      .split(separator)
      .where((String s) => s.isNotEmpty)
      .length;
  if (parts.length - rootDepth > kMaxServedPathDepth) return null;
  final String clean = prefix + parts.join(separator);
  if (clean != root && !clean.startsWith('$root$separator')) return null;
  return clean;
}
