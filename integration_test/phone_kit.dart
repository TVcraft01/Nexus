// What every test that runs on the phone needs: start the real app, wait for a
// screen, and save a screenshot to the PC.
//
// These tests run inside the app, on the device, through `flutter drive` (see
// `tool/iphone_ui_tests.sh`). There is no widget-test sandbox here: the app
// starts with its own providers, its own store and its own mesh, so the screens
// are the ones a thumb gets. That is the point — a widget test's font is not the
// iPhone's font, and the card bug lived exactly in that difference.
//
// `pumpAndSettle` is deliberately not used. The real app keeps timers (the
// router's 15-second PC probe, the caret's blink, the splash fade), so a settle
// waits for a quiet that never comes. [settle] pumps a fixed number of frames
// instead, and [pumpUntil] waits for one thing with a deadline.
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/material.dart' show Key, Scrollable, Switch;
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:nexus/main.dart' as app;
import 'package:nexus/main_ui.dart'
    show
        NexusTabBar,
        kNexusDarkModeRow,
        kNexusFollowSystemRow,
        kNexusSettingsList,
        kNexusSplashFade,
        kNexusWelcomeSkip;
import 'package:nexus/ui/home_grid.dart' show NexusHomeGrid;

/// How many screenshots this run has handed to the driver.
int phoneShotsTaken = 0;

/// Pumps [frames] frames of [step] each.
///
/// Fixed, not "until quiet": see the note at the top of this file.
Future<void> settle(
  WidgetTester tester, {
  int frames = 8,
  Duration step = const Duration(milliseconds: 60),
}) async {
  for (int i = 0; i < frames; i++) {
    await tester.pump(step);
  }
}

/// Pumps until [finder] matches, or fails at [timeout] saying what was missing.
Future<void> pumpUntil(
  WidgetTester tester,
  Finder finder, {
  Duration timeout = const Duration(seconds: 30),
  String? why,
}) async {
  final DateTime deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 100));
    if (finder.evaluate().isNotEmpty) return;
  }
  fail(
    'after ${timeout.inSeconds}s, this was not on screen: '
    '${why ?? finder}',
  );
}

/// Pumps until a condition is true, or fails at [timeout] saying what it was.
Future<void> pumpUntilTrue(
  WidgetTester tester,
  bool Function() condition, {
  required String what,
  Duration timeout = const Duration(seconds: 15),
}) async {
  final DateTime deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 100));
    if (condition()) return;
  }
  fail('after ${timeout.inSeconds}s, $what');
}

/// Pumps until [finder] matches nothing, or fails at [timeout].
Future<void> pumpUntilGone(
  WidgetTester tester,
  Finder finder, {
  Duration timeout = const Duration(seconds: 15),
  String? why,
}) async {
  await pumpUntilTrue(
    tester,
    () => finder.evaluate().isEmpty,
    what: 'this was still on screen: ${why ?? finder}',
    timeout: timeout,
  );
}

/// Starts Nexus the way the icon does, and waits for the shell.
///
/// The first run of a fresh install opens the welcome page instead of the
/// shell. Skip is tapped there, so the tests do not depend on whether this
/// phone has been opened before.
Future<void> launchNexus(
  WidgetTester tester, {
  Duration timeout = const Duration(minutes: 2),
}) async {
  // `main` is `void`; it starts the services and calls runApp when they are
  // ready, so the wait below is the wait for the first frame.
  app.main();
  final DateTime deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 100));
    if (find.byType(NexusTabBar).evaluate().isNotEmpty) break;
    // The first launch of a fresh install opens the welcome page. Skip is
    // the way past it, and the shell is one tap behind it.
    if (find.byKey(kNexusWelcomeSkip).evaluate().isNotEmpty) {
      await tester.tap(find.byKey(kNexusWelcomeSkip));
    }
  }
  await pumpUntil(
    tester,
    find.byType(NexusTabBar),
    timeout: timeout,
    why: 'the shell did not open',
  );
  // The welcome page of a fresh install can arrive a frame after the bar does,
  // and it covers Home. A test that starts under it finds no Home card at all:
  // that is what "the Talk card is missing" looked like on a new simulator,
  // where the app had never been opened before. Look again, after the bar.
  for (int i = 0; i < 12; i++) {
    if (find.byKey(kNexusWelcomeSkip).evaluate().isNotEmpty) {
      await tester.tap(find.byKey(kNexusWelcomeSkip));
      await settle(tester, frames: 6);
      break;
    }
    await tester.pump(const Duration(milliseconds: 100));
  }
  await settle(tester, frames: 10);
  // The splash mark is a full-screen overlay over the first frames. A picture
  // taken under it is a picture of the splash, not of the screen, so it is
  // given a moment — bounded, because a build without the overlay moves on at
  // once and a wait that cannot end would fail the run for nothing.
  final DateTime splashDeadline = DateTime.now().add(
    const Duration(seconds: 8),
  );
  while (DateTime.now().isBefore(splashDeadline) &&
      find.byKey(kNexusSplashFade).evaluate().isNotEmpty) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  await settle(tester, frames: 4);
  // The bar is drawn before the pages have their data, and the first launch on
  // a cold simulator takes longer than a warm one. Every test starts from Home,
  // so the list is waited for by name: a test that began while Home was still
  // coming up found no card at all, which is what "the Talk card is missing"
  // looked like on a new simulator.
  await pumpUntil(
    tester,
    find.byType(NexusHomeGrid),
    timeout: const Duration(seconds: 60),
    why: 'Home did not open',
  );
  await settle(tester, frames: 6);
}

