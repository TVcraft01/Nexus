// The first-open "Teach Nexus your voice" prompt on Home.
//
// It is shown once on the phone: not after "Not now", not after the training
// flow is opened, and never when a voiceprint is already saved.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/device_capabilities.dart';
import 'package:nexus/core/voiceprint.dart';
import 'package:nexus/main_ui.dart' show HomeTab, NexusTheme;
import 'package:nexus/core/secret_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

const ValueKey<String> cardKey = ValueKey<String>('voice-prompt-card');
const ValueKey<String> trainKey = ValueKey<String>('voice-prompt-train');
const ValueKey<String> notNowKey = ValueKey<String>('voice-prompt-not-now');

Future<void> pumpHome(WidgetTester tester) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: NexusTheme.dark(),
      home: const Scaffold(body: HomeTab()),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SecureSecrets.setStoreForTesting(MemorySecretStore());
    ChatLog.debugReset();
    DeviceCapabilities.override = () =>
        const DeviceCapabilities(platformOverride: TargetPlatform.android);
  });

  tearDown(() {
    ChatLog.debugReset();
    SecureSecrets.setStoreForTesting(null);
    DeviceCapabilities.override = null;
  });

  testWidgets('first open shows the voice prompt on Home', (tester) async {
    await pumpHome(tester);

    expect(find.byKey(cardKey), findsOneWidget);
    expect(find.text('Teach Nexus your voice'), findsOneWidget);
    expect(find.text("Nexus wakes to your voice and no one else's."), findsOneWidget);
    expect(find.text('Say Nexus 5 times'), findsOneWidget);
    expect(find.text('Not now'), findsOneWidget);
    // The screen behind it is still there: the composer is not blocked.
    expect(find.byType(HomeTab), findsOneWidget);
  });

  testWidgets('"Not now" hides the prompt and it does not come back', (
    tester,
  ) async {
    await pumpHome(tester);
    expect(find.byKey(cardKey), findsOneWidget);

    await tester.tap(find.byKey(notNowKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byKey(cardKey), findsNothing);
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(VoicePrompt.key), isTrue);

    // A second open on the same phone does not show it again.
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpHome(tester);
    expect(find.byKey(cardKey), findsNothing);
  });

  testWidgets('opening training from the prompt hides it and remembers', (
    tester,
  ) async {
    await pumpHome(tester);
    expect(find.byKey(cardKey), findsOneWidget);

    await tester.tap(find.byKey(trainKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byKey(cardKey), findsNothing);
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(VoicePrompt.key), isTrue);

    // The existing training page opened.
    expect(find.textContaining('Nexus'), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpHome(tester);
    expect(find.byKey(cardKey), findsNothing);
  });

  testWidgets('a saved voiceprint means the prompt never shows', (tester) async {
    final Voiceprint saved = Voiceprint(
      embedding: List<double>.generate(
        kVoiceprintDimensions,
        (int i) => i == 0 ? 1.0 : 0.0,
      ),
    );
    SharedPreferences.setMockInitialValues(<String, Object>{
      Voiceprint.storeKey: jsonEncode(saved.toJson()),
    });

    await pumpHome(tester);

    expect(find.byKey(cardKey), findsNothing);
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(VoicePrompt.key), isTrue);
  });

  test('prompt flag and voiceprint rule', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    expect(await VoicePrompt.shouldShow(), isTrue);
    await VoicePrompt.complete();
    expect(await VoicePrompt.shouldShow(), isFalse);

    SharedPreferences.setMockInitialValues(<String, Object>{
      Voiceprint.storeKey: jsonEncode(
        Voiceprint(
          embedding: List<double>.generate(
            kVoiceprintDimensions,
            (int i) => i == 0 ? 1.0 : 0.0,
          ),
        ).toJson(),
      ),
    });
    expect(await VoicePrompt.shouldShow(), isFalse);
  });
}
