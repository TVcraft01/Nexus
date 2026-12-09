// First run: the app opens on the grid of jobs.
//
// The rule changed with the reshape. Nexus is a task helper, and the model is
// optional, so a fresh install must not meet a download before it meets the
// app. The first-run screen that offered a 469 MB or 771 MB model is gone from
// the boot path; the model lives in Settings, and this file now owns the two
// claims that replaced it:
//
//   1. A device that has never been opened lands on the grid, with no download
//      prompt and no model size anywhere on screen.
//   2. The visit is recorded, so no later build can use an absent flag to bring
//      a first-run gate back.
//
// What is deliberately not here: which model suits which phone. That decision
// belongs to Settings now (test/main_ui_test.dart drives the download rows), so
// asserting it here would pin a screen the user no longer meets first.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/onboarding.dart';
import 'package:nexus/main_ui.dart' show NexusUiApp;
import 'package:nexus/ui/home_grid.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _pumpFreshApp(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1170, 2532);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(const NexusUiApp());
  await tester.pumpAndSettle();
}

void main() {
  tearDown(() => Onboarding.debugOverride = null);

  testWidgets('a first run opens the grid, and offers no download', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    // The real preference, not the test seam: the point is what a device that
    // has never been opened sees.
    Onboarding.debugOverride = null;

    await _pumpFreshApp(tester);

    expect(find.byKey(kNexusTileFiles), findsOneWidget);
    expect(find.byKey(kNexusTileChat), findsOneWidget);
    expect(
      find.text('Everything here works with no model, no network and no '
          'account.'),
      findsOneWidget,
    );

    // The old first run, gone: no download button, no model names, no sizes.
    expect(find.text('Download Recommended AI'), findsNothing);
    expect(find.textContaining('469 MB'), findsNothing);
    expect(find.textContaining('771 MB'), findsNothing);
    expect(find.textContaining('Qwen'), findsNothing);

    // And it is not a wall: the chat is a tile, and the app is usable now.
    expect(find.text('Message Nexus'), findsNothing);
    await tester.tap(find.byKey(kNexusTileChat));
    await tester.pumpAndSettle();
    expect(find.text('Message Nexus'), findsOneWidget);
  });

  testWidgets('the visit is recorded, once', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    Onboarding.debugOverride = null;

    await _pumpFreshApp(tester);
    await tester.pumpAndSettle();

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getBool(Onboarding.key),
      isTrue,
      reason: 'the flag now means "opened", not "offered a model"',
    );
  });

  testWidgets('a device that has been opened lands on the same grid', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      Onboarding.key: true,
    });
    Onboarding.debugOverride = null;

    await _pumpFreshApp(tester);

    expect(find.byKey(kNexusTileFiles), findsOneWidget);
    expect(find.text('Download Recommended AI'), findsNothing);
    final IndexedStack stack = tester.widget<IndexedStack>(
      find.byType(IndexedStack),
    );
    expect(stack.index, 0, reason: 'Home is page 0 on every launch');
  });
}
