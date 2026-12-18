// The Model split lab wire protocol, version 1.
//
// This file is pure Dart: no Flutter, no sockets, no iroh. It owns the message
// shapes, the tensor encoding (32-bit floats only), the size caps and the
// envelope that seals every frame with the pair's split key. The coordinator
// and stage state machines in the sibling files speak only [SplitMessage]s, so
// every ordering and timeout rule can be tested without a network.
//
// Nothing here logs a prompt or a tensor value. Error messages use fixed
// strings and codes; tensor bytes stay inside the message.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../core/crypto.dart' show decryptFromB64, encryptToB64;

/// The protocol version carried by every message and every envelope.
const int kSplitProtocolVersion = 1;

/// The protocol version of the encrypted envelope itself.
const int kSplitEnvelopeVersion = 1;

/// The ALPN the split lab speaks on the shared iroh endpoint.
const String kSplitAlpn = 'nexus/split/1';

/// Hard caps. They are refused before a frame is decoded or a tensor is built.
const int kSplitMaxFrameBytes = 1024 * 1024;
const int kSplitMaxTensorBytes = 512 * 1024;
const int kSplitMaxTensorElements = 131072;
const int kSplitMaxTensors = 4;
const int kSplitMaxPromptTokens = 64;
const int kSplitMaxTokens = 64;

/// Highest context position in a step or token frame. Covers the 512-token
/// context plus the prompt length. Prefill row count is capped separately by
/// [kSplitMaxPromptTokens].
const int kSplitMaxPos = 1024;
const int kSplitMaxSessionLength = 128;

/// Fixed error codes. A peer receives the code, never free text from a model
/// or a tensor.
abstract final class SplitErrorCode {
  static const String plaintextRejected = 'plaintext_rejected';
  static const String oversizedFrame = 'oversized_frame';
  static const String malformedFrame = 'malformed_frame';
  static const String authFailed = 'auth_failed';
  static const String unpaired = 'unpaired';
  static const String unsupportedVersion = 'unsupported_version';
  static const String unknownType = 'unknown_type';
  static const String badMessage = 'bad_message';
  static const String permissionRequired = 'permission_required';
  static const String permissionRevoked = 'permission_revoked';
  static const String modelMismatch = 'model_mismatch';
  static const String tokenizerMismatch = 'tokenizer_mismatch';
  static const String layerCutMismatch = 'layer_cut_mismatch';
  static const String tensorMismatch = 'tensor_mismatch';
  static const String duplicateFrame = 'duplicate_frame';
  static const String reorderedFrame = 'reordered_frame';
  static const String unknownSession = 'unknown_session';
  static const String sessionBusy = 'session_busy';
  static const String timeout = 'timeout';
  static const String disconnected = 'disconnected';
  static const String noDirectRoute = 'no_direct_route';
  static const String stageError = 'stage_error';
  static const String disabled = 'disabled';
  static const String modelMissing = 'model_missing';
  static const String modelLoadFailed = 'model_load_failed';
  static const String notEnoughMemory = 'not_enough_memory';
  static const String nativeUnavailable = 'native_unavailable';
}

/// A protocol refusal, with a fixed code and no payload values.
class SplitProtocolException implements Exception {
  const SplitProtocolException(this.code, [this.detail = '']);

  final String code;
  final String detail;

  @override
  String toString() => detail.isEmpty ? 'SplitProtocolException($code)' : 'SplitProtocolException($code: $detail)';
}

/// The eight versioned message types of the lab.
enum SplitMessageType {
  prepare,
  ready,
  prefill,
  step,
  token,
  abort,
  error,
  health,
}

extension SplitMessageTypeWire on SplitMessageType {
  String get wireName => switch (this) {
    SplitMessageType.prepare => 'split.prepare',
    SplitMessageType.ready => 'split.ready',
    SplitMessageType.prefill => 'split.prefill',
    SplitMessageType.step => 'split.step',
    SplitMessageType.token => 'split.token',
    SplitMessageType.abort => 'split.abort',
    SplitMessageType.error => 'split.error',
    SplitMessageType.health => 'split.health',
  };
}

SplitMessageType? splitMessageTypeFromWire(Object? raw) {
  if (raw is! String) return null;
  for (final SplitMessageType type in SplitMessageType.values) {
    if (type.wireName == raw) return type;
  }
  return null;
}

/// A 32-bit float tensor: shape plus values. Only `f32` exists in version 1.
class SplitTensor {
  SplitTensor(this.shape, this.values) {
    _validate(shape, values);
  }