/// Which tab the bar says is selected. 0 Home, 1 Files, 2 Devices, 3 Settings,
/// 4 Chat — the stack's own numbering, not the bar's position.
int selectedTab(WidgetTester tester) =>
    tester.widget<NexusTabBar>(find.byType(NexusTabBar)).index;

/// Taps a tab by the word on the bar, not by any text on the page under it.
Future<void> tapTab(WidgetTester tester, String label) async {
  await tester.tap(
    find.descendant(
      of: find.byType(NexusTabBar),
      matching: find.text(label),
    ),
  );
  await settle(tester);
}

/// The list Home scrolls in.
Finder homeScrollable() => find
    .descendant(of: find.byType(NexusHomeGrid), matching: find.byType(Scrollable))
    .first;

/// Brings one Home card on screen, scrolling the Home list until it exists.
///
/// [WidgetTester.ensureVisible] needs the card to be in the tree already, and a
/// first run puts the start-here card above the grid: on a cold phone run the
/// grid could still be past the list's cache, so the card did not exist yet and
/// the test died with "No element" rather than reaching the card. Scrolling
/// first builds it, then brings it into view.
Future<void> revealCard(WidgetTester tester, Key card) async {
  if (find.byKey(card).evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      find.byKey(card),
      120,
      scrollable: homeScrollable(),
    );
    await settle(tester, frames: 3);
  }
  await tester.ensureVisible(find.byKey(card));
  await settle(tester, frames: 3);
}

/// Brings one card on Home into view, then taps it.
Future<void> tapCard(WidgetTester tester, Key card) async {
  await tester.scrollUntilVisible(
    find.byKey(card),
    120,
    scrollable: homeScrollable(),
  );
  await settle(tester, frames: 3);
  await tester.tap(find.byKey(card));
  await settle(tester);
}

/// Scrolls Settings from the top until [key] is on screen.
///
/// From the top every time: the appearance rows are near the top and the
/// version row is at the bottom, and a search that only scrolls down finds the
/// one and never the other.
Future<void> scrollSettingsTo(WidgetTester tester, Key key) async {
  await tester.drag(find.byKey(kNexusSettingsList), const Offset(0, 4000));
  await settle(tester, frames: 4);
  await tester.dragUntilVisible(
    find.byKey(key),
    find.byKey(kNexusSettingsList),
    const Offset(0, -220),
    maxIteration: 40,
  );
  await settle(tester, frames: 3);
}

/// The switch inside one Settings row.
bool _switchValue(WidgetTester tester, Key row) =>
    tester
        .widget<Switch>(
          find
              .descendant(of: find.byKey(row), matching: find.byType(Switch))
              .first,
        )
        .value;

/// Turns "use your device’s light or dark setting" off, so the dark switch is
/// the one in charge. It is on by default, and while it is on the dark row is
/// disabled on purpose — a tap there changes nothing.
Future<void> _releaseSystemAppearance(WidgetTester tester) async {
  await scrollSettingsTo(tester, kNexusFollowSystemRow);
  if (!_switchValue(tester, kNexusFollowSystemRow)) return;
  await tester.tap(find.byKey(kNexusFollowSystemRow));
  await settle(tester, frames: 10);
}

/// Puts Settings into dark or light by its own controls, and checks the switch
/// moved: a screenshot of an appearance that never changed proves nothing.
Future<void> setDarkMode(WidgetTester tester, bool dark) async {
  await _releaseSystemAppearance(tester);
  await scrollSettingsTo(tester, kNexusDarkModeRow);
  if (_switchValue(tester, kNexusDarkModeRow) != dark) {
    await tester.tap(find.byKey(kNexusDarkModeRow));
    await settle(tester, frames: 14);
  }
  expect(
    _switchValue(tester, kNexusDarkModeRow),
    dark,
    reason: 'the appearance did not change to dark=$dark',
  );
}

/// Hands the appearance back to the phone's own setting, where it started.
Future<void> followSystemAppearance(WidgetTester tester) async {
  await scrollSettingsTo(tester, kNexusFollowSystemRow);
  if (_switchValue(tester, kNexusFollowSystemRow)) return;
  await tester.tap(find.byKey(kNexusFollowSystemRow));
  await settle(tester, frames: 10);
}

/// Saves one screenshot to the PC through the driver.
///
/// A run without `flutter drive` (a host compile check, where the platform
/// channel is absent) records that the shot was skipped and goes on. Every
/// other failure is raised, so a phone run cannot quietly lose a screenshot.
Future<void> shot(
  IntegrationTestWidgetsFlutterBinding binding,
  String name,
) async {
  try {
    await binding.takeScreenshot(name);
    phoneShotsTaken++;
    debugPrint('SCREENSHOT $name saved');
  } on MissingPluginException {
    debugPrint(
      'SCREENSHOT $name skipped: no driver (this is not a phone run)',
    );
  }
}
