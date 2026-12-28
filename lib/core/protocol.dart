import 'dart:convert';
import 'dart:typed_data';

/// One logical message in the Nexus mesh.
///
/// Plain frames carry messages that contain no secrets (presence pings, so
/// devices can be found and verified without any shared state). Everything
/// sensitive — pairing handshakes, clipboard text — travels inside an
/// encrypted frame (`{"enc": "<base64>"}`), see [MeshService].
class NexusMessage {
  final String type;
  final String from;
  final String? to;
  final Map<String, dynamic> payload;
  final String id;
  final int ts;

  const NexusMessage({
    required this.type,
    required this.from,
    this.to,
    this.payload = const {},
    required this.id,
    required this.ts,
  });

  static const ping = 'ping';
  static const pong = 'pong';

  /// Well-known presence payload key: canonical capability-id list.
  static const caps = 'caps';
  static const pairRequest = 'pair-request';
  static const pairAccept = 'pair-accept';
  static const pairReject = 'pair-reject';
  static const clipboard = 'clipboard';
  static const clipboardAck = 'clipboard.ack';
  static const clipboardNotify = 'clipboard.notify';
  static const clipboardPull = 'clipboard.pull';
  static const fileList = 'file.list';
  static const fileListResult = 'file.list.result';
  static const fileGet = 'file.get';
  static const fileChunk = 'file.chunk';
  static const filePush = 'file.push';
  static const filePushAck = 'file.push.ack';
  static const fileDelete = 'file.delete';
  static const fileDeleteAck = 'file.delete.ack';
  static const fileOperation = 'file.operation';
  static const fileOperationAck = 'file.operation.ack';
  static const fileError = 'file.error';
  static const serialMsg =
      'serial.msg'; // peer → host: forward a payload to a cable node
  static const serialUp =
      'serial.up'; // host → peer: a payload from a cable node
  static const agentAction =
      'agent.action'; // peer → device: run an approved action
  static const agentResult =
      'agent.result'; // device → peer: the action's outcome
  static const agentLearned =
      'agent.learned'; // device → peers: a phrase the user just taught
  static const agentFact =
      'agent.fact'; // device → peers: a fact the user just told the assistant
  static const agentReminder = 'agent.reminder'; // device → peers: a reminder just set (fires everywhere)
  static const agentDefault =
      'agent.default'; // device → peers: a "which …?" answer just remembered
  static const agentProfile =
      'agent.profile'; // device → peers: the user/assistant were renamed
  static const agentRoutine =
      'agent.routine'; // device → peers: a routine was found or answered
  static const brainAsk =
      'brain.ask'; // peer → device: answer a conversation question for me
  static const brainAnswer =
      'brain.answer'; // device → peer: the brain's reply to a brain.ask
  static const permissionRequest =
      'permission.request'; // peer → device: ask for a per-device permission
  static const permissionAnswer =
      'permission.answer'; // device → peer: Allow or Not now for that request
  static const permissionState =
      'permission.state'; // device → peer: what this device has granted to it
  static const scopeState =
      'scope.state'; // device → peer: tick-box scope for that paired device
  static const deviceRename =
      'device.rename'; // paired device → peer: the new display name
  static const chatSync =
      'chat.sync'; // device → peer: encrypted snapshot of syncable chats
  static const proactiveGet =
      'proactive.get'; // phone → PC: read proactive help settings and log
  static const proactiveSet =
      'proactive.set'; // phone → PC: change proactive help settings
  static const proactiveState =
      'proactive.state'; // PC → phone: settings, log entries and result

  Map<String, dynamic> toJson() => {
    'type': type,
    'from': from,
    if (to != null) 'to': to,
    'payload': payload,
    'id': id,
    'ts': ts,
  };

  /// Reads a frame defensively: a half-valid or hostile JSON object never
  /// throws. Missing or wrong-typed fields become empty values, and callers
  /// already drop messages with an empty type/id or unknown type.
  factory NexusMessage.fromJson(Map<String, dynamic> json) => NexusMessage(
    type: json['type'] is String ? json['type'] as String : '',
    from: json['from'] is String ? json['from'] as String : '',
    to: json['to'] is String ? json['to'] as String : null,
    payload: json['payload'] is Map
        ? Map<String, dynamic>.from(json['payload'] as Map)
        : const <String, dynamic>{},
    id: json['id'] is String ? json['id'] as String : '',
    ts: json['ts'] is num ? (json['ts'] as num).toInt() : 0,
  );

  String encodePlain() => jsonEncode(toJson());

  @override
  String toString() => 'NexusMessage($type from=$from id=$id)';
}

/// Splits a TCP byte stream into frames.
///
/// Wire format: 4-byte big-endian length prefix, then that many bytes of
/// UTF-8 JSON. This codec buffers partial reads, which TCP delivers in
/// arbitrary chunks.
class FrameDecoder {
  static const int maxFrameBytes = 1 << 20; // 1 MiB guard
  final BytesBuilder _buf = BytesBuilder(copy: false);

  /// True once a length prefix or flooded buffer exceeded the guard. The
  /// stream is no longer framed safely and the connection should be closed.
  bool failed = false;

  void add(List<int> chunk) {
    if (_buf.length + chunk.length > maxFrameBytes * 2) {
      // A peer that floods us past the guard is not behaving — drop the
      // buffer and let the connection-level error handling take over.
      _buf.clear();
      failed = true;
      return;
    }
    _buf.add(chunk);
  }