  final List<int> shape;
  final Float32List values;

  int get elementCount => values.length;

  static void _validate(List<int> shape, Float32List values) {
    if (shape.isEmpty || shape.length > kSplitMaxTensors) {
      throw const SplitProtocolException(SplitErrorCode.badMessage, 'tensor rank');
    }
    int expected = 1;
    for (final int dim in shape) {
      if (dim <= 0 || dim > kSplitMaxTensorElements) {
        throw const SplitProtocolException(SplitErrorCode.badMessage, 'tensor dim');
      }
      expected *= dim;
      if (expected > kSplitMaxTensorElements) {
        throw const SplitProtocolException(SplitErrorCode.badMessage, 'tensor too large');
      }
    }
    if (expected != values.length) {
      throw const SplitProtocolException(SplitErrorCode.badMessage, 'tensor shape mismatch');
    }
    if (values.length * 4 > kSplitMaxTensorBytes) {
      throw const SplitProtocolException(SplitErrorCode.badMessage, 'tensor too large');
    }
  }

  Map<String, dynamic> toJson() {
    final ByteData out = ByteData(values.length * 4);
    for (int i = 0; i < values.length; i++) {
      out.setFloat32(i * 4, values[i], Endian.little);
    }
    return <String, dynamic>{
      'shape': shape,
      'type': 'f32',
      'data': base64Encode(out.buffer.asUint8List()),
    };
  }

  static SplitTensor fromJson(Object? raw) {
    if (raw is! Map) {
      throw const SplitProtocolException(SplitErrorCode.badMessage, 'tensor is not a map');
    }
    final Object? rawShape = raw['shape'];
    if (rawShape is! List || rawShape.isEmpty) {
      throw const SplitProtocolException(SplitErrorCode.badMessage, 'tensor shape');
    }
    final List<int> shape = <int>[];
    for (final Object? item in rawShape) {
      if (item is! int || item <= 0) {
        throw const SplitProtocolException(SplitErrorCode.badMessage, 'tensor shape');
      }
      shape.add(item);
    }
    if (raw['type'] != 'f32') {
      throw const SplitProtocolException(SplitErrorCode.tensorMismatch, 'only f32 is supported');
    }
    final Object? rawData = raw['data'];
    if (rawData is! String) {
      throw const SplitProtocolException(SplitErrorCode.badMessage, 'tensor data');
    }
    final List<int> bytes;
    try {
      bytes = base64Decode(rawData);
    } on FormatException {
      throw const SplitProtocolException(SplitErrorCode.badMessage, 'tensor data');
    }
    int expected = 1;
    for (final int dim in shape) {
      expected *= dim;
      if (expected > kSplitMaxTensorElements) {
        throw const SplitProtocolException(SplitErrorCode.badMessage, 'tensor too large');
      }
    }
    if (bytes.length != expected * 4) {
      throw const SplitProtocolException(SplitErrorCode.tensorMismatch, 'tensor byte length');
    }
    if (bytes.length > kSplitMaxTensorBytes) {
      throw const SplitProtocolException(SplitErrorCode.badMessage, 'tensor too large');
    }
    final Float32List values = Float32List(expected);
    final ByteData data = ByteData.sublistView(Uint8List.fromList(bytes));
    for (int i = 0; i < expected; i++) {
      values[i] = data.getFloat32(i * 4, Endian.little);
    }
    return SplitTensor(shape, values);
  }
}

/// One versioned message. Fields are nullable because a single shape carries
/// all eight types; [fromJson] enforces exactly which fields each type needs.
class SplitMessage {
  const SplitMessage({
    required this.type,
    required this.sessionId,
    required this.seq,
    this.pos,
    this.token,
    this.done,
    this.modelHash,
    this.tokenizerHash,
    this.layerCut,
    this.totalLayers,
    this.tensor,
    this.maxTokens,
    this.reason,
    this.code,
    this.message,
    this.nonce,
    this.reply,
  });

  factory SplitMessage.prepare({
    required String sessionId,
    required int seq,
    required String modelHash,
    required String tokenizerHash,
    required int layerCut,
    required SplitTensor tensor,
    required int maxTokens,
  }) => SplitMessage(
    type: SplitMessageType.prepare,
    sessionId: sessionId,
    seq: seq,
    modelHash: modelHash,
    tokenizerHash: tokenizerHash,
    layerCut: layerCut,
    tensor: tensor,
    maxTokens: maxTokens,
  );

