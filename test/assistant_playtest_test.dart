import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:nexus/core/brain.dart';
import 'package:nexus/core/identity.dart';
import 'package:nexus/core/memory.dart';
import 'package:nexus/core/query_log.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/voiceprint.dart';
import 'package:nexus/core/reminders.dart';
import 'package:nexus/core/speech.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/mesh/mesh_service.dart';
import 'package:nexus/ui/assistant_view.dart';
import 'package:nexus/ui/components/nexus_ui.dart' show NexusPresence;
import 'package:nexus/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A recognizer that "hears" a fixed utterance (or nothing) — the test
/// stand-in for Android's SpeechRecognizer. [hold] leaves the utterance open
/// the way the platform recognizer waits for the end of speech, so a second
/// tap has something to stop.
class _FakeSpeechInput extends SpeechInput {
  _FakeSpeechInput(this.heard, {this.hold = false});
  final String? heard;
  final bool hold;

  Completer<String?>? _open;
  int stops = 0;

  @override
  bool get available => true;

  @override
  Future<String?> listen() {
    if (!hold) return Future<String?>.value(heard);
    return (_open = Completer<String?>()).future;
  }

  @override
  Future<void> stop() async {
    stops++;
    _open?.complete(null);
    _open = null;
  }
}

/// A speaker that records every utterance instead of saying it — the test
/// stand-in for Android's text-to-speech engine.
class _FakeSpeechOutput extends SpeechOutput {
  final List<String> said = [];

  @override
  bool get available => true;

  @override
  Future<bool> speak(String text) async {
    said.add(text);
    return true;
  }
}

/// A brain that answers instantly and records everything it was given — the
/// stand-in for the real Ollama-backed [LocalBrain], proving what actually
/// reaches the model: the persona, the memory, and the history.
class _RecordingBrain extends LocalBrain {
  String? lastSystem;
  List<ChatTurn>? lastHistory;
  int replyCalls = 0;

  @override
  Future<String?> availableModel({bool refresh = false}) async => 'llama3.2:3b';

  @override
  Future<BrainReply> reply({
    required String system,
    required List<ChatTurn> history,
    double temperature = 0.7,
    int maxTokens = 300,
  }) {
    replyCalls++;
    lastSystem = system;
    lastHistory = history;
    return Future.value((text: 'brain answer: rough days are allowed.', reachable: true));
  }
}

/// A brain whose replies the test releases by hand, in order — for proving
/// that a slower exchange answering after a faster one still speaks.
class _GatedBrain extends LocalBrain {
  final List<Completer<BrainReply>> gates = [];

  @override
  Future<String?> availableModel({bool refresh = false}) async => 'llama3.2:3b';

  @override
  Future<BrainReply> reply({
    required String system,
    required List<ChatTurn> history,
    double temperature = 0.7,
    int maxTokens = 300,
  }) {
    final gate = Completer<BrainReply>();
    gates.add(gate);
    return gate.future;
  }
}

