import 'dart:async';

import 'package:flutter/foundation.dart' show ValueNotifier;

import '../core/chat_log.dart';
import 'mesh_service.dart';

/// Connects the app's [ChatLog] to the mesh's chat-sync frames.
///
/// Local edits are debounced briefly so a question and its answer usually
/// travel together; remote merges do not echo back unless a device still has
/// an unsent revision. The mesh owns pairing, encryption and the mutual
/// per-device "Sync chats" permission check.
class ChatSyncBridge {
  ChatSyncBridge({required this.mesh, required this.chat}) {
    mesh.chatSyncSnapshot = _snapshot;
    mesh.onChatSyncReceived = _received;
    _subscription = chat.localChanges.listen((_) => _schedule());
  }

  static ChatSyncBridge? _installed;

  /// Mirrors the Settings → Chat sync switch so the chip in the chat updates
  /// the moment the switch changes.
  static final ValueNotifier<bool> enabled = ValueNotifier<bool>(true);

  /// Installs the app-wide bridge once at startup and kicks one initial send
  /// for any peer already online.
  static ChatSyncBridge install({
    required MeshService mesh,
    required ChatLog chat,
  }) {
    _installed?.dispose();
    final ChatSyncBridge bridge = ChatSyncBridge(mesh: mesh, chat: chat);
    _installed = bridge;
    enabled.value = mesh.store.chatSyncEnabled;
    unawaited(mesh.pushChatSync());
    return bridge;
  }

  final MeshService mesh;
  final ChatLog chat;

  StreamSubscription<void>? _subscription;
  Timer? _timer;
  bool _disposed = false;

  Map<String, dynamic> _snapshot() => chat.exportSyncState();

  Future<void> _received(String from, Map<String, dynamic> state) async {
    chat.applySyncState(state);
  }

  void _schedule() {
    if (_disposed) return;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 150), () {
      _timer = null;
      if (!_disposed) unawaited(mesh.pushChatSync());
    });
  }

  /// Sends any pending edit now. Used by tests and on app resume.
  Future<void> flush() async {
    _timer?.cancel();
    _timer = null;
    await mesh.pushChatSync();
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    unawaited(_subscription?.cancel());
    _subscription = null;
    if (identical(_installed, this)) _installed = null;
    mesh.chatSyncSnapshot = null;
    mesh.onChatSyncReceived = null;
  }
}
