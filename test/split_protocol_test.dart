// Versioned messages, tensors, caps and the sealed envelope.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/split/reference_model.dart';
import 'package:nexus/split/llama_split_engine.dart';
import 'package:nexus/split/split_protocol.dart';

void main() {
  final String session = newSplitSessionId();
  final List<int> key = List<int>.generate(32, (int i) => i + 1);

  test('session ids are random, valid and stable in shape', () {
    final String a = newSplitSessionId();
    final String b = newSplitSessionId();
    expect(a, isNot(b));
    expect(RegExp(r'^[A-Za-z0-9_-]{8,128}$').hasMatch(a), isTrue);
  });

  test('every message type round-trips with its version and fields', () {
    final SplitTensor spec = ReferenceModel.specTensor();
    final SplitTensor pref = SplitTensor(
      <int>[2, kRefDim],
      Float32List.fromList(List<double>.generate(2 * kRefDim, (int i) => i / 7)),
    );
    final List<SplitMessage> messages = <SplitMessage>[
      SplitMessage.prepare(
        sessionId: session,
        seq: 0,
        modelHash: 'm',
        tokenizerHash: 't',
        layerCut: 2,
        tensor: spec,
        maxTokens: 4,
      ),
      SplitMessage.ready(
        sessionId: session,
        seq: 0,
        modelHash: 'm',
        tokenizerHash: 't',
        layerCut: 2,
        totalLayers: 4,
        tensor: spec,
      ),
      SplitMessage.prefill(sessionId: session, seq: 1, tensor: pref),
      SplitMessage.step(
        sessionId: session,
        seq: 2,
        pos: 1,
        tensor: SplitTensor(<int>[kRefDim], Float32List(kRefDim)),
      ),
      SplitMessage.token(
        sessionId: session,
        seq: 1,
        token: 3,
        pos: 0,
        done: false,
      ),
      SplitMessage.abort(sessionId: session, seq: 3, reason: 'timeout'),
      SplitMessage.error(
        sessionId: session,
        seq: 2,
        code: SplitErrorCode.modelMismatch,
      ),
      SplitMessage.health(sessionId: session, seq: 0, nonce: 'n1', reply: true),
    ];
    for (final SplitMessage msg in messages) {
      final SplitMessage back = SplitMessage.fromJson(
        jsonDecode(jsonEncode(msg.toJson())) as Map<String, dynamic>,
      );
      expect(back.type, msg.type);
      expect(back.sessionId, msg.sessionId);
      expect(back.seq, msg.seq);
      expect(back.pos, msg.pos);
      expect(back.token, msg.token);
      expect(back.code, msg.code);
      expect(back.nonce, msg.nonce);
    }
  });

  test('32-bit floats survive a tensor round-trip and other types fail', () {
    final SplitTensor tensor = SplitTensor(
      <int>[3],
      Float32List.fromList(<double>[0.1, -2.5, 3.25]),
    );
    final SplitTensor back = SplitTensor.fromJson(tensor.toJson());
    expect(back.shape, <int>[3]);
    expect(back.values[0], closeTo(0.1, 1e-6));
    expect(back.values[1], -2.5);
    expect(back.values[2], 3.25);
    expect(
      () => SplitTensor.fromJson(<String, dynamic>{
        'shape': <int>[3],
        'type': 'f64',
        'data': base64Encode(List<int>.filled(24, 0)),
      }),
      throwsA(
        isA<SplitProtocolException>().having(
          (SplitProtocolException e) => e.code,
          'code',
          SplitErrorCode.tensorMismatch,
        ),
      ),
    );
    expect(
      () => SplitTensor.fromJson(<String, dynamic>{
        'shape': <int>[3],
        'type': 'f32',
        'data': base64Encode(List<int>.filled(4, 0)),
      }),
      throwsA(isA<SplitProtocolException>()),
    );
  });

  test('tensor caps refuse oversized shapes and data', () {
    final SplitTensor tooMany = SplitTensor(<int>[4], Float32List(4));
    final Map<String, dynamic> json = tooMany.toJson();
    json['shape'] = <int>[kSplitMaxTensorElements + 1];
    expect(
      () => SplitTensor.fromJson(json),
      throwsA(
        isA<SplitProtocolException>().having(
          (SplitProtocolException e) => e.code,
          'code',
          SplitErrorCode.badMessage,
        ),
      ),
    );
    expect(
      () => SplitTensor(<int>[2, kSplitMaxTensorElements], Float32List(2 * kSplitMaxTensorElements)),
      throwsA(isA<SplitProtocolException>()),
    );
  });

  test('bad version, unknown type and bad session are refused', () {
    Map<String, dynamic> base() => SplitMessage.health(
      sessionId: session,
      seq: 0,
      nonce: 'x',
    ).toJson();
    expect(
      () => SplitMessage.fromJson(base()..['v'] = 2),
      throwsA(
        isA<SplitProtocolException>().having(
          (SplitProtocolException e) => e.code,
          'code',
          SplitErrorCode.unsupportedVersion,
        ),
      ),
    );
    expect(
      () => SplitMessage.fromJson(base()..['type'] = 'split.nope'),
      throwsA(
        isA<SplitProtocolException>().having(
          (SplitProtocolException e) => e.code,
          'code',
          SplitErrorCode.unknownType,
        ),
      ),
    );
    expect(
      () => SplitMessage.fromJson(base()..['session'] = 'short'),
      throwsA(isA<SplitProtocolException>()),
    );
    expect(
      () => SplitMessage.fromJson(base()..['seq'] = -1),
      throwsA(isA<SplitProtocolException>()),
    );
  });

  test('the envelope seals a frame and refuses plaintext or a wrong key', () async {
    final SplitMessage msg = SplitMessage.health(
      sessionId: session,
      seq: 0,
      nonce: 'nonce',
    );
    final Uint8List body = await SplitWire.seal(msg, key);
    expect(utf8.decode(body), contains('"enc"'));
    expect(utf8.decode(body), isNot(contains('split.health')));
    final SplitMessage opened = await SplitWire.open(body, key);
    expect(opened.type, SplitMessageType.health);
    expect(opened.nonce, 'nonce');

    // Plaintext: the message in the clear, no enc field.
    final Uint8List plain = Uint8List.fromList(utf8.encode(jsonEncode(msg.toJson())));
    expect(
      () => SplitWire.open(plain, key),
      throwsA(
        isA<SplitProtocolException>().having(
          (SplitProtocolException e) => e.code,
          'code',
          SplitErrorCode.plaintextRejected,
        ),
      ),
    );

    // Wrong key (unpaired device): authentication fails.
    final List<int> otherKey = List<int>.generate(32, (int i) => i + 100);
    expect(
      () => SplitWire.open(body, otherKey),
      throwsA(
        isA<SplitProtocolException>().having(
          (SplitProtocolException e) => e.code,
          'code',
          SplitErrorCode.authFailed,
        ),
      ),
    );
  });

  test('frame decoder enforces the size cap before allocating a body', () {
    final SplitFrameDecoder decoder = SplitFrameDecoder();
    final Uint8List header = Uint8List(4);
    ByteData.sublistView(header).setUint32(0, kSplitMaxFrameBytes + 1);
    decoder.add(header);
    expect(
      () => decoder.takeFrame(),
      throwsA(
        isA<SplitProtocolException>().having(
          (SplitProtocolException e) => e.code,
          'code',
          SplitErrorCode.oversizedFrame,
        ),
      ),
    );

    final SplitFrameDecoder flood = SplitFrameDecoder();
    expect(
      () => flood.add(List<int>.filled(kSplitMaxFrameBytes + 5, 1)),
      throwsA(
        isA<SplitProtocolException>().having(
          (SplitProtocolException e) => e.code,
          'code',
          SplitErrorCode.oversizedFrame,
        ),
      ),
    );
  });

  test('frame decoder splits partial and back-to-back frames', () {
    final SplitFrameDecoder decoder = SplitFrameDecoder();
    final Uint8List frame = SplitWire.encodeFrameBody(
      Uint8List.fromList(utf8.encode('hello')),
    );
    decoder.add(frame.sublist(0, 3));
    expect(decoder.takeFrame(), isNull);
    decoder.add(<int>[...frame.sublist(3), ...frame]);
    expect(utf8.decode(decoder.takeFrame()!), 'hello');
    expect(utf8.decode(decoder.takeFrame()!), 'hello');
    expect(decoder.takeFrame(), isNull);
  });

  test('real Llama prefill shape up to 64x2048 crosses the frame cap', () async {
    final Float32List flat = Float32List(kRealMaxPromptTokens * kRealHiddenDim);
    flat[0] = 1.5;
    flat[flat.length - 1] = -2.25;
    final SplitMessage msg = SplitMessage.prefill(
      sessionId: session,
      seq: 1,
      tensor: SplitTensor(
        <int>[kRealMaxPromptTokens, kRealHiddenDim],
        flat,
      ),
    );
    final Uint8List body = await SplitWire.seal(msg, key);
    expect(body.length, lessThanOrEqualTo(kSplitMaxFrameBytes));
    final SplitMessage back = await SplitWire.open(body, key);
    expect(back.tensor!.shape, <int>[64, 2048]);
    expect(back.tensor!.values.length, kRealMaxPromptTokens * kRealHiddenDim);
    expect(back.tensor!.values.first, 1.5);
    expect(back.tensor!.values.last, -2.25);
  });

  test('real context positions up to 1024 parse and higher is refused', () {
    final SplitMessage step = SplitMessage.step(
      sessionId: session,
      seq: 1,
      pos: 512,
      tensor: SplitTensor(
        <int>[kRealHiddenDim],
        Float32List(kRealHiddenDim),
      ),
    );
    final SplitMessage stepBack = SplitMessage.fromJson(
      jsonDecode(jsonEncode(step.toJson())) as Map<String, dynamic>,
    );
    expect(stepBack.pos, 512);
    final Map<String, dynamic> badStep = step.toJson();
    badStep['pos'] = kSplitMaxPos + 1;
    expect(
      () => SplitMessage.fromJson(badStep),
      throwsA(isA<SplitProtocolException>()),
    );
    final SplitMessage token = SplitMessage.token(
      sessionId: session,
      seq: 2,
      token: 1234,
      pos: 100,
      done: false,
    );
    final SplitMessage tokenBack = SplitMessage.fromJson(
      jsonDecode(jsonEncode(token.toJson())) as Map<String, dynamic>,
    );
    expect(tokenBack.pos, 100);
    final Map<String, dynamic> badToken = token.toJson();
    badToken['pos'] = kSplitMaxPos + 1;
    expect(
      () => SplitMessage.fromJson(badToken),
      throwsA(isA<SplitProtocolException>()),
    );
    expect(
      () => SplitTensor(
        <int>[kRealMaxPromptTokens + 1, kRealHiddenDim],
        Float32List((kRealMaxPromptTokens + 1) * kRealHiddenDim),
      ),
      throwsA(isA<SplitProtocolException>()),
    );
  });

  test('oversized message bodies are refused before sealing', () async {
    final SplitMessage msg = SplitMessage.error(
      sessionId: session,
      seq: 0,
      code: 'x',
      message: 'm' * (kSplitMaxFrameBytes + 10),
    );
    expect(
      () => SplitWire.seal(msg, key),
      throwsA(isA<SplitProtocolException>()),
    );
  });
}
