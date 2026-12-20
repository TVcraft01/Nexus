// Tests for the Rust core bridge: engine preference, binary lookup, record
// framing, and a real sealed reference split through the compiled binary.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/crypto.dart' show deriveSplitKey;
import 'package:nexus/split/reference_model.dart';
import 'package:nexus/split/rust_core_bridge.dart';
import 'package:nexus/split/split_protocol.dart';

Future<List<SplitMessage>> _openChunks(
  List<int> key,
  List<int> bytes,
) async {
  final SplitFrameDecoder decoder = SplitFrameDecoder();
  decoder.add(bytes);
  final List<SplitMessage> out = <SplitMessage>[];
  while (true) {
    final Uint8List? body = decoder.takeFrame();
    if (body == null) break;
    out.add(await SplitWire.open(body, key));
  }
  return out;
}

void main() {
  test('engine preference reads only dart, rust and auto', () {
    expect(splitEnginePreferenceFromEnvironment(<String, String>{}),
        SplitEnginePreference.auto);
    expect(
      splitEnginePreferenceFromEnvironment(<String, String>{
        'NEXUS_SPLIT_ENGINE': 'dart',
      }),
      SplitEnginePreference.dart,
    );
    expect(
      splitEnginePreferenceFromEnvironment(<String, String>{
        'NEXUS_SPLIT_ENGINE': 'rust',
      }),
      SplitEnginePreference.rust,
    );
    expect(
      splitEnginePreferenceFromEnvironment(<String, String>{
        'NEXUS_SPLIT_ENGINE': 'anything',
      }),
      SplitEnginePreference.auto,
    );
  });

  test('binary lookup honours NEXUS_CORE_BIN and finds a sibling binary', () async {
    final Directory tmp = await Directory.systemTemp.createTemp('nexus_core_bin');
    addTearDown(() => tmp.delete(recursive: true));
    expect(
      resolveRustCoreBinary(
        environment: <String, String>{'NEXUS_CORE_BIN': '${tmp.path}/missing'},
        executablePath: '${tmp.path}/nexus',
        currentDirectory: tmp.path,
      ),
      isNull,
    );
    final File sibling = File('${tmp.path}/nexus-core');
    await sibling.writeAsString('#!/bin/sh\nexit 0\n');
    expect(
      resolveRustCoreBinary(
        environment: <String, String>{'NEXUS_CORE_BIN': sibling.path},
        executablePath: '${tmp.path}/nexus',
        currentDirectory: tmp.path,
      ),
      sibling.path,
    );
    expect(
      resolveRustCoreBinary(
        environment: <String, String>{},
        executablePath: '${tmp.path}/nexus',
        currentDirectory: tmp.path,
      ),
      sibling.path,
    );
  });

  test('record decoder splits partial and back-to-back records', () {
    final Uint8List one = Uint8List.fromList(<int>[
      0, 0, 0, 4, kRustRecordData, 1, 2, 3,
    ]);
    final RustCoreRecordDecoder decoder = RustCoreRecordDecoder();
    decoder.add(one.sublist(0, 3));
    expect(decoder.takeRecord(), isNull);
    decoder.add(<int>[...one.sublist(3), ...one]);
    final RustCoreRecord? first = decoder.takeRecord();
    expect(first, isNotNull);
    expect(first!.kind, kRustRecordData);
    expect(first.body, <int>[1, 2, 3]);
    expect(decoder.takeRecord()!.body, <int>[1, 2, 3]);
    expect(decoder.takeRecord(), isNull);
  });

  test('record decoder refuses oversized lengths', () {
    final RustCoreRecordDecoder decoder = RustCoreRecordDecoder();
    final Uint8List header = Uint8List(4);
    ByteData.sublistView(header).setUint32(0, kRustMaxRecordBytes + 1);
    decoder.add(header);
    expect(decoder.takeRecord, throwsFormatException);
  });

  test('real nexus-core bridge serves the sealed reference protocol', () async {
    final String? binary = resolveRustCoreBinary();
    if (binary == null) {
      markTestSkipped('nexus-core binary not built; run cargo build');
      return;
    }
    final RustCoreBridge bridge = await RustCoreBridge.start(
      binary: binary,
      init: const RustCoreInit(),
    );
    addTearDown(() async {
      await bridge.dispose();
      expect(bridge.isRunning, isFalse);
    });

    final List<int> key = await deriveSplitKey(
      pairingSecret: 'shared-secret',
      myId: 'phone-1',
      peerId: 'pc-1',
    );
    const int connId = 7;
    const String session = 'abcdefgh12345678';
    final ReferenceModel model = await ReferenceModel.load();

    bridge.sendOpen(connId, <RustCoreCandidate>[
      RustCoreCandidate(peerId: 'phone-1', key: key, allowed: true),
    ]);

    Future<RustCoreEvent> nextData() => bridge.events
        .firstWhere(
          (RustCoreEvent e) =>
              e.connectionId == connId && !e.closed && e.data != null,
        )
        .timeout(const Duration(seconds: 5));

    Future<void> send(SplitMessage message) async {
      final Uint8List frame = await SplitWire.sealFrame(message, key);
      bridge.sendData(connId, frame);
    }

    final Future<RustCoreEvent> readyEvent = nextData();
    await send(
      SplitMessage.prepare(
        sessionId: session,
        seq: 0,
        modelHash: model.modelHash,
        tokenizerHash: model.tokenizerHash,
        layerCut: kRefLayerCut,
        tensor: ReferenceModel.specTensor(),
        maxTokens: kRefMaxTokens,
      ),
    );
    final List<SplitMessage> ready = await _openChunks(
      key,
      (await readyEvent).data!,
    );
    expect(ready.single.type, SplitMessageType.ready);
    expect(ready.single.seq, 0);
    expect(ready.single.totalLayers, kRefTotalLayers);
    expect(ready.single.layerCut, kRefLayerCut);

    final List<Float32List> hidden = model.prefix.hiddenForPrompt(
      model.tokenize(kRefDefaultPrompt),
    );
    final Float32List flat = Float32List(hidden.length * kRefDim);
    for (int r = 0; r < hidden.length; r++) {
      flat.setRange(r * kRefDim, (r + 1) * kRefDim, hidden[r]);
    }
    final Future<RustCoreEvent> firstEvent = nextData();
    await send(
      SplitMessage.prefill(
        sessionId: session,
        seq: 1,
        tensor: SplitTensor(<int>[hidden.length, kRefDim], flat),
      ),
    );
    final SplitMessage first = (await _openChunks(
      key,
      (await firstEvent).data!,
    ))
        .single;
    expect(first.type, SplitMessageType.token);
    expect(first.seq, 1);
    expect(first.pos, 0);
    expect(first.token, isNotNull);

    // Revoke permission immediately before the next step: the Rust stage must
    // refuse that step with permission_revoked, not answer it.
    final Future<RustCoreEvent> refusedEvent = nextData();
    bridge.sendPermission(connId, 'phone-1', false);
    await send(
      SplitMessage.step(
        sessionId: session,
        seq: 2,
        pos: hidden.length,
        tensor: SplitTensor(<int>[kRefDim], Float32List(kRefDim)),
      ),
    );
    final SplitMessage refused = (await _openChunks(
      key,
      (await refusedEvent).data!,
    ))
        .single;
    expect(refused.type, SplitMessageType.error);
    expect(refused.code, SplitErrorCode.permissionRevoked);
  });
}
