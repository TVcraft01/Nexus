// Guard: the fast path, Phase A and the other brains must never reach the
// split lab. Normal chat uses the split only from HomeTab._answer, after the
// fast-path branches have returned. Also proves fastPathAction and
// fastPathReply stay local and synchronous.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/fast_path.dart';

void main() {
  final RegExp forbidden = RegExp(
    r"split/|split_lab|SplitLab|SplitCoordinator|SplitStage|runSplitModels|"
    r"kSplitAlpn|nexus/split|onSplitInbound|dialSplit|answerChat|SplitChat",
  );

  final List<String> fastAndOtherFiles = <String>[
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
  ];

  test('fast path, Phase A and other brains contain no split hook', () {
    for (final String path in fastAndOtherFiles) {
      final File file = File(path);
      expect(file.existsSync(), isTrue, reason: path);
      final String source = file.readAsStringSync();
      expect(forbidden.hasMatch(source), isFalse, reason: path);
    }
  });

  test('normal chat uses the split only in _answer, after the fast path', () {
    final File file = File('lib/ui/home_tab.dart');
    expect(file.existsSync(), isTrue);
    final String source = file.readAsStringSync();
    final int send = source.indexOf('void _send()');
    final int pending = source.indexOf('void _sendPending(', send);
    expect(send, greaterThanOrEqualTo(0));
    expect(pending, greaterThan(send));
    final String sendBody = source.substring(send, pending);
    // The whole send path, including every fast-path branch, stays split-free.
    expect(forbidden.hasMatch(sendBody), isFalse);
    expect(sendBody, contains('fastPathAction(read)'));
    expect(
      sendBody.indexOf('fastPathAction(read)'),
      lessThan(sendBody.indexOf('_answer(read,')),
      reason: 'fast-path commands return before _answer can be called',
    );
    final int answer = source.indexOf('Future<void> _answer(');
    final int afterAnswer = source.indexOf('Future<void> _runAction(', answer);
    expect(answer, greaterThan(pending));
    expect(afterAnswer, greaterThan(answer));
    final String answerBody = source.substring(answer, afterAnswer);
    expect(answerBody, contains('answerChat('));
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

  test('other brains and the conversation engine do not import split', () {
    for (final String path in <String>[
      'lib/core/local_ai_service.dart',
      'lib/core/conversation_engine.dart',
      'lib/core/distributed_brain.dart',
      'lib/core/fast_path.dart',
      'lib/core/llm.dart',
    ]) {
      final String source = File(path).readAsStringSync();
      expect(source, isNot(contains("import '" + 'split/')), reason: path);
      expect(
        source,
        isNot(contains('package:nexus/split/')),
        reason: path,
      );
    }
  });
}
