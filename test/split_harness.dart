// Shared in-memory transport for split lab tests. No sockets, no native iroh.
import 'dart:async';
import 'dart:convert';

import 'package:nexus/split/split_messenger.dart';
import 'package:nexus/split/split_protocol.dart';

/// One end of an in-memory split link. Messages are delivered asynchronously
/// so a test can observe ordering and timeout behaviour.
class MemoryMessenger implements SplitMessenger {
  MemoryMessenger();

  final StreamController<SplitMessage> _in = StreamController<SplitMessage>();
  MemoryMessenger? peer;
  final List<SplitMessage> sent = <SplitMessage>[];
  bool closed = false;

  /// When true, outgoing messages are recorded but never delivered.
  bool dropOutgoing = false;

  /// When set, called before a message is delivered to the peer.
  void Function(SplitMessage message)? onSend;

  int _bytesTx = 0;
  int _bytesRx = 0;

  @override
  Stream<SplitMessage> get incoming => _in.stream;

  @override
  int get bytesTx => _bytesTx;

  @override
  int get bytesRx => _bytesRx;

  @override
  Future<void> send(SplitMessage message) async {
    if (closed) {
      throw const SplitProtocolException(SplitErrorCode.disconnected);
    }
    sent.add(message);
    onSend?.call(message);
    final int size = utf8.encode(jsonEncode(message.toJson())).length;
    _bytesTx += size;
    final MemoryMessenger? target = peer;
    if (dropOutgoing || target == null || target.closed || target._in.isClosed) {
      return;
    }
    scheduleMicrotask(() {
      if (!target.closed && !target._in.isClosed) {
        target._bytesRx += size;
        target._in.add(message);
      }
    });
  }

  /// Injects a message as if the peer sent it, without going through send.
  void inject(SplitMessage message) {
    if (_in.isClosed) return;
    _bytesRx += utf8.encode(jsonEncode(message.toJson())).length;
    _in.add(message);
  }

  /// Simulates a transport drop: both directions end.
  Future<void> drop() async {
    await close();
    final MemoryMessenger? target = peer;
    if (target != null) await target.close();
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    if (!_in.isClosed) await _in.close();
  }

  static (MemoryMessenger, MemoryMessenger) pair() {
    final MemoryMessenger a = MemoryMessenger();
    final MemoryMessenger b = MemoryMessenger();
    a.peer = b;
    b.peer = a;
    return (a, b);
  }
}
