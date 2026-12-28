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
    mesh.chatSyncActiveConversation = _activeConversation;
    mesh.chatSyncPendingConversations = _pendingConversations;
    mesh.onChatSyncReceived = _received;
    _subscription = chat.localChanges.listen(_schedule);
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

  StreamSubscription<String>? _subscription;
  Timer? _timer;
  bool _disposed = false;
  final Set<String> _dirty = <String>{};

  Map<String, dynamic> _snapshot(String sessionId) =>
      chat.exportSyncState(sessionId: sessionId);

  String? _activeConversation() => chat.activeSessionId;

  List<String> _pendingConversations() => _dirty.toList();

  Future<void> _received(String from, Map<String, dynamic> state) async {
    // Drop malformed or oversized frames before touching memory or disk. A
    // valid frame that changes nothing (an already-known tombstone) is still
    // accepted; the mesh's stale-tombstone resend handles that case.
    if (!ChatLog.isSafeSyncPayload(state)) {
      throw const FormatException('invalid chat sync payload');
    }
    chat.applySyncState(state);
  }

  void _schedule(String sessionId) {
    if (_disposed || sessionId.isEmpty) return;
    if (_dirty.length >= 256 && !_dirty.contains(sessionId)) {
      _dirty.remove(_dirty.first);
    }
    _dirty.add(sessionId);
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 150), () {
      _timer = null;
      if (!_disposed) unawaited(_pushDirty());
    });
  }

  Future<void> _pushDirty() async {
    final String? active = chat.activeSessionId;
    final Set<String> ids = <String>{..._dirty};
    if (active != null && active.isNotEmpty) ids.add(active);
    for (final String id in ids) {
      final bool sent = await mesh.pushChatSync(sessionId: id);
      if (sent) _dirty.remove(id);
    }
  }

  /// Sends any pending edit now. Used by tests and on app resume.
  Future<void> flush() async {
    _timer?.cancel();
    _timer = null;
    await _pushDirty();
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    unawaited(_subscription?.cancel());
    _subscription = null;
    if (identical(_installed, this)) _installed = null;
    mesh.chatSyncSnapshot = null;
    mesh.chatSyncActiveConversation = null;
    mesh.chatSyncPendingConversations = null;
    mesh.onChatSyncReceived = null;
  }
}
