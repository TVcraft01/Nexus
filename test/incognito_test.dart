// Incognito, as the code that writes asks it: one switch, three records.
//
// The point of these tests is that the gate is not on a screen. ChatLog.save and
// FailureLog.record are the two places the words would otherwise become a file,
// and both of them stop while the switch is on — the pages read the same flag to
// say what is happening.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/failure_log.dart';
import 'package:nexus/core/incognito.dart';
import 'package:nexus/ui/error_log_page.dart';
import 'package:nexus/ui/theme.dart';

void main() {
  // Every test states its own switch, so one test cannot leave the app in
  // incognito for the next one.
  setUp(() {
    Incognito.instance = Incognito(store: MemoryIncognitoStore());
  });

  tearDown(() {
    Incognito.instance = null;
  });

  test('the switch starts off, and its sentence names what it cannot stop', () {
    expect(Incognito.instance.isOn, isFalse);
    expect(Incognito.instance.sentence, kIncognitoOffLine);
    expect(kIncognitoOnSentence, contains('model'));
    expect(kIncognitoOnSentence, contains('paired device'));
  });

  test('the switch is written down and read back', () async {
    final MemoryIncognitoStore store = MemoryIncognitoStore();
    final Incognito first = Incognito(store: store);
    await first.set(true);
    expect(first.isOn, isTrue);

    final Incognito next = Incognito(store: store);
    await next.load();
    expect(next.isOn, isTrue, reason: 'the switch did not survive a restart');
    expect(next.sentence, kIncognitoOnSentence);
  });

  test('a chat is not written while incognito is on, and is again after', () async {
    final MemoryChatLogStore store = MemoryChatLogStore();
    final ChatLog log = ChatLog(store: store);
    await log.attach();
    log.save(<ChatEntry>[const ChatEntry('before', mine: true)]);
    await Future<void>.delayed(Duration.zero);
    expect(await store.read(), isNotNull);
    final int linesBefore = (await store.read())!.length;
    expect(linesBefore, 1);

    await Incognito.instance.set(true);
    log.save(<ChatEntry>[
      const ChatEntry('before', mine: true),
      const ChatEntry('private', mine: true),
    ]);
    await Future<void>.delayed(Duration.zero);
    expect(
      (await store.read())!.length,
      linesBefore,
      reason: 'a line of an incognito chat reached the disk',
    );

    await Incognito.instance.set(false);
    log.save(<ChatEntry>[const ChatEntry('after', mine: true)]);
    await Future<void>.delayed(Duration.zero);
    expect((await store.read())!.length, 1);
  });

  test('a failure is still recorded, without the technical line', () {
    final FailureLog log = FailureLog(store: MemoryFailureLogStore());
    log.record(
      tool: 'Jobs and actions',
      sentence: 'That action could not run.',
      detail: 'action: comm.call with the words of the chat',
    );
    expect(log.entries.single.detail, contains('comm.call'));

    Incognito.instance.set(true);
    log.record(
      tool: 'Chat',
      sentence: 'The answer could not be read.',
      detail: 'the user wrote: my address is 12 Main Street',
    );
    expect(log.entries.length, 2, reason: 'the log now has a silent gap');
    expect(log.entries.first.detail, isEmpty);
    expect(log.entries.first.sentence, 'The answer could not be read.');
  });

  testWidgets('the log is closed while incognito is on, and opens after', (
    WidgetTester tester,
  ) async {
    final FailureLog log = FailureLog(store: MemoryFailureLogStore());
    log.record(tool: 'Clipboard', sentence: 'The clipboard could not be read.');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNexusTheme(brightness: Brightness.light),
        home: ErrorLogPage(log: log),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(nexusErrorLogRowKey(0)), findsOneWidget);

    await Incognito.instance.set(true);
    await tester.pumpAndSettle();
    expect(find.byKey(kNexusErrorLogIncognito), findsOneWidget);
    expect(find.byKey(nexusErrorLogRowKey(0)), findsNothing);
    expect(find.textContaining('not deleted'), findsOneWidget);

    // Clear is not offered on a log that cannot be read.
    await tester.tap(find.byKey(kNexusErrorLogClear));
    await tester.pumpAndSettle();
    expect(find.byKey(kNexusErrorLogClearConfirm), findsNothing);
    expect(log.entries.length, 1);

    await Incognito.instance.set(false);
    await tester.pumpAndSettle();
    expect(find.byKey(nexusErrorLogRowKey(0)), findsOneWidget);
    expect(find.byKey(kNexusErrorLogIncognito), findsNothing);
  });
}
