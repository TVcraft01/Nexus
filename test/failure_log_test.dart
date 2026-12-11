import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/failure_log.dart';
import 'package:nexus/ui/error_log_page.dart';
import 'package:nexus/ui/theme.dart';

FailureLog _log() => FailureLog(store: MemoryFailureLogStore());

Widget _app(FailureLog log, {Future<void> Function(FailureEntry)? onRetry}) =>
    MaterialApp(
      theme: buildNexusTheme(brightness: Brightness.light),
      home: ErrorLogPage(log: log, onRetry: onRetry),
    );

void main() {
  test('entries are newest first', () {
    final FailureLog log = _log();
    log.record(tool: 'First', sentence: 'one');
    log.record(tool: 'Second', sentence: 'two');
    expect(log.entries.first.tool, 'Second');
    expect(log.entries.last.tool, 'First');
  });

  test('the log is capped at its limit', () {
    final FailureLog log = _log();
    for (int i = 0; i < FailureLog.kLimit + 5; i++) {
      log.record(tool: 'Tool $i', sentence: 'failure $i');
    }
    expect(log.entries.length, FailureLog.kLimit);
    expect(log.entries.first.sentence, 'failure ${FailureLog.kLimit + 4}');
    expect(log.entries.last.sentence, 'failure 5');
  });

  test('clear empties the log', () {
    final FailureLog log = _log();
    log.record(tool: 'Clipboard', sentence: 'Copy failed.');
    expect(log.isEmpty, isFalse);
    log.clear();
    expect(log.isEmpty, isTrue);
  });

  testWidgets('a row shows its sentence, and its detail on one tap', (
    WidgetTester tester,
  ) async {
    final FailureLog log = _log();
    log.record(
      tool: 'Clipboard',
      sentence: 'The clipboard could not be read.',
      detail: 'PlatformException(readClipboard)',
      action: FailureAction.copy,
    );
    await tester.pumpWidget(_app(log));
    await tester.pumpAndSettle();

    expect(find.text('The clipboard could not be read.'), findsOneWidget);
    expect(find.text('Clipboard'), findsOneWidget);
    // The technical line is not on the face of the row.
    expect(find.textContaining('PlatformException'), findsNothing);

    await tester.tap(find.byKey(nexusErrorLogDetailToggleKey(0)));
    await tester.pumpAndSettle();
    expect(find.byKey(nexusErrorLogDetailKey(0)), findsOneWidget);
    expect(find.textContaining('PlatformException'), findsOneWidget);

    await tester.tap(find.byKey(nexusErrorLogDetailToggleKey(0)));
    await tester.pumpAndSettle();
    expect(find.byKey(nexusErrorLogDetailKey(0)), findsNothing);
  });

  testWidgets('the empty page says so', (WidgetTester tester) async {
    await tester.pumpWidget(_app(_log()));
    await tester.pumpAndSettle();
    expect(find.byKey(kNexusErrorLogEmpty), findsOneWidget);
    expect(find.text(kNexusErrorLogEmptyText), findsOneWidget);
  });

  testWidgets('Clear asks before it empties the log', (WidgetTester tester) async {
    final FailureLog log = _log();
    log.record(tool: 'Pairing', sentence: 'The PC went away.');
    await tester.pumpWidget(_app(log));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(kNexusErrorLogClear));
    await tester.pumpAndSettle();
    expect(find.text('Clear the log?'), findsOneWidget);
    // Cancel leaves everything where it was.
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(log.entries.length, 1);

    await tester.tap(find.byKey(kNexusErrorLogClear));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(kNexusErrorLogClearConfirm));
    await tester.pumpAndSettle();
    expect(log.isEmpty, isTrue);
    expect(find.byKey(kNexusErrorLogEmpty), findsOneWidget);
  });

  testWidgets('a retry action calls back with its entry', (
    WidgetTester tester,
  ) async {
    final FailureLog log = _log();
    log.record(
      tool: 'Jobs',
      sentence: 'The alarm did not ring.',
      action: FailureAction.retry,
    );
    FailureEntry? retried;
    await tester.pumpWidget(
      _app(
        log,
        onRetry: (FailureEntry entry) async {
          retried = entry;
        },
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(nexusErrorLogActionKey(0)));
    await tester.pumpAndSettle();
    expect(retried?.tool, 'Jobs');
  });
}
