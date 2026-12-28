// Round 58 Job 1.2: the local erase is a real Settings button, behind a clear
// warning, and it removes every Nexus-owned trace while unrelated user files
// stay where they are.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:nexus/core/attachments.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/device_capabilities.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/memory_service.dart';
import 'package:nexus/core/onboarding.dart';
import 'package:nexus/core/profile.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/core/system_prompt.dart';
import 'package:nexus/core/voiceprint.dart';
import 'package:nexus/main_ui.dart'
    show
        kNexusConfirmAction,
        kNexusEraseLocalData,
        kNexusEraseLocalDataRow,
        kNexusEraseLocalDataTitle,
        SettingsTab;
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/ui/theme.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider({required this.support, required this.documents});
  final String support;
  final String documents;

  @override
  Future<String?> getApplicationSupportPath() async => support;

  @override
  Future<String?> getApplicationDocumentsPath() async => documents;
}

class _StubSystemPrompt extends SystemPrompt {
  _StubSystemPrompt(String initial) : super(initial: initial);

  @override
  Future<void> clear() async {}
}

void _seedDir(String path, [String body = 'data']) {
  final File file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(body);
}

Future<void> _pumpSettings(WidgetTester tester) async {
  tester.view.physicalSize = const Size(500, 1500);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildNexusTheme(brightness: Brightness.light),
      home: Scaffold(
        body: SettingsTab(darkMode: false, onDarkModeChanged: (_) {}),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
  final Finder row = find.byKey(kNexusEraseLocalData);
  await tester.scrollUntilVisible(
    row,
    300,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pump();
  expect(row, findsOneWidget);
}

Future<void> _waitUntil(WidgetTester tester, bool Function() done) async {
  for (int i = 0; i < 80; i++) {
    if (done()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump();
  }
}

void main() {
  setUpAll(() => GoogleFonts.config.allowRuntimeFetching = false);

  testWidgets('fresh install erases all Nexus local data from Settings, keeping user files',
      (tester) async {
    DeviceCapabilities.override = () => const DeviceCapabilities(
      platformOverride: TargetPlatform.android,
      ramBytes: 8 * 1024 * 1024 * 1024,
    );
    addTearDown(() => DeviceCapabilities.override = null);

    final Directory base = Directory.systemTemp.createTempSync('r58_erase_ui_');
    addTearDown(() {
      if (base.existsSync()) base.deleteSync(recursive: true);
    });
    final Directory support = Directory('${base.path}/app-support');
    final Directory docs = Directory('${base.path}/app-documents');
    support.createSync(recursive: true);
    docs.createSync(recursive: true);
    // google_fonts keeps its cached Inter files in the app support folder. The
    // shell's text styles ask for them on first paint; copy the cache when it
    // exists so the test renders without a network or the real app folder.
    final Directory fontCache = Directory(
      '${Platform.environment['HOME'] ?? ''}/.local/share/dev.nexus.nexus',
    );
    if (fontCache.existsSync()) {
      for (final FileSystemEntity entity in fontCache.listSync()) {
        final String name = entity.path.split(Platform.pathSeparator).last;
        if (entity is File && name.startsWith('Inter_') && name.endsWith('.ttf')) {
          entity.copySync('${support.path}/$name');
        }
      }
    }
    final PathProviderPlatform oldProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProvider(
      support: support.path,
      documents: docs.path,
    );
    addTearDown(() => PathProviderPlatform.instance = oldProvider);

    // Everything a used install leaves behind, plus user files outside Nexus.
    _seedDir('${support.path}/nexus/state.json', '{"paired":[{"id":"x"}]}');
    _seedDir('${support.path}/nexus/identity.seed', 'seed');
    _seedDir('${support.path}/nexus/tls/link.key', 'private key');
    _seedDir('${support.path}/models/model.gguf.part', 'part');
    _seedDir('${support.path}/updates/app.apk', 'apk');
    _seedDir('${support.path}/shared_preferences.json', '{"flutter.x":1}');
    _seedDir('${support.path}/agents.json', '[]');
    _seedDir('${support.path}/agent-runs.jsonl', 'run');
    _seedDir('${docs.path}/nexus/nexus_chats.json', 'chat');
    _seedDir('${docs.path}/nexus/nexus_memory.json', 'fact');
    _seedDir('${docs.path}/attachments/photo.jpg', 'photo');
    _seedDir('${docs.path}/received/note.txt', 'note');
    _seedDir('${docs.path}/outbox/copy.txt', 'copy');
    _seedDir('${docs.path}/assistant_log.jsonl', 'question');
    _seedDir('${docs.path}/assistant_log.jsonl.1', 'old question');
    _seedDir('${docs.path}/nexus.log', 'log');
    _seedDir('${docs.path}/model.gguf', 'weights');
    _seedDir('${docs.path}/model.gguf.verified.1.abc', 'snapshot');
    final File keepDocs = File('${docs.path}/keep.txt')..writeAsStringSync('my notes');
    final File keepPhotos =
        File('${docs.path}/Photos/holiday.jpg')
          ..createSync(recursive: true)
          ..writeAsStringSync('my photo');
    final File keepSupport = File('${support.path}/keep-user.txt')
      ..writeAsStringSync('not nexus');
    final File keepOutside = File('${base.path}/keep-outside.txt')
      ..writeAsStringSync('outside');

    final MemorySecretStore secrets = MemorySecretStore(<String, String>{
      SecureSecrets.keyPairToken: 'pair-token',
      SecureSecrets.keyBridgeToken: 'bridge-token',
      SecureSecrets.keyVoiceprint: jsonEncode(
        Voiceprint(
          embedding: List<double>.generate(
            kVoiceprintDimensions,
            (int i) => i == 0 ? 1.0 : 0.0,
          ),
        ).toJson(),
      ),
      SecureSecrets.keyPeerTransferTokens: '{"peer":"token"}',
      SecureSecrets.keyPeerPairingSecrets: '{"peer":"secret"}',
    });
    SecureSecrets.setStoreForTesting(secrets);
    addTearDown(() => SecureSecrets.setStoreForTesting(null));
    SharedPreferences.setMockInitialValues(<String, Object>{
      'has_onboarded': true,
      'nexus.profile.onboarded': true,
      'nexus.profile.userName': 'Sam',
      'nexus.profile.assistantName': 'Atlas',
      'on_device_model': 'llama',
      'nexus.system.prompt': 'Always answer in French.',
      'chat_sessions': 'legacy chat',
      Voiceprint.storeKey: 'legacy voiceprint',
    });
    expect(await Voiceprint.load(), isNotNull);
    expect((await SharedPrefsProfileStore().read()).onboarded, isTrue);

    final ChatLog chat = ChatLog(store: MemoryChatLogStore());
    await chat.attach();
    chat.save(const <ChatEntry>[ChatEntry('private chat', mine: true)]);
    ChatLog.override = () => chat;
    final MemoryService memory =
        MemoryService(store: MemoryMemoryStore());
    await memory.remember('My name is Sam');
    MemoryService.override = () => memory;
    AttachmentStore.override = () =>
        AttachmentStore(directory: () async => null);
    SystemPrompt.override = () => _StubSystemPrompt('Always answer in French.');
    addTearDown(() {
      ChatLog.override = null;
      ChatLog.debugReset();
      MemoryService.override = null;
      MemoryService.debugReset();
      AttachmentStore.override = null;
      SystemPrompt.override = null;
      SystemPrompt.debugReset();
    });

    await _pumpSettings(tester);
    expect(find.text(kNexusEraseLocalDataRow), findsOneWidget);

    // First open the warning and refuse: nothing may change.
    await tester.tap(find.byKey(kNexusEraseLocalData));
    await tester.pumpAndSettle();
    expect(find.text(kNexusEraseLocalDataTitle), findsOneWidget);
    expect(find.textContaining('every Nexus key, token, chat, voiceprint'), findsOneWidget);
    expect(find.textContaining('Unrelated files outside the Nexus folder stay'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(File('${support.path}/nexus/state.json').existsSync(), isTrue);
    expect(await secrets.read(SecureSecrets.keyPairToken), 'pair-token');
    expect(await Onboarding.isDone(), isTrue);

    // Now confirm: all Nexus data goes, and the UI stays up.
    await tester.tap(find.byKey(kNexusEraseLocalData));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(kNexusConfirmAction));
    await _waitUntil(
      tester,
      () => find
          .text('All local Nexus data erased. Restart Nexus to set up again.')
          .evaluate()
          .isNotEmpty,
    );
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(SettingsTab), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(
      find.text('All local Nexus data erased. Restart Nexus to set up again.'),
      findsOneWidget,
    );
    for (final String key in <String>[
      SecureSecrets.keyPairToken,
      SecureSecrets.keyBridgeToken,
      SecureSecrets.keyVoiceprint,
      SecureSecrets.keyPeerTransferTokens,
      SecureSecrets.keyPeerPairingSecrets,
    ]) {
      expect(await secrets.read(key), isNull, reason: 'secret left: $key');
    }
    expect(secrets.values, isEmpty);
    expect(await Voiceprint.load(), isNull);
    expect(await Onboarding.isDone(), isFalse);
    final UserProfile profile = await SharedPrefsProfileStore().read();
    expect(profile.onboarded, isFalse);
    expect(profile.userName, isNull);
    expect(profile.assistantName, 'Nexus');
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('on_device_model'), isNull);
    expect(prefs.getString(SystemPrompt.key), isNull);
    expect(prefs.getString('chat_sessions'), isNull);

    for (final String gone in <String>[
      '${support.path}/nexus',
      '${support.path}/models',
      '${support.path}/updates',
      '${support.path}/shared_preferences.json',
      '${support.path}/agents.json',
      '${support.path}/agent-runs.jsonl',
      '${docs.path}/nexus',
      '${docs.path}/attachments',
      '${docs.path}/received',
      '${docs.path}/outbox',
      '${docs.path}/assistant_log.jsonl',
      '${docs.path}/assistant_log.jsonl.1',
      '${docs.path}/nexus.log',
      '${docs.path}/model.gguf',
      '${docs.path}/model.gguf.verified.1.abc',
    ]) {
      expect(
        FileSystemEntity.typeSync(gone, followLinks: false),
        FileSystemEntityType.notFound,
        reason: 'erase left $gone',
      );
    }
    expect(keepDocs.readAsStringSync(), 'my notes');
    expect(keepPhotos.readAsStringSync(), 'my photo');
    expect(keepSupport.readAsStringSync(), 'not nexus');
    expect(keepOutside.readAsStringSync(), 'outside');
    expect(chat.sessionCount, 0);
    expect(memory.length, 0);

    // Let the snackbar and any font callback finish before the tree is torn
    // down, so the test ends with no pending frame callbacks.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 150)),
    );
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  testWidgets('the old Privacy page button still works beside the full erase',
      (tester) async {
    tester.view.physicalSize = const Size(500, 1500);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final Directory base = Directory.systemTemp.createTempSync('r58_erase_keep_');
    addTearDown(() {
      if (base.existsSync()) base.deleteSync(recursive: true);
    });
    final NexusStore store = NexusStore(explicitPath: '${base.path}/state.json');
    final MeshService mesh = MeshService(
      identity: DeviceInfo(id: 'r58-settings', name: 'R58 PC', platform: 'linux'),
      store: store,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexusTheme(brightness: Brightness.light),
        home: Scaffold(
          body: SettingsTab(
            mesh: mesh,
            darkMode: false,
            onDarkModeChanged: (_) {},
          ),
        ),
      ),
    );
    await tester.pump();
    final Finder row = find.byKey(kNexusEraseLocalData);
    await tester.scrollUntilVisible(
      row,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(row);
    await tester.pump();
    expect(row, findsOneWidget);
    await tester.tap(find.byKey(kNexusEraseLocalData));
    await tester.pumpAndSettle();
    expect(find.text(kNexusEraseLocalDataTitle), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.runAsync(mesh.stop);
  });
}