  /// Returns any complete frames currently buffered, in order. May return
  /// null when there is nothing complete yet.
  List<Uint8List>? takeFrames() {
    final bytes = _buf.toBytes();
    final frames = <Uint8List>[];
    var offset = 0;
    while (true) {
      if (bytes.length - offset < 4) break;
      final length = ByteData.sublistView(
        bytes,
        offset,
        offset + 4,
      ).getUint32(0);
      if (length == 0 || length > maxFrameBytes) {
        // Malformed/empty/oversized frame — refuse the whole buffer.
        _buf.clear();
        failed = true;
        return frames.isEmpty ? null : frames;
      }
      if (bytes.length - offset - 4 < length) break;
      frames.add(Uint8List.sublistView(bytes, offset + 4, offset + 4 + length));
      offset += 4 + length;
    }
    final remaining = bytes.sublist(offset);
    _buf.clear();
    if (remaining.isNotEmpty) _buf.add(remaining);
    return frames.isEmpty ? null : frames;
  }

  static Uint8List encodeFrame(List<int> payload) {
    final out = BytesBuilder(copy: false);
    final head = ByteData(4)..setUint32(0, payload.length);
    out.add(head.buffer.asUint8List());
    out.add(payload);
    return out.toBytes();
  }
}

/// Compact helper: bytes of a JSON-encoded map.
Uint8List encodeJson(Map<String, dynamic> json) =>
    Uint8List.fromList(utf8.encode(jsonEncode(json)));


/// True when a JSON document is malformed or has the same object key twice in
/// any object. Used for scope frames so a duplicated `scopes` field cannot be
/// silently resolved to its last value by the normal JSON decoder.
bool jsonHasDuplicateKeys(String source) {
  try {
    final _DupKeyScanner scanner = _DupKeyScanner(source);
    scanner.skipSpace();
    scanner.value();
    scanner.skipSpace();
    if (!scanner.atEnd) return true;
    return scanner.foundDuplicate;
  } catch (_) {
    return true;
  }
}

class _DupKeyScanner {
  _DupKeyScanner(this.s);
  final String s;
  int i = 0;
  bool foundDuplicate = false;
  bool get atEnd => i >= s.length;

  void skipSpace() {
    while (i < s.length) {
      final int c = s.codeUnitAt(i);
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) {
        i++;
      } else {
        break;
      }
    }
  }

  void value() {
    skipSpace();
    if (atEnd) throw const FormatException('eof');
    final int c = s.codeUnitAt(i);
    if (c == 0x7B) {
      object();
    } else if (c == 0x5B) {
      array();
    } else if (c == 0x22) {
      string();
    } else if (c == 0x74) {
      literal('true');
    } else if (c == 0x66) {
      literal('false');
    } else if (c == 0x6E) {
      literal('null');
    } else {
      number();
    }
  }

  void literal(String word) {
    if (!s.startsWith(word, i)) throw const FormatException('literal');
    i += word.length;
  }

  void number() {
    final int start = i;
    while (i < s.length) {
      final int c = s.codeUnitAt(i);
      final bool ok = (c >= 0x30 && c <= 0x39) ||
          c == 0x2D ||
          c == 0x2B ||
          c == 0x2E ||
          c == 0x65 ||
          c == 0x45;
      if (!ok) break;
      i++;
    }
    if (i == start) throw const FormatException('number');
  }

  String string() {
    if (i >= s.length || s.codeUnitAt(i) != 0x22) {
      throw const FormatException('string');
    }
    i++;
    final StringBuffer out = StringBuffer();
    while (i < s.length) {
      final int c = s.codeUnitAt(i++);
      if (c == 0x22) return out.toString();
      if (c == 0x5C) {
        if (i >= s.length) throw const FormatException('escape');
        final int e = s.codeUnitAt(i++);
        switch (e) {
          case 0x22:
            out.write('"');
          case 0x5C:
            out.write('\\');
          case 0x2F:
            out.write('/');
          case 0x62:
            out.write('\b');
          case 0x66:
            out.write('\f');
          case 0x6E:
            out.write('\n');
          case 0x72:
            out.write('\r');
          case 0x74:
            out.write('\t');
          case 0x75:
            if (i + 4 > s.length) throw const FormatException('unicode');
            final int? code = int.tryParse(s.substring(i, i + 4), radix: 16);
            if (code == null) throw const FormatException('unicode');
            out.writeCharCode(code);
            i += 4;
          default:
            throw const FormatException('escape');
        }
      } else if (c < 0x20) {
        throw const FormatException('control');
      } else {
        out.writeCharCode(c);
      }
    }
    throw const FormatException('unterminated string');
  }

  void object() {
    i++; // {
    skipSpace();
    final Set<String> keys = <String>{};
    if (i < s.length && s.codeUnitAt(i) == 0x7D) {
      i++;
      return;
    }
    while (true) {
      skipSpace();
      final String key = string();
      if (!keys.add(key)) foundDuplicate = true;
      skipSpace();
      if (i >= s.length || s.codeUnitAt(i) != 0x3A) {
        throw const FormatException('colon');
      }
      i++;
      value();
      skipSpace();
      if (i >= s.length) throw const FormatException('object end');
      final int c = s.codeUnitAt(i++);
      if (c == 0x7D) return;
      if (c != 0x2C) throw const FormatException('comma');
    }
  }

  void array() {
    i++; // [
    skipSpace();
    if (i < s.length && s.codeUnitAt(i) == 0x5D) {
      i++;
      return;
    }
    while (true) {
      value();
      skipSpace();
      if (i >= s.length) throw const FormatException('array end');
      final int c = s.codeUnitAt(i++);
      if (c == 0x5D) return;
      if (c != 0x2C) throw const FormatException('comma');
    }
  }
}