  factory SplitMessage.ready({
    required String sessionId,
    required int seq,
    required String modelHash,
    required String tokenizerHash,
    required int layerCut,
    required int totalLayers,
    required SplitTensor tensor,
  }) => SplitMessage(
    type: SplitMessageType.ready,
    sessionId: sessionId,
    seq: seq,
    modelHash: modelHash,
    tokenizerHash: tokenizerHash,
    layerCut: layerCut,
    totalLayers: totalLayers,
    tensor: tensor,
  );

  factory SplitMessage.prefill({
    required String sessionId,
    required int seq,
    required SplitTensor tensor,
  }) => SplitMessage(
    type: SplitMessageType.prefill,
    sessionId: sessionId,
    seq: seq,
    tensor: tensor,
  );

  factory SplitMessage.step({
    required String sessionId,
    required int seq,
    required int pos,
    required SplitTensor tensor,
  }) => SplitMessage(
    type: SplitMessageType.step,
    sessionId: sessionId,
    seq: seq,
    pos: pos,
    tensor: tensor,
  );

  factory SplitMessage.token({
    required String sessionId,
    required int seq,
    required int token,
    required int pos,
    required bool done,
  }) => SplitMessage(
    type: SplitMessageType.token,
    sessionId: sessionId,
    seq: seq,
    token: token,
    pos: pos,
    done: done,
  );

  factory SplitMessage.abort({
    required String sessionId,
    required int seq,
    required String reason,
  }) => SplitMessage(
    type: SplitMessageType.abort,
    sessionId: sessionId,
    seq: seq,
    reason: reason,
  );

  factory SplitMessage.error({
    required String sessionId,
    required int seq,
    required String code,
    String message = '',
  }) => SplitMessage(
    type: SplitMessageType.error,
    sessionId: sessionId,
    seq: seq,
    code: code,
    message: message,
  );

  factory SplitMessage.health({
    required String sessionId,
    required int seq,
    required String nonce,
    bool reply = false,
  }) => SplitMessage(
    type: SplitMessageType.health,
    sessionId: sessionId,
    seq: seq,
    nonce: nonce,
    reply: reply,
  );

