// TV's Samsung test findings: stray model control tags leaked into the chat,
// "turn it off" lost the previous command's target, simple small talk waited on
// the big model, and a local-first phone must not ask a paired PC first.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart' show AgentActions;
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/command_interpreter.dart';
import 'package:nexus/core/fast_path.dart';
import 'package:nexus/core/local_ai_service.dart';
import 'package:nexus/core/model_gallery_state.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/core/reminders.dart';
import 'package:nexus/core/system_actions.dart';
import 'package:nexus/core/thought.dart';
import 'package:nexus/main_ui.dart';

class _LocalBrain extends LocalAiService implements LocalModelPresence {
  int calls = 0;
  @override
  Future<bool> isModelPresent() async => true;
  @override
  Future<String> generateResponse(String prompt) async {
    calls++;
    return 'local answer';
  }

  @override
  Stream<String> generateResponseStream(
    String prompt, {
    List<AiTurn> history = const <AiTurn>[],
  }) async* {
    calls++;
    yield 'local answer';
  }
}

class _PcBrain extends LocalAiService {
  int calls = 0;
  @override
  Future<String> generateResponse(String prompt) async {
    calls++;
    return 'pc answer';
  }

  @override
  Stream<String> generateResponseStream(
    String prompt, {
    List<AiTurn> history = const <AiTurn>[],
  }) async* {
    calls++;
    yield 'pc answer';
  }
}

void main() {
  tearDown(() {
    HiveRouter.debugReset();
    LocalAiService.override = null;
    LocalAiService.resetDefault();
  });

  group('control tags never reach the screen', () {
    test('stray closing tags are removed and leave no empty thought', () {
      const String raw = '</thought>\n</artifact>\n</response>';
      final NexusThoughtSplit split = splitNexusThought(raw);
      expect(split.answer, '');
      expect(split.reasoning, '');
      expect(split.thinking, isFalse);

      final NexusThoughtSplit empty = splitNexusThought(
        '<thought></thought>\nHello',
      );
      expect(empty.reasoning, '');
      expect(empty.answer, 'Hello');
    });

    test('inline control tags are removed from prose in every order', () {
      expect(
        stripControlTags('Hello </thought>there</response>'),
        'Hello there',
      );
      expect(
        stripControlTags('</artifact> answer </thought>').trim(),
        'answer',
      );
      expect(
        splitNexusThought(
          '<thought>There is nothing to think about.</thought>\n'
          '</thought>\n</artifact>\n</response>\nHi!',
        ).answer,
        'Hi!',
      );
    });

    test('a real artifact block is kept whole', () {
      const String file =
          "<artifact filename='hello.html' language='html'>\n"
          '&lt;h1&gt;Hi&lt;/h1&gt;\n'
          '</artifact>';
      expect(stripControlTags(file), file);
    });

    test('old stored assistant entries are cleaned when read back', () {
      final ChatEntry entry = ChatEntry.fromJson(<String, dynamic>{
        'id': 'old-1',
        'session': 's',
        'text': '</thought>\n</artifact>\n</response>\nClean answer',
        'mine': false,
        'at': DateTime(2026, 12, 17).millisecondsSinceEpoch,
      })!;
      expect(entry.text, 'Clean answer');
      expect(entry.reasoning, isNull);
    });

    test('a tag-only old entry keeps no raw tags', () {
      final ChatEntry entry = ChatEntry.fromJson(<String, dynamic>{
        'id': 'old-2',
        'session': 's',
        'text': '</thought>\n</artifact>\n</response>',
        'mine': false,
        'at': DateTime(2026, 12, 17).millisecondsSinceEpoch,
      })!;
      expect(entry.text, isEmpty);
    });
  });

  group('simple commands stay on the fast path', () {
    test('"flash light" and "turn it off" become real actions', () {
      final SystemActionCall? on = fastPathAction('turn on flash light');
      expect(on!.action, 'set_flashlight');
      expect(on.args['state'], 'on');

      final SystemActionCall? off = fastPathAction('turn flash light off');
      expect(off!.action, 'set_flashlight');
      expect(off.args['state'], 'off');

      final SystemActionCall? lightOff = fastPathAction('turn the light off');
      expect(lightOff!.action, 'set_flashlight');
      expect(lightOff.args['state'], 'off');

      final SystemActionCall? follow = followUpAction(
        'turn it off',
        const SystemActionCall('set_flashlight', <String, Object?>{
          'state': 'on',
        }),
      );
      expect(follow!.action, 'set_flashlight');
      expect(follow.args['state'], 'off');
      expect(followUpAction('turn it off', null), isNull);
    });

    test('small talk is answered instantly, without a model', () {
      expect(fastPathReply('hi'), 'Hello! How can I help?');
      expect(fastPathReply('thanks'), "You're welcome!");
      expect(
        fastPathReply('how are you'),
        "I'm doing well, thanks! How can I help?",
      );
      expect(fastPathReply("it's raining"), isNull);
    });

    test('a reminder phrase is parsed and split into its due time', () {
      final InterpretResult result = const CommandInterpreter().interpret(
        'remind me to buy milk at 6pm',
      );
      expect(result.outcome, InterpretOutcome.matched);
      expect(result.command?.action, AgentActions.reminderSet);
      final (String, DateTime)? split = const Reminders().splitTime(
        result.command!.arguments['text'] as String,
        DateTime(2026, 12, 17, 12),
      );
      expect(split!.$1, 'buy milk');
      expect(split.$2.hour, 18);
    });
  });

  group('local-first routing and plain messages', () {
    test('a local model answers before a reachable PC', () async {
      final _LocalBrain local = _LocalBrain();
      final _PcBrain pc = _PcBrain();
      final HiveRouter router = HiveRouter(
        onDevice: local,
        pc: pc,
        paired: () => const <PairedDevice>[],
        pcProbe: () async => true,
      );

      expect(await router.refresh(), isFalse);
      expect(await router.generateResponse('hi'), 'local answer');
      expect(local.calls, 1);
      expect(pc.calls, 0, reason: 'the phone has its own model');
    });

    test('the no-model line is plain and still opens the gallery', () {
      expect(
        kNexusNoPairedDeviceText,
        'No model on this phone, and no paired device is reachable.',
      );
      expect(isNoModelMessage(kNexusNoPairedDeviceText), isTrue);
      expect(
        isNoModelMessage(kNexusPairedDeviceNoAnswerText),
        isTrue,
      );
    });
  });

  testWidgets('the error notice is plain text with one gallery action', (
    tester,
  ) async {
    bool tapped = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: NexusTheme.dark(),
        home: Scaffold(
          body: NexusErrorBubble(
            text: kNexusNoPairedDeviceText,
            onTap: () => tapped = true,
          ),
        ),
      ),
    );

    final Finder message = find.text(kNexusNoPairedDeviceText);
    expect(message, findsOneWidget);
    final Text text = tester.widget<Text>(message);
    expect(text.style?.decoration, isNot(TextDecoration.underline));
    expect(text.style?.color, isNot(NexusUiColors.dark.accent));
    expect(find.byIcon(Icons.warning_amber_rounded), findsOneWidget);
    expect(find.byIcon(Icons.open_in_new_rounded), findsNothing);

    final Finder action = find.widgetWithText(TextButton, 'Open Model gallery');
    expect(action, findsOneWidget);
    expect(
      tester.widget<Text>(find.text('Open Model gallery')).style?.decoration,
      isNot(TextDecoration.underline),
    );
    expect(find.byKey(const ValueKey<String>('nexus-error-link')), findsOneWidget);
    await tester.tap(action);
    expect(tapped, isTrue);
  });
}
