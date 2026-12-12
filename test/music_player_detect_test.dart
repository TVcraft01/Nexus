// "Play <song> on <player>" must accept any player the phone reports, not the
// short list of web players this build was written with. Musify (his fork,
// labelled "Pulse") is the case that started this.
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart';
import 'package:nexus/core/command_interpreter.dart';
import 'package:nexus/core/installed_apps.dart';

void main() {
  final interpreter = CommandInterpreter();

  setUp(() {
    audioPlayers.seedForTest(const <InstalledApp>[
      InstalledApp(id: 'com.github.musify', label: 'Pulse'),
      InstalledApp(id: 'com.spotify.music', label: 'Spotify'),
    ]);
  });
  tearDown(() => audioPlayers.resetForTest());

  test('a player outside the fixed list is used for the search', () {
    final result = interpreter.interpret('play hotline bling on pulse');
    expect(result.outcome, InterpretOutcome.matched);
    expect(result.command!.action, AgentActions.musicSearch);
    expect(result.command!.arguments['query'], 'hotline bling');
    expect(result.command!.arguments['app'], 'pulse');
  });

  test('the known web players still route as before', () {
    final result = interpreter.interpret('play hotline bling on spotify');
    expect(result.command!.action, AgentActions.musicSearch);
    expect(result.command!.arguments['app'], 'spotify');
  });

  test('without the player list the phrase is only a literal search', () {
    audioPlayers.resetForTest();
    final result = interpreter.interpret('play hotline bling on pulse');
    // It still does something sensible — it searches the whole phrase — but
    // it no longer knows "pulse" is a player, so no player is named.
    expect(result.command!.action, AgentActions.musicSearch);
    expect(result.command!.arguments.containsKey('app'), isFalse);
    expect(result.command!.arguments['query'], contains('pulse'));
  });

  test('a player is looked up by its label, whatever the case', () {
    expect(audioPlayers.exact('Pulse')?.id, 'com.github.musify');
    expect(audioPlayers.exact('pulse')?.id, 'com.github.musify');
    expect(audioPlayers.exact('musify'), isNull);
  });
}