  final SplitMessageType type;
  final String sessionId;
  final int seq;
  final int? pos;
  final int? token;
  final bool? done;
  final String? modelHash;
  final String? tokenizerHash;
  final int? layerCut;
  final int? totalLayers;
  final SplitTensor? tensor;
  final int? maxTokens;
  final String? reason;
  final String? code;
  final String? message;
  final String? nonce;
  final bool? reply;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'v': kSplitProtocolVersion,
    'type': type.wireName,
    'session': sessionId,
    'seq': seq,
    if (pos != null) 'pos': pos,
    if (token != null) 'token': token,
    if (done != null) 'done': done,
    if (modelHash != null) 'modelHash': modelHash,
    if (tokenizerHash != null) 'tokenizerHash': tokenizerHash,
    if (layerCut != null) 'layerCut': layerCut,
    if (totalLayers != null) 'totalLayers': totalLayers,
    if (tensor != null) 'tensor': tensor!.toJson(),
    if (maxTokens != null) 'maxTokens': maxTokens,
    if (reason != null) 'reason': reason,
    if (code != null) 'code': code,
    if (message != null) 'message': message,
    if (nonce != null) 'nonce': nonce,
    if (reply != null) 'reply': reply,
  };

  static final RegExp _sessionPattern = RegExp(r'^[A-Za-z0-9_-]{8,128}$');

  static String _string(Object? raw, String name, {int max = 256}) {
    if (raw is! String || raw.isEmpty || raw.length > max) {
      throw SplitProtocolException(SplitErrorCode.badMessage, name);
    }
    return raw;
  }

  static int _int(Object? raw, String name, {int? min, int? max}) {
    if (raw is! int) {
      throw SplitProtocolException(SplitErrorCode.badMessage, name);
    }
    if (min != null && raw < min) {
      throw SplitProtocolException(SplitErrorCode.badMessage, name);
    }
    if (max != null && raw > max) {
      throw SplitProtocolException(SplitErrorCode.badMessage, name);
    }
    return raw;
  }

  factory SplitMessage.fromJson(Map<String, dynamic> json) {
    final Object? version = json['v'];
    if (version is! int) {
      throw const SplitProtocolException(SplitErrorCode.badMessage, 'version');
    }
    if (version != kSplitProtocolVersion) {
      throw const SplitProtocolException(SplitErrorCode.unsupportedVersion);
    }
    final SplitMessageType? type = splitMessageTypeFromWire(json['type']);
    if (type == null) {
      throw const SplitProtocolException(SplitErrorCode.unknownType);
    }
    final Object? rawSession = json['session'];
    if (rawSession is! String || !_sessionPattern.hasMatch(rawSession)) {
      throw const SplitProtocolException(SplitErrorCode.badMessage, 'session');
    }
    final int seq = _int(json['seq'], 'seq', min: 0, max: 1000000000);

    switch (type) {
      case SplitMessageType.prepare:
        return SplitMessage(
          type: type,
          sessionId: rawSession,
          seq: seq,
          modelHash: _string(json['modelHash'], 'modelHash', max: 128),
          tokenizerHash: _string(json['tokenizerHash'], 'tokenizerHash', max: 128),
          layerCut: _int(json['layerCut'], 'layerCut', min: 0, max: 100000),
          tensor: SplitTensor.fromJson(json['tensor']),
          maxTokens: _int(json['maxTokens'], 'maxTokens', min: 1, max: kSplitMaxTokens),
        );
      case SplitMessageType.ready:
        final int cut = _int(json['layerCut'], 'layerCut', min: 0, max: 100000);
        final int total = _int(json['totalLayers'], 'totalLayers', min: 0, max: 100000);
        if (total < cut) {
          throw const SplitProtocolException(SplitErrorCode.badMessage, 'totalLayers');
        }
        return SplitMessage(
          type: type,
          sessionId: rawSession,
          seq: seq,
          modelHash: _string(json['modelHash'], 'modelHash', max: 128),
          tokenizerHash: _string(json['tokenizerHash'], 'tokenizerHash', max: 128),
          layerCut: cut,
          totalLayers: total,
          tensor: SplitTensor.fromJson(json['tensor']),
        );
      case SplitMessageType.prefill:
        final SplitTensor tensor = SplitTensor.fromJson(json['tensor']);
        if (tensor.shape.length != 2 ||
            tensor.shape[0] < 1 ||
            tensor.shape[0] > kSplitMaxPromptTokens) {
          throw const SplitProtocolException(SplitErrorCode.tensorMismatch, 'prefill shape');
        }
        return SplitMessage(
          type: type,
          sessionId: rawSession,
          seq: seq,
          tensor: tensor,
        );
      case SplitMessageType.step:
        final SplitTensor tensor = SplitTensor.fromJson(json['tensor']);
        if (tensor.shape.length != 1) {
          throw const SplitProtocolException(SplitErrorCode.tensorMismatch, 'step shape');
        }
        return SplitMessage(
          type: type,
          sessionId: rawSession,
          seq: seq,
          pos: _int(json['pos'], 'pos', min: 1, max: kSplitMaxPos),
          tensor: tensor,
        );
      case SplitMessageType.token:
        return SplitMessage(
          type: type,
          sessionId: rawSession,
          seq: seq,
          token: _int(json['token'], 'token', min: 0, max: 1000000),
          pos: _int(json['pos'], 'pos', min: 0, max: kSplitMaxPos),
          done: json['done'] == true,
        );
      case SplitMessageType.abort:
        return SplitMessage(
          type: type,
          sessionId: rawSession,
          seq: seq,
          reason: _string(json['reason'], 'reason', max: 64),
        );
      case SplitMessageType.error:
        return SplitMessage(
          type: type,
          sessionId: rawSession,
          seq: seq,
          code: _string(json['code'], 'code', max: 64),
          message: json['message'] is String
              ? (json['message'] as String).substring(
                  0,
                  min((json['message'] as String).length, 300),
                )
              : '',
        );
      case SplitMessageType.health:
        return SplitMessage(
          type: type,
          sessionId: rawSession,
          seq: seq,
          nonce: _string(json['nonce'], 'nonce', max: 64),
          reply: json['reply'] == true,
        );
    }
  }
}

/// A fresh random session id: 16 bytes, base64url, no padding.
String newSplitSessionId([Random? random]) {
  final Random rng = random ?? Random.secure();
  final Uint8List bytes = Uint8List(16);
  for (int i = 0; i < bytes.length; i++) {
    bytes[i] = rng.nextInt(256);
  }
  return base64Url.encode(bytes).replaceAll('=', '');
}

