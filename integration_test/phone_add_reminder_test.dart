// Fix 3, on the phone: "Add a reminder" puts the start of the sentence in the
// Chat field, gives that field the focus, and the keyboard comes up.
//
// The failure this covers is the one that needed a real phone to see: the words
// arrived in a field with no caret and no keyboard, so the next keystroke went
// nowhere. All three facts are asserted here — the words, the focus, and the
// keyboard's own inset, which is the only proof that the keyboard is really up.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:nexus/main_ui.dart' show kNexusComposerField;
import 'package:nexus/ui/home_grid.dart';

import 'phone_kit.dart';

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Add a reminder: the field holds the words, has the caret, and '
      'the keyboard is up', (WidgetTester tester) async {
    await launchNexus(tester);

    await tapCard(tester, kNexusTileReminders);
    await pumpUntil(tester, find.byKey(kNexusAddReminder));
    await settle(tester, frames: 4);

    await tester.tap(find.byKey(kNexusAddReminder));
    // The tab switch and the focus are two frames apart, and the focus has a
    // second look of its own; wait for the fact, not for a frame count.
    await pumpUntilTrue(
      tester,
      () {
        final Finder field = find.byKey(kNexusComposerField);
        if (field.evaluate().isEmpty) return false;
        final TextField widget = tester.widget<TextField>(field);
        return widget.focusNode?.hasFocus ?? false;
      },
      what: 'the Chat field never took the focus',
      timeout: const Duration(seconds: 20),
    );
    await settle(tester, frames: 10);

    // 1. Chat is the tab that is open.
    expect(
      selectedTab(tester),
      4,
      reason: 'Add a reminder did not switch to Chat',
    );

    // 2. The sentence is in the field, exactly as the sheet promised it.
    final TextField field = tester.widget<TextField>(
      find.byKey(kNexusComposerField),
    );
    expect(field.controller?.text, kReminderDraftStart);
    expect(
      field.controller?.selection.baseOffset,
      kReminderDraftStart.length,
      reason: 'the caret is not at the end of the words',
    );

    // 3. The field has the focus, so the next keystroke lands in it.
    expect(field.focusNode?.hasFocus, isTrue);

    // 4. The keyboard is up: the window's own inset, not the page's view of it.
    await pumpUntilTrue(
      tester,
      () => tester.view.viewInsets.bottom > 0,
      what: 'the keyboard never came up (view inset is 0)',
      timeout: const Duration(seconds: 20),
    );
    await settle(tester, frames: 4);
    await shot(binding, '05-reminder-draft-and-keyboard');
  });
}
