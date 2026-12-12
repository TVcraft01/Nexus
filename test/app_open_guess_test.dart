// "Open <an app nobody wrote into this build>" and "open <a name with a typo>".
//
// The phone reports every app with a launcher icon, so the fixed list in the
// build is a floor. A typo is a question, never an action: the parsed command
// carries a `guess`, and the executor asks before it opens anything.
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart';
import 'package:nexus/core/command_interpreter.dart';
import 'package:nexus/core/installed_apps.dart';

void main() {
  final interpreter = CommandInterpreter();

  setUp(() {
    installedApps.seedForTest(const <InstalledApp>[
      InstalledApp(id: 'com.github.musify', label: 'Musify'),
      InstalledApp(id: 'com.example.pulse', label: 'Pulse'),
      InstalledApp(id: 'com.android.chrome', label: 'Chrome'),
    ]);
  });
  tearDown(() => installedApps.resetForTest());

  test('an app the fixed list never heard of opens by its own package', () {
    final result = interpreter.interpret('open musify');
    expect(result.outcome, InterpretOutcome.matched);
    expect(result.command!.action, AgentActions.appOpen);
    expect(result.command!.arguments['query'], 'musify');
    expect(result.command!.arguments['guessId'], 'com.github.musify');
    expect(result.command!.arguments.containsKey('guess'), isFalse);
  });

  test('a name with a typo is offered, not opened', () {
    final result = interpreter.interpret('open musif');
    expect(result.outcome, InterpretOutcome.matched);
    expect(result.command!.action, AgentActions.appOpen);
    expect(result.command!.arguments['guess'], 'Musify');
    expect(result.command!.arguments.containsKey('guessId'), isFalse);
  });

  test('an app that is not there is still not an app open', () {
    final result = interpreter.interpret('open zebra');
    expect(result.outcome, InterpretOutcome.unknown);
  });

  test('the names that always worked still work, and are not guesses', () {
    final result = interpreter.interpret('open calculator');
    expect(result.outcome, InterpretOutcome.matched);
    expect(result.command!.action, AgentActions.appOpen);
    expect(result.command!.arguments['query'], 'calculator');
    expect(result.command!.arguments.containsKey('guess'), isFalse);
  });

  test('with no list read, behaviour is exactly what it was', () {
    installedApps.resetForTest();
    expect(interpreter.interpret('open musify').outcome, InterpretOutcome.unknown);
    expect(interpreter.interpret('open calculator').outcome, InterpretOutcome.matched);
  });
}
