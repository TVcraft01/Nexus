// The first-run reminder row tells the truth for this phone.
//
// The card used to say "It rings even when Nexus is closed" on every install,
// including an iPhone where notifications had never been allowed — the same
// untruth the Reminders sheet used to tell, in the other place. The row now
// asks the phone the question the sheet asks, and the answer decides the line:
//
//   * allowed:  it rings at the time you say it, Nexus open or not;
//   * not yet:  it rings while Nexus is open, and says so.
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/main_ui.dart' show NexusUiApp;
import 'package:nexus/ui/home_grid.dart';
import 'package:shared_preferences/shared_preferences.dart';

const MethodChannel _reminders = MethodChannel('dev.nexus.nexus/reminders');

/// Answers the phone's notification question with [answer], as iOS would.
void _answerPermission(String answer) {
  debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_reminders, (MethodCall call) async {
        if (call.method == 'reminderPermission') return answer;
        return null;
      });
}

Future<String> _reminderRowLine(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1170, 2532);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues(<String, Object>{});
  await tester.pumpWidget(const NexusUiApp());
  await tester.pumpAndSettle();
  final Finder subtitle = find
      .descendant(
        of: find.byKey(kNexusFirstRunReminder),
        matching: find.byType(Text),
      )
      .last;
  return tester.widget<Text>(subtitle).data ?? '';
}

void main() {
  // The platform is put back inside each test body, not in tearDown: the
  // binding checks its debug variables before tearDown runs, and the check
  // fails a test that leaves one set.
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_reminders, null);
  });

  testWidgets('notifications not allowed: the row does not promise a ring '
      'while Nexus is closed', (WidgetTester tester) async {
    _answerPermission('notDetermined');
    final String line = await _reminderRowLine(tester);
    debugDefaultTargetPlatformOverride = null;
    expect(line, contains('while Nexus is open'));
    expect(
      line,
      isNot(contains('even when Nexus is closed')),
      reason: 'the card promises a ring the phone will not make: "$line"',
    );
    expect(
      find.text('It rings even when Nexus is closed.'),
      findsNothing,
      reason: 'the old untruth is still on screen',
    );
  });

  testWidgets('notifications denied: the same true line', (
    WidgetTester tester,
  ) async {
    _answerPermission('denied');
    final String line = await _reminderRowLine(tester);
    debugDefaultTargetPlatformOverride = null;
    expect(line, contains('while Nexus is open'));
  });

  testWidgets('notifications allowed: the row may promise the closed-app ring', (
    WidgetTester tester,
  ) async {
    _answerPermission('granted');
    final String line = await _reminderRowLine(tester);
    debugDefaultTargetPlatformOverride = null;
    expect(line, contains('even when Nexus is closed'));
  });
}
