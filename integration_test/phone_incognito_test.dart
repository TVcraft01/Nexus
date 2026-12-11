// Incognito, on the phone: one switch on Chat, the same one in Settings, and
// three records that stop while it is on.
//
// The words are checked through the writers themselves — ChatLog.save and
// FailureLog.record — because that is where a conversation becomes a file. The
// screens are checked the way a person reads them: the sentence under the
// header, the row in Settings, and the error log that closes.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/failure_log.dart';
import 'package:nexus/core/incognito.dart';
import 'package:nexus/main_ui.dart'
    show
        kNexusChatIncognitoSwitch,
        kNexusErrorLogSettingsRow,
        kNexusIncognitoBanner,
        kNexusIncognitoSettingsRow;
import 'package:nexus/ui/error_log_page.dart'
    show kNexusErrorLogIncognito, nexusErrorLogRowKey;

import 'phone_kit.dart';

/// How many stored lines say exactly [text]. A count rather than a session
/// count: the screen may already hold an empty session, and a session being
/// reused would hide a line that was never written.
int _linesWith(String text) {
  int found = 0;
  for (final ChatSession session in ChatLog.instance.sessions) {
    for (final ChatEntry entry in session.entries) {
      if (entry.text == text) found++;
    }
  }
  return found;
}

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Incognito: the phone keeps nothing, and says exactly what', (
    WidgetTester tester,
  ) async {
    await launchNexus(tester);
    await Incognito.instance.set(false);
    await settle(tester, frames: 4);

    // Something failed before the switch moved, so the log has a row that the
    // switch has to close.
    final FailureLog failures = FailureLog.instance;
    failures.record(
      tool: 'Jobs and actions',
      sentence: 'That action could not run.',
      detail: 'action: comm.call\nrequest: call',
    );

    // 1. The switch is on Chat, where the conversation is.
    await tapTab(tester, 'Chat');
    await settle(tester, frames: 6);
    expect(find.byKey(kNexusChatIncognitoSwitch), findsOneWidget);
    expect(find.byKey(kNexusIncognitoBanner), findsNothing);

    await tester.tap(find.byKey(kNexusChatIncognitoSwitch));
    await settle(tester, frames: 8);
    expect(Incognito.instance.isOn, isTrue);
    expect(find.byKey(kNexusIncognitoBanner), findsOneWidget);
    // What is kept and what is not, on screen, in the same sentence.
    expect(find.textContaining('Nothing from this chat is saved'), findsOneWidget);
    expect(find.textContaining('still goes to the model'), findsOneWidget);
    await shot(binding, '36-incognito');

    // 2. The writers keep nothing: no chat line, and no detail on a failure.
    ChatLog.instance.save(<ChatEntry>[
      const ChatEntry('A private line', mine: true),
    ]);
    await settle(tester, frames: 4);
    expect(
      _linesWith('A private line'),
      0,
      reason: 'a line of an incognito chat reached the chat log',
    );

    failures.record(
      tool: 'Chat',
      sentence: 'The answer could not be read.',
      detail: 'the user wrote: my address is 12 Main Street',
    );
    expect(failures.entries.first.detail, isEmpty);
    expect(failures.entries.first.sentence, 'The answer could not be read.');

    // 3. Settings shows the same switch, already on.
    await tapTab(tester, 'Settings');
    await settle(tester, frames: 6);
    await scrollSettingsTo(tester, kNexusIncognitoSettingsRow);
    expect(find.textContaining('Nothing from this chat is saved'), findsWidgets);

    // 4. The error log is closed while it is on.
    await scrollSettingsTo(tester, kNexusErrorLogSettingsRow);
    await tester.tap(find.byKey(kNexusErrorLogSettingsRow));
    await settle(tester, frames: 10);
    expect(find.byKey(kNexusErrorLogIncognito), findsOneWidget);
    expect(find.byKey(nexusErrorLogRowKey(0)), findsNothing);

    // 5. The dark: the same closed log and the same banner, still readable.
    await tester.pageBack();
    await settle(tester, frames: 8);
    await setDarkMode(tester, true);
    await tapTab(tester, 'Chat');
    await settle(tester, frames: 6);
    expect(find.byKey(kNexusIncognitoBanner), findsOneWidget);
    await shot(binding, '37-incognito-dark');
    await tapTab(tester, 'Settings');
    await settle(tester, frames: 6);

    // 6. Off goes back to normal: the banner goes, the log opens, and the next
    // line is written down again.
    await followSystemAppearance(tester);
    await scrollSettingsTo(tester, kNexusIncognitoSettingsRow);
    await tester.tap(find.byKey(kNexusIncognitoSettingsRow));
    await settle(tester, frames: 8);
    expect(Incognito.instance.isOn, isFalse);
    await tapTab(tester, 'Chat');
    await settle(tester, frames: 6);
    expect(find.byKey(kNexusIncognitoBanner), findsNothing);

    ChatLog.instance.save(<ChatEntry>[
      const ChatEntry('Back on the record', mine: true),
    ]);
    await settle(tester, frames: 4);
    expect(
      _linesWith('Back on the record'),
      1,
      reason: 'the phone did not start recording again',
    );

    await tapTab(tester, 'Settings');
    await settle(tester, frames: 6);
    await scrollSettingsTo(tester, kNexusErrorLogSettingsRow);
    await tester.tap(find.byKey(kNexusErrorLogSettingsRow));
    await settle(tester, frames: 10);
    expect(find.byKey(kNexusErrorLogIncognito), findsNothing);
    expect(find.byKey(nexusErrorLogRowKey(0)), findsOneWidget);
    await tester.pageBack();
    await settle(tester, frames: 8);
  });
}
