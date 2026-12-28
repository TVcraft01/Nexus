import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/reply_guard.dart';
import 'package:nexus/main_ui.dart' show interceptSystemActions;

void main() {
  group('reply guard', () {
    test('empty and whitespace replies are dropped', () {
      expect(nexusReplyLooksBad(''), isTrue);
      expect(nexusReplyLooksBad('   \n\t'), isTrue);
    });

    test('a prompt echo is dropped', () {
      const String echoed =
          "I'm Nexus, a private assistant running on this device. Answer in "
          'two or three short sentences. Before answering, think step-by-step. '
          'Put reasoning inside <thought> and </thought> tags.';
      expect(nexusReplyLooksBad(echoed), isTrue);
    });

    test('chat template markers are dropped', () {
      expect(
        nexusReplyLooksBad('<|im_start|>system\nYou are Nexus<|im_end|>'),
        isTrue,
      );
      expect(
        nexusReplyLooksBad('[INST] <<SYS>> answer shortly <</SYS>> [/INST]'),
        isTrue,
      );
      expect(
        nexusReplyLooksBad('{{system_prompt}}\nHello there.'),
        isTrue,
      );
      expect(
        nexusReplyLooksBad('system: You are helpful\nuser: hi'),
        isTrue,
      );
    });

    test('a normal answer is kept', () {
      expect(nexusReplyLooksBad('Hello! How can I help?'), isFalse);
      expect(nexusReplyLooksBad('A mesh shares one connection.'), isFalse);
      expect(
        nexusReplyLooksBad('{"action":"set_flashlight","state":"on"}'),
        isFalse,
      );
    });

    test('a prompt-like stream stays hidden until it diverges or is dropped', () {
      expect(nexusReplyStreamState("I'm "), NexusReplyStreamState.hold);
      expect(
        nexusReplyStreamState(
          "I'm Nexus, a private assistant running on this device.",
        ),
        NexusReplyStreamState.bad,
      );
      expect(
        nexusReplyStreamState("I'm sorry, I cannot do that."),
        NexusReplyStreamState.ok,
      );
      expect(nexusReplyStreamState('Hello'), NexusReplyStreamState.ok);
    });

    test('an orphan action from a dropped reply is not parsed', () {
      const String badReply =
          "I'm Nexus, a private assistant running on this device. Answer in "
          'two or three short sentences. Before answering, think step-by-step. '
          '{"action":"set_flashlight","state":"off"}';
      final intercept = interceptSystemActions(badReply);
      expect(intercept.calls, isEmpty);
      expect(intercept.refused, isEmpty);
      expect(intercept.acted, isFalse);
      expect(intercept.text, isEmpty);
    });

    test('a real action reply still parses', () {
      final intercept = interceptSystemActions(
        '{"action":"set_flashlight","state":"off"}',
      );
      expect(intercept.acted, isTrue);
      expect(intercept.calls.single.action, 'set_flashlight');
      expect(intercept.calls.single.args['state'], 'off');
    });
  });
}
