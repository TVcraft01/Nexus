// Guard: the fast path, Phase A and normal chat must never reach the split lab.
// Static check over the hot files plus runtime checks of the fast-path answers.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/fast_path.dart';

void main() {
  final List<String> hotFiles = <String>[
    'lib/core/fast_path.dart',
    'lib/core/agent/fast_path.dart',
    'lib/core/conversation_engine.dart',
    'lib/core/local_ai_service.dart',
    'lib/core/local_model_brain.dart',
    'lib/core/distributed_brain.dart',
    'lib/core/brain.dart',
    'lib/core/llm.dart',
    'lib/core/agent/agent_runner.dart',
    'lib/core/agent/agent_service.dart',
    'lib/core/agent/planner.dart',
    'lib/ui/home_tab.dart',
  ];

  test('hot files exist and contain no split lab hook', () {
    final RegExp forbidden = RegExp(
      r"split/|split_lab|SplitLab|SplitCoordinator|SplitStage|runSplitModels|"
      r"kSplitAlpn|nexus/split|onSplitInbound|dialSplit",
    );
    for (final String path in hotFiles) {
      final File file = File(path);
      expect(file.existsSync(), isTrue, reason: path);
      final String source = file.readAsStringSync();
      expect(forbidden.hasMatch(source), isFalse, reason: path);
    }
  });

  test('fastPathAction and fastPathReply stay local and synchronous', () {
    // No split service exists in this test. The calls must still answer.
    final call = fastPathAction('call mom');
    expect(call, isNotNull);
    expect(call!.action, 'call_number');
    expect(fastPathAction('tell me about the nexus split lab'), isNull);

    expect(fastPathReply('what is the weather'), kNoWeatherText);
    expect(fastPathReply('hello'), 'Hello! How can I help?');
    expect(fastPathReply('nexus split lab'), isNull);
  });

  test('normal chat files do not import the split library', () {
    for (final String path in <String>[
      'lib/core/local_ai_service.dart',
      'lib/core/conversation_engine.dart',
      'lib/core/distributed_brain.dart',
      'lib/core/fast_path.dart',
      'lib/ui/home_tab.dart',
    ]) {
      final String source = File(path).readAsStringSync();
      expect(source, isNot(contains("import '" + 'split/')), reason: path);
      expect(source, isNot(contains('package:nexus/split/')), reason: path);
    }
  });
}