/// The encrypted envelope. Every split frame is `{"split":1,"enc":"..."}`;
/// a frame that carries message fields in the clear is refused as plaintext.
abstract final class SplitWire {
  static Uint8List encodeFrameBody(Uint8List body) {
    if (body.length > kSplitMaxFrameBytes) {
      throw const SplitProtocolException(SplitErrorCode.oversizedFrame);
    }
    final Uint8List out = Uint8List(4 + body.length);
    ByteData.sublistView(out).setUint32(0, body.length);
    out.setRange(4, out.length, body);
    return out;
  }

  /// Seals [message] with the pair's split key and returns the frame body.
  static Future<Uint8List> seal(SplitMessage message, List<int> key) async {
    final List<int> clear = utf8.encode(jsonEncode(message.toJson()));
    if (clear.length > kSplitMaxFrameBytes) {
      throw const SplitProtocolException(SplitErrorCode.oversizedFrame);
    }
    final String enc = await encryptToB64(clear, key);
    return Uint8List.fromList(
      utf8.encode(jsonEncode(<String, dynamic>{
        'split': kSplitEnvelopeVersion,
        'enc': enc,
      })),
    );
  }

  /// Seals and length-prefixes one message for a stream.
  static Future<Uint8List> sealFrame(SplitMessage message, List<int> key) async =>
      encodeFrameBody(await seal(message, key));

  /// Opens a frame body. Refuses plaintext, wrong keys, wrong versions and
  /// oversized frames with a [SplitProtocolException].
  static Future<SplitMessage> open(Uint8List body, List<int> key) async {
    if (body.length > kSplitMaxFrameBytes) {
      throw const SplitProtocolException(SplitErrorCode.oversizedFrame);
    }
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(body));
    } catch (_) {
      throw const SplitProtocolException(SplitErrorCode.malformedFrame);
    }
    if (decoded is! Map<String, dynamic>) {
      throw const SplitProtocolException(SplitErrorCode.malformedFrame);
    }
    if (decoded['enc'] is! String) {
      // A message written in the clear, or an envelope without the seal.
      throw const SplitProtocolException(SplitErrorCode.plaintextRejected);
    }
    if (decoded['split'] != kSplitEnvelopeVersion) {
      throw const SplitProtocolException(SplitErrorCode.unsupportedVersion);
    }
    String clear;
    try {
      final List<int> bytes = await decryptFromB64(decoded['enc'] as String, key);
      clear = utf8.decode(bytes);
    } catch (_) {
      throw const SplitProtocolException(SplitErrorCode.authFailed);
    }
    Object? message;
    try {
      message = jsonDecode(clear);
    } catch (_) {
      throw const SplitProtocolException(SplitErrorCode.malformedFrame);
    }
    if (message is! Map<String, dynamic>) {
      throw const SplitProtocolException(SplitErrorCode.malformedFrame);
    }
    return SplitMessage.fromJson(message);
  }
}

/// Splits a byte stream into frame bodies, enforcing [kSplitMaxFrameBytes]
/// before a length is ever trusted. One decoder per connection.
class SplitFrameDecoder {
  final BytesBuilder _buffer = BytesBuilder(copy: false);
  bool _failed = false;

  void add(List<int> chunk) {
    if (_failed) return;
    if (_buffer.length + chunk.length > kSplitMaxFrameBytes + 4) {
      // The stream is past any legal frame; refuse it at once instead of
      // growing a buffer for a peer that is flooding us.
      _failed = true;
      _buffer.clear();
      throw const SplitProtocolException(SplitErrorCode.oversizedFrame);
    }
    _buffer.add(chunk);
  }

  /// The next complete frame body, or null when more bytes are needed.
  Uint8List? takeFrame() {
    if (_failed) return null;
    final Uint8List bytes = _buffer.toBytes();
    if (bytes.length < 4) return null;
    final int length = ByteData.sublistView(bytes, 0, 4).getUint32(0);
    if (length > kSplitMaxFrameBytes) {
      _failed = true;
      _buffer.clear();
      throw const SplitProtocolException(SplitErrorCode.oversizedFrame);
    }
    if (bytes.length < 4 + length) {
      _buffer.clear();
      _buffer.add(bytes);
      return null;
    }
    final Uint8List body = Uint8List.fromList(bytes.sublist(4, 4 + length));
    final Uint8List rest = bytes.sublist(4 + length);
    _buffer.clear();
    if (rest.isNotEmpty) _buffer.add(rest);
    return body;
  }

  bool get failed => _failed;
}
