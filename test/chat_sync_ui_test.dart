// The chat sync screen pieces: the per-chat settings sheet and the Settings
// switch. Both drive the real ChatLog and NexusStore rather than a mock UI.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/main_ui.dart'
    show
        NexusTheme,
        SettingsTab,
        kNexusChatIncognitoSwitch,
        kNexusChatLocalOnlySwitch,
        kNexusChatSyncToggle,
        showChatSettingsSheet;
import 'package:nexus/mesh/chat_sync_bridge.dart';
import 'package:nexus/mesh/mesh_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory tmp;
  late NexusStore store;
  late MeshService mesh;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tmp = await Directory.systemTemp.createTemp('nexus-chat-sync-ui-');
    store = NexusStore(explicitPath: '${tmp.path}/store.json');
    await store.save();
    mesh = MeshService(
      identity: DeviceInfo(
        id: 'ui-pc',
        name: 'Study PC',
        platform: 'linux',
      ),
      store: store,
      connectTimeout: const Duration(milliseconds: 10),
    );
  });

  tearDown(() async {
    ChatLog.override = null;
    ChatLog.debugReset();
    ChatSyncBridge.enabled.value = true;
    await mesh.stop();
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  testWidgets('chat settings sheet toggles local-only and incognito', (
    tester,
  ) async {
    final ChatLog chat = ChatLog(store: MemoryChatLogStore());
    chat.save(const <ChatEntry>[ChatEntry('Hello', mine: true)]);
    final String id = chat.activeSessionId!;
    ChatLog.override = () => chat;

    await tester.pumpWidget(
      MaterialApp(
        theme: NexusTheme.light(),
        home: Scaffold(
          body: Builder(
            builder: (BuildContext context) => Center(
              child: TextButton(
                key: const ValueKey<String>('open-chat-settings'),
                onPressed: () =>
                    showChatSettingsSheet(context, sessionId: id),
                child: const Text('Open chat settings'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey<String>('open-chat-settings')),
    );
    await tester.pumpAndSettle();

    expect(find.text('Chat settings'), findsOneWidget);
    expect(find.text('Keep this chat on this device only'), findsOneWidget);
    expect(find.text('Incognito chat'), findsOneWidget);

    await tester.tap(find.byKey(kNexusChatLocalOnlySwitch));
    await tester.pumpAndSettle();
    expect(chat.activeSession!.localOnly, isTrue);
    expect(
      find.textContaining('Kept on this device only'),
      findsOneWidget,
    );

    await tester.tap(find.byKey(kNexusChatIncognitoSwitch));
    await tester.pumpAndSettle();
    expect(chat.activeSession!.incognito, isTrue);
    expect(
      find.textContaining('Incognito — never syncs'),
      findsOneWidget,
    );
  });

  testWidgets('Settings has a Chat sync switch that changes the store', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 1800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: NexusTheme.light(),
        home: Scaffold(
          body: SettingsTab(
            darkMode: false,
            onDarkModeChanged: (bool _) {},
            mesh: mesh,
          ),
        ),
      ),
    );
    await tester.pump();

    final Finder row = find.byKey(kNexusChatSyncToggle);
    await tester.scrollUntilVisible(
      row,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(row);
    await tester.pump();
    expect(find.text('Chat sync'), findsOneWidget);
    expect(
      find.textContaining('Messages, answers, titles, pins and deletes sync.'),
      findsOneWidget,
    );
    expect(store.chatSyncEnabled, isTrue);

    await tester.tap(row);
    await tester.pump();
    expect(store.chatSyncEnabled, isFalse);
    expect(ChatSyncBridge.enabled.value, isFalse);

    await tester.tap(row);
    await tester.pump();
    expect(store.chatSyncEnabled, isTrue);
    expect(ChatSyncBridge.enabled.value, isTrue);
  });
}
