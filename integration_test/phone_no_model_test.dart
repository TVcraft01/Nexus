// Fix 4, on the phone: Chat with no model says so in plain words, offers the
// way to Settings, and does not put a red fault banner on the screen.
//
// The state is made deliberately, not borrowed from the phone: the model probe
// and the brain are pinned to "nothing can answer" through the seams the app
// already has for tests. That way the test proves the screen the fix is about,
// on a phone that may or may not have a model installed.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:nexus/core/ai_status.dart';
import 'package:nexus/core/local_ai_service.dart';
import 'package:nexus/core/on_device_ai_service.dart' show ModelNotFoundException;
import 'package:nexus/main_ui.dart'
    show
        kNexusChatNeedsModel,
        kNexusChooseModel,
        kNexusChooseModelLabel,
        kNexusErrorBubble,
        kNexusErrorInk;

import 'phone_kit.dart';

/// A brain with nothing behind it: every question ends the way an install with
/// no model and no PC does.
class _NoBrain implements LocalAiService {
  const _NoBrain();

  @override
  Future<String> generateResponse(String prompt) async =>
      throw const ModelNotFoundException();

  @override
  Stream<String> generateResponseStream(
    String prompt, {
    List<AiTurn> history = const <AiTurn>[],
  }) async* {
    throw const ModelNotFoundException();
  }
}

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Chat with no model: a grey sentence and a Settings button, no '
      'red banner', (WidgetTester tester) async {
    // Set before the shell is built, so the first probe already answers "none".
    AiStatus.debugProbeOverride = () async => const AiStatus(AiSource.none);
    LocalAiService.override = () => const _NoBrain();
    addTearDown(() {
      AiStatus.debugProbeOverride = null;
      LocalAiService.override = null;
    });

    await launchNexus(tester);
    await tapTab(tester, 'Chat');
    await pumpUntil(tester, find.byKey(kNexusChooseModel));
    await settle(tester, frames: 6);

    // 1. The sentence, in the empty screen's own voice.
    expect(find.text(kNexusChatNeedsModel), findsOneWidget);

    // 2. The one way out of it.
    expect(find.byKey(kNexusChooseModel), findsOneWidget);
    expect(find.text(kNexusChooseModelLabel), findsOneWidget);

    // 3. No red notice: nothing broke, one step is missing.
    expect(find.byKey(kNexusErrorBubble), findsNothing);
    final Text sentence = tester.widget<Text>(
      find.text(kNexusChatNeedsModel),
    );
    expect(
      sentence.style?.color,
      isNot(kNexusErrorInk),
      reason: 'the no-model sentence is painted in the failure colour',
    );
    await shot(binding, '06-chat-no-model');

    // 4. The button goes where it says it goes.
    await tester.tap(find.byKey(kNexusChooseModel));
    await pumpUntilTrue(
      tester,
      () => selectedTab(tester) == 3,
      what: 'the Settings button did not open Settings',
    );
    await settle(tester, frames: 6);
    await shot(binding, '07-chat-no-model-settings');
  });
}
