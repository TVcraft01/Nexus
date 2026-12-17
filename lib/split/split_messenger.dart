// The transport seam between the split state machines and iroh.
//
// The coordinator and the stage exchange [SplitMessage]s only. In the app the
// messenger is [SecureSplitMessenger], which uses one iroh bidirectional stream
// (on the shared endpoint and the split ALPN) and seals every frame with the
// pair's split key. Tests replace it with an in-memory pair, so no test needs a
// native library or a socket.
library;

import 'dart:async';
import 'dart:typed_data';

import '../mesh/iroh_link.dart' show IrohPipe;
import 'split_protocol.dart';

/// One authenticated connection for the split state machines.
abstract class SplitMessenger {
  Stream<SplitMessage> get incoming;

  Future<void> send(SplitMessage message);

  Future<void> close();

  /// Bytes handed to the transport so far (sealed frames, before stream
  /// framing). Used for local-only "bytes per token" measurements.
  int get bytesTx => 0;

  int get bytesRx => 0;
}

/// A [SplitMessenger] over one iroh pipe, sealed with the pair's split key.
///
/// Wire-level refusals — a plaintext frame, an oversized frame, a frame sealed
/// with another key — surface as errors on [incoming] and close the pipe. The
/// machine above never sees an unauthenticated message.
class SecureSplitMessenger implements SplitMessenger {
  SecureSplitMessenger({required IrohPipe pipe, required List<int> key})
    : _pipe = pipe,
      _key = Uint8List.fromList(key) {
    _sub = _pipe.incoming.listen(
      _onChunk,
      onError: (Object error) => _fail(SplitProtocolException(SplitErrorCode.disconnected)),
      onDone: _onDone,
      cancelOnError: false,
    );
  }

  final IrohPipe _pipe;
  final Uint8List _key;
  final SplitFrameDecoder _decoder = SplitFrameDecoder();
  final StreamController<SplitMessage> _in = StreamController<SplitMessage>();
  late final StreamSubscription<List<int>> _sub;
  int _bytesTx = 0;
  int _bytesRx = 0;
  bool _closed = false;

  @override
  Stream<SplitMessage> get incoming => _in.stream;

  @override
  int get bytesTx => _bytesTx;

  @override
  int get bytesRx => _bytesRx;

  @override
  Future<void> send(SplitMessage message) async {
    if (_closed) {
      throw const SplitProtocolException(SplitErrorCode.disconnected);
    }
    final Uint8List body = await SplitWire.seal(message, _key);
    _bytesTx += body.length;
    final Uint8List frame = SplitWire.encodeFrameBody(body);
    try {
      await _pipe.write(frame);
    } catch (_) {
      _fail(const SplitProtocolException(SplitErrorCode.disconnected));
      rethrow;
    }
  }

  void _onChunk(List<int> chunk) {
    if (_closed) return;
    try {
      _decoder.add(chunk);
      while (true) {
        final Uint8List? body = _decoder.takeFrame();
        if (body == null) return;
        _bytesRx += body.length;
        unawaited(_open(body));
      }
    } on SplitProtocolException catch (error) {
      _fail(error);
    }
  }

  Future<void> _open(Uint8List body) async {
    if (_closed) return;
    try {
      final SplitMessage message = await SplitWire.open(body, _key);
      if (!_in.isClosed) _in.add(message);
    } on SplitProtocolException catch (error) {
      _fail(error);
    }
  }

  void _onDone() {
    if (_in.isClosed) return;
    _closed = true;
    unawaited(_in.close());
  }

  void _fail(SplitProtocolException error) {
    if (_closed) return;
    _closed = true;
    if (!_in.isClosed) {
      _in.addError(error);
      unawaited(_in.close());
    }
    unawaited(_pipe.close());
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _sub.cancel();
    if (!_in.isClosed) await _in.close();
    await _pipe.close();
  }
}
