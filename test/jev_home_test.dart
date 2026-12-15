// End-to-end shell checks for the Jev fast path: the active Home screen
// answers local commands without asking the assistant model, reminders of all
// three kinds route through the decider, and a non-command still reaches the
// assistant with both timings in the developer log.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:nexus/core/chat_log.dart';
import 'package:nexus/core/device_actions.dart';
import 'package:nexus/core/device_capabilities.dart';
import 'package:nexus/core/local_ai_service.dart';
import 'package:nexus/core/log_service.dart';
import 'package:nexus/core/ollama_service.dart';
import 'package:nexus/core/on_device_model.dart';
import 'package:nexus/core/onboarding.dart';
import 'package:nexus/core/jev/jev_unknown.dart';
import 'package:nexus/core/system_actions.dart';
import 'package:nexus/main_ui.dart';

class _CountingBrain extends OllamaService {
  int asked = 0;

  @override
  Future<String> generateResponse(
    String prompt, {
    List<AiTurn> history = const <AiTurn>[],
  }) async {
    asked++;
    return 'The model answered this one.';
  }
}

class _Phone extends DeviceActionBackend {
  final List<String> calls = <String>[];
  final List<Map<String, dynamic>> arguments = <Map<String, dynamic>>[];
  bool ok = true;
  String message = 'Done.';

  @override
  Future<ActionResult> run(String action, Map<String, dynamic> args) async {
    calls.add(action);
    arguments.add(args);
    return ActionResult(ok, message);
  }
}

void main() {
  late _CountingBrain brain;
  late _Phone phone;

  setUpAll(() {
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  setUp(() {
    brain = _CountingBrain();
    phone = _Phone();
    Onboarding.debugOverride = true;
    ChatLog.override = () => ChatLog(store: MemoryChatLogStore());
    ModelChoice.override = () => ModelChoice(store: MemoryModelChoiceStore());
    LocalAiService.override = () => brain;
    DeviceCapabilities.override = null;
    SystemActions.override = () => DeviceSystemActions(backend: phone);
    LogService.debugReset();
  });

  tearDown(() {
    SystemActions.override = null;
    LocalAiService.override = null;
    ChatLog.override = null;
    ModelChoice.override = null;
  });

  Future<void> pumpShell(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const NexusUiApp());
    await tester.pumpAndSettle();
  }

  Future<void> send(WidgetTester tester, String phrase) async {
    await tester.enterText(find.byType(TextField), phrase);
    await tester.pumpAndSettle();
    await tester.tapAt(
      tester.getCenter(find.byIcon(Icons.arrow_upward_rounded)),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('a timer command runs locally and the model is not asked',
      (WidgetTester tester) async {
    await pumpShell(tester);
    await send(tester, 'set a timer for 10 minutes');

    expect(phone.calls, contains('timer.set'));
    expect(phone.arguments.last['seconds'], 600);
    expect(brain.asked, 0);
    expect(find.text('Timer set for 10 minutes.'), findsOneWidget);
    final String log = LogService.instance.lines
        .map((l) => l.text)
        .join('\n');
    expect(log, contains('JEV: rules decider'));
    expect(log, contains('intent=timer.set'));
    expect(log, contains('JEV: fast path handled timer.set'));
  });

  testWidgets('task, time and list reminders route through the decider',
      (WidgetTester tester) async {
    await pumpShell(tester);
    await send(tester, 'remind me to call mom');
    expect(find.text('Added to your list: call mom.'), findsOneWidget);

    await send(tester, "what's on my list");
    expect(find.text('On your list: call mom.'), findsOneWidget);

    await send(tester, 'remind me to take out the trash at 8pm');
    expect(
      find.text("Reminder set for 20:00 — I'll tell you then."),
      findsOneWidget,
    );

    await send(tester, "what's on my list");
    expect(find.textContaining('call mom'), findsWidgets);
    expect(find.textContaining('take out the trash at 20:00'), findsOneWidget);
    expect(brain.asked, 0);
  });

  testWidgets('small talk is local; a real question falls through to the brain',
      (WidgetTester tester) async {
    await pumpShell(tester);
    await send(tester, 'thanks');
    expect(find.text("You're welcome."), findsOneWidget);
    expect(brain.asked, 0);

    await send(tester, 'what is the capital of France');
    expect(brain.asked, 1);
    expect(find.text('The model answered this one.'), findsOneWidget);
    final String log = LogService.instance.lines
        .map((l) => l.text)
        .join('\n');
    expect(log, contains('JEV: rules decider'));
    expect(log, contains('JEV: fast path missed'));
    expect(log, contains('AI: answer in'));
    expect(log, contains('old path after JEV took'));
  });

  testWidgets('a command nothing understands answers in one sentence, no model',
      (WidgetTester tester) async {
    await pumpShell(tester);
    await send(tester, 'set the flux capacitor to eleven');

    expect(find.text(kJevUnknownCommandReply), findsOneWidget);
    expect(brain.asked, 0);
    // The plain sentence is a normal bubble: no purple tick, no system pill.
    expect(find.byKey(kNexusSystemBubble), findsNothing);
    expect(find.byIcon(Icons.check_circle_outline), findsNothing);
  });

  testWidgets('a timer tick is shown only for a real success',
      (WidgetTester tester) async {
    await pumpShell(tester);
    await send(tester, 'set a timer for 10 minutes');
    expect(find.byType(NexusSystemBubble), findsOneWidget);
    expect(
      tester.widget<NexusSystemBubble>(find.byType(NexusSystemBubble)).ok,
      isTrue,
    );
    expect(find.byIcon(Icons.check_circle_outline), findsOneWidget);

    phone.ok = false;
    phone.message = 'That did not work.';
    await send(tester, 'set a timer for 5 minutes');
    final NexusSystemBubble failed = tester.widget<NexusSystemBubble>(
      find.byType(NexusSystemBubble).last,
    );
    expect(failed.ok, isFalse);
    expect(find.byIcon(Icons.check_circle_outline), findsOneWidget);
    expect(find.byIcon(Icons.info_outline), findsWidgets);
  });
}