/// Playtest of the assistant as a first real user drives it: the real
/// AssistantView widgets, real MeshService, real store. Covers the main
/// flow (a typo gets a "did you mean" suggestion) plus the careless
/// versions — empty submits, gibberish, wrong answers to a pending
/// question, and typing the same thing twice in a row.
void main() {
  // The chat thread is a lazy reverse ListView, so as it grows the oldest
  // entries scroll out of the widget tree — assertions must target the
  // newest exchange (its status chip), never global bubble counts.

  Future<void> ask(WidgetTester tester, String text) async {
    await tester.enterText(find.byType(TextField), text);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
  }

  Future<(NexusStore, MeshService)> boot({String platform = 'linux'}) async {
    final store = NexusStore(
      explicitPath: '${Directory.systemTemp.createTempSync('pt').path}/s.json',
    )..clipboardSync = true;
    final mesh = MeshService(
      identity: DeviceInfo(
        id: 'playtest-device',
        name: 'Playtest PC',
        platform: platform,
      ),
      store: store,
    );
    return (store, mesh);
  }

  Widget harness(MeshService mesh, {Key? key, LocalBrain? brain}) => MaterialApp(
    theme: buildNexusTheme(),
    home: Scaffold(
      body: AssistantView(key: key, mesh: mesh, brain: brain),
    ),
  );

  testWidgets('main flow: a typo is offered as "did you mean", yes learns it, '
      'and the lesson survives a restart', (tester) async {
    final (store, mesh) = await boot();
    try {
      await tester.pumpWidget(harness(mesh));
      await tester.pump();

      // Phone-only welcome is showing (no paired devices).
      expect(find.textContaining('Ask me anything'), findsOneWidget);

      // A typo of a known command → question card offering the meaning.
      await ask(tester, 'what time is is');
      expect(find.text('Question'), findsOneWidget);
      expect(find.textContaining('Did you mean'), findsOneWidget);
      expect(find.textContaining('what time is it'), findsWidgets);
      // The composer tells the user it is now an answer box — while a
      // typed command still runs as its own request.
      expect(
        find.text('Answer the question — or type a new command'),
        findsOneWidget,
      );

      // Confirming with "yes" runs it…
      await ask(tester, 'yes');
      expect(find.text('Question'), findsNothing);
      expect(find.text('Done'), findsOneWidget);
      expect(find.textContaining("It's "), findsOneWidget);
      // …and remembers the phrase on this device.
      expect(store.agentLearned['what time is is'], 'what time is it');

      // "Restart": a brand-new AssistantView on the same store.
      await tester.pumpWidget(harness(mesh, key: UniqueKey()));
      await tester.pump();
      await ask(tester, 'what time is is');
      expect(find.text('Question'), findsNothing);
      expect(find.textContaining("It's "), findsOneWidget);
    } finally {
      QueryLog.i.resetForTest();
      await mesh.stop();
    }
  });

  testWidgets(
    'careless: whitespace and empty sends are harmless; gibberish asks to '
    'teach; a bad answer re-asks instead of wedging',
    (tester) async {
      final (store, mesh) = await boot();
      try {
        await tester.pumpWidget(harness(mesh));
        await tester.pump();

        // Whitespace-only submit must be a no-op.
        await ask(tester, '   ');
        expect(find.byTooltip('Send'), findsOneWidget);
        expect(find.textContaining('Ask me anything'), findsOneWidget);

        // Empty submit via the send button must be a no-op too.
        await tester.tap(find.byTooltip('Send'));
        await tester.pump();
        expect(find.textContaining('Ask me anything'), findsOneWidget);

        // Gibberish → a teach question, never a crash or fake success.
        await ask(tester, 'zzz qqq xyz');
        expect(find.text('Question'), findsOneWidget);
        expect(find.textContaining('don\'t understand'), findsOneWidget);

        // A wrong answer (not yes, not a known command) re-asks the same
        // question instead of wedging the conversation.
        await ask(tester, 'no');
        expect(find.text('Question'), findsOneWidget);
        expect(find.textContaining('still don\'t understand'), findsOneWidget);

        // A real command typed while the question is open is a NEW request,
        // not a lesson: it runs and drops the stale teach question instead
        // of silently re-mapping the failed phrase. (Teaching lives in the
        // dedicated dream review — covered by the dream flow tests.)
        await ask(tester, 'roll a dice');
        expect(find.text('Question'), findsNothing);
        expect(find.text('Done'), findsOneWidget);
        expect(find.textContaining(RegExp(r'Rolled a [1-6]!')), findsOneWidget);
        expect(
          store.agentLearned['zzz qqq xyz'],
          isNull,
          reason: 'a fresh command must never be learned as the meaning of '
              'the phrase the assistant failed on',
        );
      } finally {
        QueryLog.i.resetForTest();
        await mesh.stop();
      }
    },
  );

  testWidgets(
    'careless: rapid re-ask of the same typo stays calm and runs from memory',
    (tester) async {
      final (store, mesh) = await boot();
      try {
        await tester.pumpWidget(harness(mesh));
        await tester.pump();

        await ask(tester, 'what time is is');
        expect(find.textContaining('Did you mean'), findsOneWidget);

        // The user ignores the question and asks the same thing again —
        // the pending answer takes it, so the loop must stay sane (no crash,
        // still one open question).
        await ask(tester, 'what time is is');
        expect(find.text('Question'), findsOneWidget);

        // Now answer properly: "yes" runs the suggestion and learns it.
        await ask(tester, 'yes');
        expect(find.text('Question'), findsNothing);
        expect(find.text('Done'), findsOneWidget);
        expect(store.agentLearned['what time is is'], 'what time is it');

        // Same typo again → runs directly from memory, no question at all.
        await ask(tester, 'what time is is');
        expect(find.text('Question'), findsNothing);
        expect(find.text('Done'), findsOneWidget);
      } finally {
        QueryLog.i.resetForTest();
        await mesh.stop();
      }
    },
  );

  testWidgets(
    'a command typed while a question is open wins: the stale question is '
    'dropped, never answered or silently learned',
    (tester) async {
      final (store, mesh) = await boot();
      try {
        await tester.pumpWidget(harness(mesh));
        await tester.pump();

        // The user asks something the assistant doesn't know yet.
        await ask(tester, 'teleport me to mars');
        expect(
          find.textContaining('don\'t understand "teleport me to mars"'),
          findsOneWidget,
        );

        // Instead of answering the teach question they move on and type a
        // real command — it must RUN, not be eaten as a lesson.
        await ask(tester, 'what time is it');
        expect(find.textContaining("It's "), findsOneWidget);
        expect(
          store.agentLearned['teleport me to mars'],
          isNull,
          reason: 'a fresh command must never be learned as the meaning of '
              'the phrase it interrupted',
        );

        // The dropped question must not haunt the conversation: the next
        // unknown phrase opens a fresh teach question about ITSELF, not a
        // re-ask about the old one.
        await ask(tester, 'turn on the lights');
        expect(
          find.textContaining('"turn on the lights" yet'),
          findsOneWidget,
          reason: 'a new unknown phrase gets its own question — the stale '
              'teach context is gone',
        );
        expect(
          find.textContaining('still don\'t understand "teleport me to '
              'mars"'),
          findsNothing,
        );
      } finally {
        QueryLog.i.resetForTest();
        await mesh.stop();
      }
    },
  );

  testWidgets(
    'first-run path: tapping a suggestion chip sends it like typing it',
    (tester) async {
      final (store, mesh) = await boot();
      try {
        await tester.pumpWidget(harness(mesh));
        await tester.pump();

        // Phone-only mode: the welcome view offers this phone's own chips.
        // Tapping one sends it like typing it.
        await tester.tap(find.widgetWithText(ActionChip, '12 times 5'));
        await tester.pump();
        expect(find.textContaining('Sixty.'), findsOneWidget);

        // A second chip keeps working after the first exchange — the
        // memory chip remembers on a fresh store.
        await tester.tap(
          find.widgetWithText(ActionChip, 'Remember something'),
        );
        await tester.pump();
        expect(find.textContaining('Remembered:'), findsOneWidget);
      } finally {
        QueryLog.i.resetForTest();
        await mesh.stop();
      }
    },
  );

  testWidgets(
    'memory flow: remember a fact, recall it, restart, still remembered, '
    'then forget it',
    (tester) async {
      final (store, mesh) = await boot();
      try {
        await tester.pumpWidget(harness(mesh));
        await tester.pump();

        // Tell it something about me, like a first user would.
        await ask(tester, 'remember that my wifi password is nexus');
        expect(find.textContaining('Remembered:'), findsOneWidget);

        // Ask what it knows.
        await ask(tester, 'what do you know about me');
        expect(find.textContaining('Here is what I know:'), findsOneWidget);
        expect(find.textContaining('wifi password is nexus'), findsWidgets);

        // Restart on the same store: the fact must survive.
        await tester.pumpWidget(harness(mesh, key: UniqueKey()));
        await tester.pump();
        await ask(tester, 'what do you know about wifi');
        expect(find.textContaining('About "wifi":'), findsOneWidget);
        expect(find.textContaining('wifi password is nexus'), findsWidgets);

        // Careless: forgetting something it does not know is honest.
        await ask(tester, 'forget the moon');
        expect(
          find.textContaining('don\'t remember anything like'),
          findsOneWidget,
        );

        // Forgetting the real thing removes it for good.
        await ask(tester, 'forget my wifi password');
        expect(find.textContaining('Forgotten:'), findsOneWidget);
        await ask(tester, 'what do you know about me');
        expect(
          find.textContaining('don\'t remember anything about you yet'),
          findsOneWidget,
        );
        expect(store.agentFacts, isEmpty);
      } finally {
        QueryLog.i.resetForTest();
        await mesh.stop();
      }
    },
  );

  testWidgets(
    'dream flow: a dead-end ask lands in the dream review, teaching it '
    'closes the gap and persists',
    (tester) async {
      final (store, mesh) = await boot();
      // Real file IO never completes inside the test zone; feed the reader
      // synchronously instead — the production path is unit-tested in
      // dream_test.
      QueryLog.readAllOverride = () async => [
        '{"ts":"t","kind":"ask","input":"turn on the lights","status":"needsInfo","route":"teach:turn on the lights","detail":""}',
      ];
      try {
        await tester.pumpWidget(harness(mesh));
        await tester.pump();

        // Open the dream review from the conversation menu — a long press on
        // the header. The top bar carries no icons any more.
        await tester.longPress(find.byType(NexusPresence));
        await tester.pumpAndSettle();
        await tester.tap(find.text('What I still misunderstand'));
        await tester.pumpAndSettle();
        expect(find.text('What I still misunderstand'), findsOneWidget);
        expect(
          find.text('"turn on the lights"  ·  asked 1 time'),
          findsOneWidget,
        );

        // Teach it from the sheet; the row leaves the list.
        await tester.enterText(
          find.byKey(const ValueKey('dream-meaning')),
          'show my devices',
        );
        await tester.tap(find.byIcon(Icons.check_rounded));
        await tester.pumpAndSettle();
        expect(
          find.text('"turn on the lights"  ·  asked 1 time'),
          findsNothing,
        );
        expect(find.text('Sweet dreams.'), findsNothing);

        // The lesson is real: persisted, broadcast-eligible, and it runs —
        // typed straight into the composer, no question this time.
        expect(store.agentLearned['turn on the lights'], 'show my devices');
        await ask(tester, 'turn on the lights');
        expect(find.text('Question'), findsNothing);
        expect(find.text('Done'), findsOneWidget);
      } finally {
        QueryLog.readAllOverride = null;
        QueryLog.i.resetForTest();
        await mesh.stop();
      }
    },
  );

  testWidgets('dream review with a clean log is a friendly empty state', (
    tester,
  ) async {
    final (store, mesh) = await boot();
    QueryLog.readAllOverride = () async => const [];
    try {
      await tester.pumpWidget(harness(mesh));
      await tester.pump();
      await tester.longPress(find.byType(NexusPresence));
      await tester.pumpAndSettle();
      await tester.tap(find.text('What I still misunderstand'));
      await tester.pumpAndSettle();
      expect(find.text('Sweet dreams.'), findsOneWidget);
    } finally {
      QueryLog.readAllOverride = null;
      QueryLog.i.resetForTest();
      await mesh.stop();
    }
  });

  testWidgets(
    'a log full of dead ends never nags: no teach-me card on startup, in '
    'either variant, and the review stays a deliberate trip',
    (tester) async {
      final (store, mesh) = await boot();
      // Both shapes the old nudge reacted to, at once: a phrase the
      // assistant gave up on twice, and a re-asked variant of something the
      // user has already taught. Neither may put anything on screen before
      // the user asks for it.
      store.agentLearned = {'text mom': 'call tvcraft01'};
      QueryLog.readAllOverride = () async => [
        '{"ts":"t","kind":"ask","input":"tex mom","status":"needsInfo","route":"teach:tex mom","detail":""}',
        '{"ts":"t","kind":"ask","input":"tex mom","status":"needsInfo","route":"teach:tex mom","detail":""}',
      ];
      try {
        await tester.pumpWidget(harness(mesh));
        await tester.pump(); // first frame
        await tester.pump(); // post-frame log read resolves
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('dream-nudge')), findsNothing);
        expect(find.byKey(const ValueKey('dream-learn-card')), findsNothing);
        expect(
          find.textContaining('teach me', findRichText: true),
          findsNothing,
          reason: 'nothing may ask to be taught unless the user goes looking',
        );

        // The review is still there, one deliberate gesture away: a long
        // press on the header, then the row.
        await tester.longPress(find.byType(NexusPresence));
        await tester.pumpAndSettle();
        await tester.tap(find.text('What I still misunderstand'));
        await tester.pumpAndSettle();
        expect(find.text('"tex mom"  ·  asked 2 times'), findsOneWidget);
      } finally {
        QueryLog.readAllOverride = null;
        QueryLog.i.resetForTest();
        await mesh.stop();
      }
    },
  );

  testWidgets(
    'personal predictions: repeated asks replace the generic chips, and '
    'tapping one asks again',
    (tester) async {
      final (store, mesh) = await boot();
      // Three resolved asks of the same phrase — a real habit.
      QueryLog.readAllOverride = () async => [
        '{"ts":"t","kind":"ask","input":"roll a dice","status":"succeeded","route":"message","detail":""}',
        '{"ts":"t","kind":"ask","input":"roll a dice","status":"succeeded","route":"message","detail":""}',
        '{"ts":"t","kind":"ask","input":"roll a dice","status":"succeeded","route":"message","detail":""}',
      ];
      try {
        await tester.pumpWidget(harness(mesh));
        await tester.pump(); // first frame
        await tester.pump(); // log read resolves

        // The chips row predicts the user's own routine instead of the
        // generic catalog — the habit is the only chip and the catalog's
        // opener is gone.
        expect(find.byType(ActionChip), findsOneWidget);
        expect(find.widgetWithText(ActionChip, 'roll a dice'), findsOneWidget);
        expect(find.widgetWithText(ActionChip, 'what can you do'), findsNothing);

        // Tapping the predicted chip asks it — a real dice roll reply.
        await tester.tap(find.widgetWithText(ActionChip, 'roll a dice').first);
        await tester.pumpAndSettle();
        expect(find.textContaining('olled a'), findsWidgets);
      } finally {
        QueryLog.readAllOverride = null;
        QueryLog.i.resetForTest();
        await mesh.stop();
      }

      // No history yet — the generic phone-only chips stay. A fresh State
      // (as after a restart) reads the empty log and falls back to what
      // this phone runs on its own.
      final (freshStore, freshMesh) = await boot();
      QueryLog.readAllOverride = () async => const [];
      try {
        await tester.pumpWidget(harness(freshMesh, key: UniqueKey()));
        await tester.pump();
        await tester.pump();
        // The generic row is back — the phone-only set, not the routine.
        expect(find.widgetWithText(ActionChip, 'Set a timer'), findsOneWidget);
        expect(find.widgetWithText(ActionChip, 'roll a dice'), findsNothing);
      } finally {
        QueryLog.readAllOverride = null;
        QueryLog.i.resetForTest();
        await freshMesh.stop();
      }
    },
  );

  testWidgets('voice: the mic turns spoken words into the same command flow', (tester) async {
    final (store, mesh) = await boot();
    // A recognizer that "hears" one utterance, exactly like Android's.
    SpeechInput.override = () => _FakeSpeechInput('what time is it');
    try {
      await tester.pumpWidget(harness(mesh));
      await tester.pump();

      await tester.tap(find.byTooltip('Speak your question'));
      await tester.pump(); // listening
      await tester.pump(); // recognized text resolves

      // The recognized words ran through the real pipeline — a real answer.
      expect(find.textContaining("It's "), findsWidgets);
    } finally {
      SpeechInput.override = null;
      QueryLog.i.resetForTest();
      await mesh.stop();
    }
  });

  testWidgets('voice: nothing heard goes back to idle — no card, nothing said', (
    tester,
  ) async {
    final (store, mesh) = await boot();
    final speaker = _FakeSpeechOutput();
    SpeechInput.override = () => _FakeSpeechInput(null);
    SpeechOutput.override = () => speaker;
    try {
      await tester.pumpWidget(harness(mesh));
      await tester.pump();

      await tester.tap(find.byTooltip('Speak your question'));
      await tester.pump();
      await tester.pump();

      // A tap that caught no words is not an event. Silence gave the
      // assistant nothing to answer, so the thread is untouched: no retry
      // card, nothing spoken, nothing run on the user's behalf.
      expect(find.textContaining('didn\'t catch'), findsNothing);
      expect(find.textContaining('Voice input isn\'t set up'), findsNothing);
      expect(speaker.said, isEmpty);
      expect(find.textContaining("It's "), findsNothing);
      // And the microphone is closed again.
      expect(find.byTooltip('Speak your question'), findsOneWidget);
      expect(find.byTooltip('Stop listening'), findsNothing);
    } finally {
      SpeechInput.override = null;
      SpeechOutput.override = null;
      QueryLog.i.resetForTest();
      await mesh.stop();
    }
  });

  testWidgets('voice: replies to spoken asks are read out loud — typed stays quiet', (tester) async {
    final (store, mesh) = await boot();
    final speaker = _FakeSpeechOutput();
    SpeechInput.override = () => _FakeSpeechInput('what time is it');
    SpeechOutput.override = () => speaker;
    try {
      await tester.pumpWidget(harness(mesh));
      await tester.pump();

      await tester.tap(find.byTooltip('Speak your question'));
      await tester.pump(); // listening
      await tester.pump(); // recognized text resolves

      // The spoken ask got a spoken answer — the reply was handed to TTS.
      expect(speaker.said, isNotEmpty);
      expect(speaker.said.last, startsWith("It's "));

      // The same ask typed afterwards stays quiet — no new utterance.
      final before = speaker.said.length;
      await ask(tester, 'what time is it');
      expect(speaker.said.length, before);
    } finally {
      SpeechInput.override = null;
      SpeechOutput.override = null;
      QueryLog.i.resetForTest();
      await mesh.stop();
    }
  });

  testWidgets('voice: the pill carries the listening ring, and the second tap '
      'takes the mic back', (tester) async {
    final (store, mesh) = await boot();
    final mic = _FakeSpeechInput(null, hold: true);
    SpeechInput.override = () => mic;
    try {
      await tester.pumpWidget(harness(mesh));
      await tester.pump();

      // Idle: an ordinary composer — the accent is nowhere on the pill.
      expect(_pillBorder(tester), isNot(_accent(tester)));

      await tester.tap(find.byTooltip('Speak your question'));
      await tester.pump();

      // Listening: the pill itself says so — accent ring, no words anywhere.
      expect(find.byTooltip('Stop listening'), findsOneWidget);
      expect(find.text('Listening…'), findsNothing);
      expect(_pillBorder(tester), _accent(tester));

      // The second tap stops the utterance: the ring goes out, the composer
      // is idle, and nothing was heard so nothing happened.
      await tester.tap(find.byTooltip('Stop listening'));
      await tester.pump();
      await tester.pump();
      expect(mic.stops, 1);
      expect(_pillBorder(tester), isNot(_accent(tester)));
      expect(find.byTooltip('Speak your question'), findsOneWidget);
    } finally {
      SpeechInput.override = null;
      QueryLog.i.resetForTest();
      await mesh.stop();
    }
  });

  testWidgets('voice: a slower spoken answer still speaks after a faster one', (tester) async {
    final (store, mesh) = await boot();
    final speaker = _FakeSpeechOutput();
    final brain = _GatedBrain();
    var heard = 'blorble one';
    SpeechInput.override = () => _FakeSpeechInput(heard);
    SpeechOutput.override = () => speaker;
    try {
      await tester.pumpWidget(harness(mesh, brain: brain));
      await tester.pump();
      await tester.pump();

      // Two rapid spoken unknown phrases — each opens a conversational
      // exchange that waits on the brain.
      await tester.tap(find.byTooltip('Speak your question'));
      await tester.pump();
      await tester.pump();
      expect(brain.gates, hasLength(1));
      heard = 'blorble two';
      await tester.tap(find.byTooltip('Speak your question'));
      await tester.pump();
      await tester.pump();
      expect(brain.gates, hasLength(2));

      // The second exchange answers first…
      brain.gates[1].complete((text: 'Second answer!', reachable: true));
      await tester.pump();
      await tester.pump();
      expect(speaker.said, ['Second answer!']);

      // …then the slower first exchange's reply lands mid-thread — and it
      // still speaks, because its card kept its spoken attribution.
      brain.gates[0].complete((text: 'First answer!', reachable: true));
      await tester.pump();
      await tester.pump();
      expect(speaker.said, ['Second answer!', 'First answer!']);
    } finally {
      SpeechInput.override = null;
      SpeechOutput.override = null;
      QueryLog.i.resetForTest();
      await mesh.stop();
    }
  });

  testWidgets('voice: a spoken unknown phrase gets a spoken brain answer — '
      'typed stays quiet', (tester) async {
    final (store, mesh) = await boot();
    final speaker = _FakeSpeechOutput();
    final brain = _RecordingBrain();
    SpeechInput.override = () => _FakeSpeechInput('blorble voice');
    SpeechOutput.override = () => speaker;
    try {
      await tester.pumpWidget(harness(mesh, brain: brain));
      await tester.pump();
      await tester.pump();

      // A spoken unknown phrase: heard → same pipeline as typing → the
      // brain answers → the answer is read out loud.
      await tester.tap(find.byTooltip('Speak your question'));
      await tester.pump();
      await tester.pump();
      expect(brain.replyCalls, 1);
      expect(find.textContaining('brain answer'), findsWidgets);
      expect(speaker.said, ['brain answer: rough days are allowed.']);

      // The same ask typed afterwards stays quiet — no new utterance.
      final before = speaker.said.length;
      await ask(tester, 'blorble typed');
      await tester.pump();
      await tester.pump();
      expect(brain.replyCalls, 2);
      expect(find.textContaining('brain answer'), findsWidgets);
      expect(speaker.said.length, before);
    } finally {
      SpeechInput.override = null;
      SpeechOutput.override = null;
      QueryLog.i.resetForTest();
      await mesh.stop();
    }
  });

  testWidgets('voice: a device without a speech service says so', (tester) async {
    final (store, mesh) = await boot();
    // No override — the real SpeechInput, on a desktop host: available is
    // false, so the mic must answer honestly instead of pretending.
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await tester.pumpWidget(harness(mesh));
      await tester.pump();

      await tester.tap(find.byTooltip('Speak your question'));
      await tester.pump();
      expect(find.textContaining('Voice input isn\'t set up'), findsWidgets);
      // And nothing was submitted — the thread stays on the honest answer.
      expect(find.textContaining("It's "), findsNothing);
    } finally {
      debugDefaultTargetPlatformOverride = null;
      QueryLog.i.resetForTest();
      await mesh.stop();
    }
  });

  testWidgets('a reminder fires by itself, is acknowledged, and survives a restart', (tester) async {
    final (store, mesh) = await boot();
    // A fixed clock: 7:59pm when asked, 8:01pm when the reminder is due.
    var now = DateTime(2026, 9, 5, 19, 59);
    Reminders.nowOverride = () => now;
    try {
      await tester.pumpWidget(harness(mesh));
      await tester.pump();

      // Setting it promises to say it back — nothing fires yet.
      await ask(tester, 'remind me to take out the trash at 8pm');
      expect(find.textContaining('Reminder set for 8:00pm'), findsOneWidget);
      expect(find.byKey(const ValueKey('reminder-banner')), findsNothing);
      expect(store.agentReminders, hasLength(1));

      // Time passes; the assistant keeps its promise by itself.
      now = now.add(const Duration(minutes: 2));
      await tester.pump(const Duration(seconds: 16)); // the periodic check
      expect(find.text('Reminder: take out the trash.'), findsWidgets);
      expect(find.byKey(const ValueKey('reminder-banner')), findsOneWidget);

      // Done acknowledges it; the reminder is spent — marked, one shot.
      await tester.tap(find.byTooltip('Done'));
      await tester.pump();
      expect(find.byKey(const ValueKey('reminder-banner')), findsNothing);
      expect(store.agentReminders, hasLength(1));
      expect(store.agentReminders.single, contains('"fired":true'));

      // A pending reminder made before a restart still fires afterwards.
      store.agentReminders = [
        '{"id":"r-seeded","text":"stretch","dueAt":"2026-09-05T19:58:00.000"}',
      ];
      now = now.add(const Duration(minutes: 1));
      await tester.pumpWidget(harness(mesh, key: UniqueKey()));
      await tester.pump();
      expect(find.text('Reminder: stretch.'), findsWidgets);
      expect(find.byKey(const ValueKey('reminder-banner')), findsOneWidget);
      expect(store.agentReminders, hasLength(1)); // spent, never again
      expect(store.agentReminders.single, contains('"fired":true'));

      // A spent line seeded from the store stays spent — no second ring.
      await tester.pumpWidget(harness(mesh, key: UniqueKey()));
      await tester.pump();
      expect(find.text('Reminder: stretch.'), findsNothing);
    } finally {
      Reminders.nowOverride = null;
      QueryLog.i.resetForTest();
      await mesh.stop();
    }
  });

  testWidgets('voice: a spoken call is confirmed by voice — typed runs directly', (tester) async {
    // The mesh identity is a phone (callPlace locally supported) and the
    // executor takes the Android branch: calls route through the phone
    // channel, which is unhandled here (answers "not available") — perfect
    // for asserting the confirmation gate, not the dial.
    final (store, mesh) = await boot(platform: 'android');
    // An enrolled voiceprint keeps the voice yes/no confirmation flow; with
    // no voiceprint a spoken action waits for a tap instead (tested elsewhere).
    SharedPreferences.setMockInitialValues(<String, Object>{
      'nexus.profile.onboarded': true,
    });
    SecureSecrets.setStoreForTesting(MemorySecretStore());
    await Voiceprint.save(
      Voiceprint(
        embedding: List<double>.generate(
          kVoiceprintDimensions,
          (int i) => i == 0 ? 1.0 : 0.0,
        ),
      ),
    );
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    var heard = 'call mom';
    SpeechInput.override = () => _FakeSpeechInput(heard);
    const phone = MethodChannel('dev.nexus.nexus/phone');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(phone, (call) async {
      if (call.method == 'callContact') {
        return {'placed': true, 'launched': false, 'message': 'Calling mom (fake).'};
      }
      return null;
    });
    try {
      await tester.pumpWidget(harness(mesh));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));

      // Spoken "call mom" must ask before dialing.
      await tester.tap(find.byTooltip('Speak your question'));
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('Say "yes" to confirm'), findsWidgets);

      // Spoken "no" cancels — nothing was dialed.
      heard = 'no';
      await tester.tap(find.byTooltip('Speak your question'));
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('Cancelled — nothing was sent.'), findsWidgets);

      // Typed "call mom" skips the confirmation entirely (the user wrote
      // what they meant) and goes straight to the device.
      await ask(tester, 'call mom');
      await tester.pump();
      await tester.pump(); // the self-run's outcome lands a beat later
      expect(find.textContaining('Say "yes" to confirm'), findsNothing);
      // It RAN straight away — no confirmation, right to the device.
      expect(find.textContaining('Calling mom (fake)'), findsWidgets);
    } finally {
      SecureSecrets.setStoreForTesting(MemorySecretStore());
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(phone, null);
      debugDefaultTargetPlatformOverride = null;
      SpeechInput.override = null;
      QueryLog.i.resetForTest();
      await mesh.stop();
    }
  });

  testWidgets('"did you mean?" for a contact: yes calls the match and learns it', (tester) async {
    final (store, mesh) = await boot(platform: 'android');
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    var calls = 0;
    const phone = MethodChannel('dev.nexus.nexus/phone');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(phone, (call) async {
      if (call.method == 'callContact') {
        calls++;
        if (calls == 1) {
          return {
            'placed': false,
            'launched': false,
            'candidates': ['Alex'],
            'message':
                'No contact named "alx" on this device. Did you mean "Alex"?',
          };
        }
        return {'placed': true, 'launched': false, 'message': 'Calling Alex.'};
      }
      return null;
    });
    try {
      await tester.pumpWidget(harness(mesh));
      await tester.pump();

      await ask(tester, 'call alx');
      await tester.pump();
      await tester.pump(); // the self-run's outcome lands a beat later
      expect(find.textContaining('Did you mean "Alex"'), findsWidgets);

      // "yes" calls the suggestion — and remembers the wording.
      await ask(tester, 'yes');
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('Calling Alex'), findsWidgets);
      expect(calls, 2);
      expect(
        store.agentFacts.any(
          (f) => f.text.toLowerCase() == 'alx means alex',
        ),
        isTrue,
      );
      // The alias came from Nexus's own rule, off an answer the user gave —
      // not from the user typing it, and the memory says so.
      expect(
        store.agentFacts
            .firstWhere((f) => f.text.toLowerCase() == 'alx means alex')
            .stamp
            .origin,
        MemoryOrigin.system,
      );

      // The alias persists into the service: next "call alx" names Alex
      // without any question.
      await ask(tester, 'call alx');
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('Calling Alex'), findsWidgets);
      expect(calls, 3);
    } finally {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(phone, null);
      debugDefaultTargetPlatformOverride = null;
      QueryLog.i.resetForTest();
      await mesh.stop();
    }
  });

  testWidgets(
    'a request for missing information is a question card, never "Done"',
    (tester) async {
      // The playtest defect: "call mom" on a desktop with no phone taught
      // answered "I don't have a number for \"mom\" yet…" — a request for the
      // number — under a card labelled "Done". The chip and the sentence have
      // to agree: something Nexus still needs from the user is a question.
      final (store, mesh) = await boot();
      try {
        await tester.pumpWidget(harness(mesh));
        await tester.pump();

        await ask(tester, 'call mom');
        await tester.pump(const Duration(milliseconds: 400));

        expect(find.text('Question'), findsOneWidget);
        expect(find.text('Done'), findsNothing);
        expect(find.textContaining('Teach me'), findsOneWidget);
        // And it is answerable: the taught number is surfaced on the retry.
        await ask(tester, 'remember that mom is 0612345678');
        await tester.pump(const Duration(milliseconds: 200));
        expect(store.agentFacts.any((f) => f.text.contains('0612345678')), isTrue);
      } finally {
        QueryLog.i.resetForTest();
        await mesh.stop();
      }
    },
  );

  testWidgets(
    'the catalogue answers a part of itself on the real screen',
    (tester) async {
      // "what can you do" used to answer with all 47 capabilities at once,
      // which is a wall rather than an answer. Asking about one part has to
      // reach that part, through the same surface a person types into.
      final (store, mesh) = await boot();
      try {
        await tester.pumpWidget(harness(mesh));
        await tester.pump();

        // The short answer, and the invitation to hear any area in full.
        await ask(tester, 'what can you do');
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.textContaining('Here is what I can do:'), findsOneWidget);
        expect(find.textContaining('Your things:'), findsOneWidget);
        expect(find.textContaining('what can you do with your day'), findsWidgets);
        // It is not the wall: the full catalogue names many things the
        // summary does not.
        expect(find.textContaining('bluetooth off'), findsNothing);

        // One part of it, in full.
        await ask(tester, 'what can you do with music');
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.textContaining('Media:'), findsOneWidget);
        expect(find.textContaining('"next"'), findsOneWidget);

        // A part it has nothing for says so instead of inventing one.
        // "rockets" names no capability or section and is not a word a
        // later capability is expected to grow into.
        await ask(tester, 'what can you do with rockets');
        await tester.pump(const Duration(milliseconds: 400));
        expect(
          find.textContaining('I don\'t have anything listed for "rockets" yet'),
          findsOneWidget,
        );
        expect(find.textContaining('Everyday tasks'), findsWidgets);
      } finally {
        QueryLog.i.resetForTest();
        await mesh.stop();
      }
    },
  );

  testWidgets(
    'a sentence that names only a device asks who, on the real screen',
    (tester) async {
      // "text on my phone" was answered as a confident text to a contact
      // called "my phone". Nobody to send to is a question, not an action.
      final (store, mesh) = await boot();
      try {
        await tester.pumpWidget(harness(mesh));
        await tester.pump();

        await ask(tester, 'text on my phone');
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('Question'), findsOneWidget);
        expect(find.textContaining('Who should I text?'), findsOneWidget);
        expect(find.textContaining('Opening text'), findsNothing);
      } finally {
        QueryLog.i.resetForTest();
        await mesh.stop();
      }
    },
  );
}

/// The colour the composer pill is wearing right now — the listening
/// indicator, read off the widget that is actually on screen rather than off
/// a flag the test could be fooling itself with.
Color _pillBorder(WidgetTester tester) {
  final pill = tester.widget<AnimatedContainer>(
    find.byKey(const ValueKey('composer-pill')),
  );
  final decoration = pill.decoration! as BoxDecoration;
  return decoration.border!.top.color;
}

/// The accent the pill turns to while it listens.
Color _accent(WidgetTester tester) =>
    NexusPalette.of(tester.element(find.byKey(const ValueKey('composer-pill')))).accent;
