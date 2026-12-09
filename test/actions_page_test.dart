// The actions page: a job in one tap, and the owner's own buttons.
//
// Every test here fails a behaviour the page promises: a group per job, a tap
// that really sends the request, an honest line where a runner is missing, a
// saved button that runs the action it was saved with and nothing else, and a
// button list the owner can rename and delete.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/action_jobs.dart';
import 'package:nexus/core/agent_contract.dart';
import 'package:nexus/core/device_actions.dart' show ActionResult;
import 'package:nexus/core/pc_control.dart'
    show
        PcCommandBrief,
        PcFolderEntry,
        PcFolderListing,
        PcFolderShare,
        PcShares;
import 'package:nexus/core/pc_remote.dart' show PcRemote;
import 'package:nexus/core/local_ai_service.dart';
import 'package:nexus/core/saved_buttons.dart';
import 'package:nexus/core/store.dart';
import 'package:nexus/ui/actions_page.dart';

/// Records what a tap actually asked this device to do.
class _Recorder {
  final List<AgentRequest> requests = <AgentRequest>[];

  Future<ActionResult> call(AgentRequest request) async {
    requests.add(request);
    return ActionResult(true, 'Ran ${request.action}.');
  }
}

/// A brain that refuses to exist. Nothing on this page may build a model, so a
/// test that swaps the model for this one proves the page never asks for it.
class _ExplodingBrain implements LocalAiService {
  const _ExplodingBrain();

  @override
  Future<String> generateResponse(String prompt) async =>
      throw StateError('the actions page asked a model for an answer');

  @override
  Stream<String> generateResponseStream(
    String prompt, {
    List<AiTurn> history = const <AiTurn>[],
  }) =>
      Stream<String>.error(
        StateError('the actions page asked a model for an answer'),
      );
}

void main() {
  late Directory dir;
  late NexusStore store;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nexus_actions');
    store = NexusStore(explicitPath: '${dir.path}/store.json');
    LocalAiService.override = () => const _ExplodingBrain();
  });

  tearDown(() {
    LocalAiService.override = null;
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Future<_Recorder> pumpPage(
    WidgetTester tester, {
    NexusStore? pageStore,
    bool withRunner = true,
    String platform = 'android',
    PcRemote? pc,
    String pcReason = '',
  }) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final _Recorder recorder = _Recorder();
    await tester.pumpWidget(
      MaterialApp(
        home: ActionsPage(
          run: withRunner ? recorder.call : null,
          store: pageStore,
          platform: platform,
          pc: pc,
          pcReason: pcReason,
        ),
      ),
    );
    await tester.pumpAndSettle();
    return recorder;
  }

  testWidgets('each job a person has is a heading, in their words',
      (WidgetTester tester) async {
    await pumpPage(tester);

    final List<(ActionJob, List<JobAction>)> groups = actionsByJob(
      platform: 'android',
    );
    expect(groups, isNotEmpty);
    for (final (ActionJob job, List<JobAction> _) in groups) {
      final Finder heading = find.text(job.label);
      await tester.scrollUntilVisible(
        heading,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(heading, findsOneWidget, reason: 'the ${job.label} heading');
    }
  });

  // One test per job: the first action in the group runs, and it runs the
  // action the registry named for that sentence — not something adjacent.
  for (final ActionJob job in ActionJob.values) {
    testWidgets('${job.label}: one tap runs the action in the row',
        (WidgetTester tester) async {
      final List<JobAction> actions = <JobAction>[
        for (final (ActionJob group, List<JobAction> inGroup)
            in actionsByJob(platform: 'android'))
          if (group == job) ...inGroup,
      ];
      // A job this platform has nothing for is not drawn, so there is nothing
      // to tap: that is the rule, not a skipped test.
      if (actions.isEmpty) return;

      final _Recorder recorder = await pumpPage(tester);
      final Finder row = find.byKey(nexusActionRowKey(actions.first.id));
      await tester.scrollUntilVisible(
        row,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(row);
      await tester.pumpAndSettle();

      expect(recorder.requests, hasLength(1));
      expect(recorder.requests.single.action, actions.first.id);
      expect(find.text('Ran ${actions.first.id}.'), findsOneWidget);
    });
  }

  testWidgets('with no PC paired, the reason stands where the controls would', (
    WidgetTester tester,
  ) async {
    await pumpPage(tester);

    final Finder scrollable = find.byType(Scrollable).first;
    await tester.scrollUntilVisible(
      find.text('On your PC'),
      200,
      scrollable: scrollable,
    );
    expect(find.text('On your PC'), findsOneWidget);
    expect(find.text(kNexusNoPcText), findsOneWidget);
    // And no control that would refuse the tap.
    expect(find.byKey(kNexusPcOpenButton), findsNothing);
    expect(find.text('Window title'), findsNothing);
  });

  testWidgets('a paired PC gets the three controls, and its refusal is shown', (
    WidgetTester tester,
  ) async {
    final List<AgentRequest> asked = <AgentRequest>[];
    final PcRemote pc = PcRemote(
      pcName: 'Studio',
      send: (AgentRequest request) async {
        asked.add(request);
        switch (request.action) {
          case AgentActions.pcList:
            return AgentDispatchResult(
              status: AgentResultStatus.succeeded,
              message: 'This PC has 1 shared folder and 1 saved command.',
              data: const PcShares(
                folders: <PcFolderShare>[
                  PcFolderShare(name: 'Documents', path: '/home/sam/Documents'),
                ],
                commands: <PcCommandBrief>[
                  PcCommandBrief(id: 'build', name: 'Build the site'),
                ],
              ).toJson(),
            );
          case AgentActions.pcBrowse:
            return AgentDispatchResult(
              status: AgentResultStatus.succeeded,
              message: 'That folder has 2 items.',
              data: PcFolderListing(
                path: '/home/sam/Documents',
                entries: const <PcFolderEntry>[
                  PcFolderEntry(
                    name: 'projects',
                    path: '/home/sam/Documents/projects',
                    isFolder: true,
                  ),
                  PcFolderEntry(
                    name: 'report.pdf',
                    path: '/home/sam/Documents/report.pdf',
                    isFolder: false,
                  ),
                ],
              ).toJson(),
            );
          default:
            return const AgentDispatchResult(
              status: AgentResultStatus.denied,
              message: 'That path is outside the folders this PC shares.',
            );
        }
      },
    );
    await pumpPage(tester, pc: pc);
    final Finder scrollable = find.byType(Scrollable).first;

    await tester.scrollUntilVisible(
      find.text('Open a file or folder'),
      200,
      scrollable: scrollable,
    );
    await tester.scrollUntilVisible(
      find.text('Focus a window'),
      200,
      scrollable: scrollable,
    );
    expect(find.text('Focus a window'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Run a command you saved'),
      200,
      scrollable: scrollable,
    );
    expect(find.text('Run a command you saved'), findsOneWidget);

    // The file picker is built from the list the PC sent, not from a guess.
    await tester.ensureVisible(find.byKey(kNexusPcOpenButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(kNexusPcOpenButton));
    await tester.pumpAndSettle();
    expect(find.byKey(kNexusPcBrowserSheet), findsOneWidget);
    expect(find.text('projects'), findsOneWidget);
    expect(find.text('report.pdf'), findsOneWidget);

    await tester.tap(
      find.byKey(
        nexusPcBrowserEntryKey('/home/sam/Documents/report.pdf'),
      ),
    );
    await tester.pumpAndSettle();

    expect(asked.last.action, AgentActions.pcOpenPath);
    expect(asked.last.arguments, <String, dynamic>{
      'path': '/home/sam/Documents/report.pdf',
    });
    // The PC's own sentence is what the person sees — not a made-up success.
    expect(
      find.text('That path is outside the folders this PC shares.'),
      findsOneWidget,
    );
  });

  testWidgets("the command picker lists the PC's commands, and sends its id", (
    WidgetTester tester,
  ) async {
    final List<AgentRequest> asked = <AgentRequest>[];
    final PcRemote pc = PcRemote(
      pcName: 'Studio',
      send: (AgentRequest request) async {
        asked.add(request);
        if (request.action == AgentActions.pcList) {
          return AgentDispatchResult(
            status: AgentResultStatus.succeeded,
            message: 'This PC has 1 saved command.',
            data: const PcShares(
              folders: <PcFolderShare>[],
              commands: <PcCommandBrief>[
                PcCommandBrief(id: 'build', name: 'Build the site'),
              ],
            ).toJson(),
          );
        }
        return const AgentDispatchResult(
          status: AgentResultStatus.succeeded,
          message: 'Ran "Build the site" on the PC.',
        );
      },
    );
    await pumpPage(tester, pc: pc);

    await tester.scrollUntilVisible(
      find.byKey(kNexusPcRunButton),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(find.byKey(kNexusPcRunButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(kNexusPcRunButton));
    await tester.pumpAndSettle();

    // The name comes from the PC; the id is what a tap sends.
    expect(find.text('Build the site'), findsOneWidget);
    await tester.tap(find.byKey(nexusPcCommandPickKey('build')));
    await tester.pumpAndSettle();

    expect(asked.last.action, AgentActions.pcRunSaved);
    expect(asked.last.arguments, <String, dynamic>{'id': 'build'});
    expect(find.text('Ran "Build the site" on the PC.'), findsOneWidget);
  });

  testWidgets('a PC that shares nothing says so, in its own words', (
    WidgetTester tester,
  ) async {
    final PcRemote pc = PcRemote(
      pcName: 'Studio',
      send: (AgentRequest request) async => AgentDispatchResult(
        status: AgentResultStatus.succeeded,
        message: 'This PC shares no folders yet and has no saved commands.',
        data: const PcShares(
          folders: <PcFolderShare>[],
          commands: <PcCommandBrief>[],
        ).toJson(),
      ),
    );
    await pumpPage(tester, pc: pc);

    await tester.scrollUntilVisible(
      find.byKey(kNexusPcOpenButton),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(find.byKey(kNexusPcOpenButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(kNexusPcOpenButton));
    await tester.pumpAndSettle();

    // No list is invented: the page names the fix on the PC instead.
    expect(find.text(kNexusPcNoFolders), findsOneWidget);
    expect(find.byKey(kNexusPcBrowserSheet), findsNothing);
  });

  testWidgets('with no runner the reason is on screen, not a dead list',
      (WidgetTester tester) async {
    await pumpPage(tester, withRunner: false);

    expect(find.text(kNexusNoRunnerText), findsOneWidget);
    expect(find.byType(InkWell), findsNothing);
  });

  testWidgets('a saved button runs what it was saved with, and no model',
      (WidgetTester tester) async {
    SavedButtons.write(store, <SavedButton>[
      const SavedButton(
        id: 'b1',
        phrase: 'Call Sam',
        action: AgentActions.callPlace,
        arguments: <String, dynamic>{'contact': 'Sam'},
      ),
    ]);

    final _Recorder recorder = await pumpPage(tester, pageStore: store);
    final Finder row = find.byKey(nexusSavedButtonKey('b1'));
    await tester.scrollUntilVisible(
      row,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(row);
    await tester.pumpAndSettle();

    expect(recorder.requests, hasLength(1));
    final AgentRequest request = recorder.requests.single;
    expect(request.action, AgentActions.callPlace);
    expect(request.arguments['contact'], 'Sam');
    // The phrase is a label: it is never sent as text to be understood again.
    expect(request.arguments.values, isNot(contains('Call Sam')));
  });

  testWidgets('the owner writes a phrase, picks an action, and can rename and '
      'delete it', (WidgetTester tester) async {
    await pumpPage(tester, pageStore: store);

    final Finder scrollable = find.byType(Scrollable).first;
    await tester.scrollUntilVisible(
      find.text('New button'),
      200,
      scrollable: scrollable,
    );
    // The list says what to do rather than showing nothing: a page with no
    // buttons is an invitation, not an empty shelf.
    expect(find.text(kNexusNoButtonsText), findsOneWidget);

    await tester.tap(find.text('New button'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Wake the house');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('Wake the house'),
      200,
      scrollable: scrollable,
    );
    expect(find.text('Wake the house'), findsOneWidget);
    expect(SavedButtons.read(store), hasLength(1));
    expect(SavedButtons.read(store).single.phrase, 'Wake the house');

    // Rename: the phrase changes, the action does not.
    final SavedButton saved = SavedButtons.read(store).single;
    await tester.tap(
      find.descendant(
        of: find.byKey(nexusSavedButtonKey(saved.id)),
        matching: find.byIcon(Icons.edit_outlined),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Good night');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('Good night'),
      200,
      scrollable: scrollable,
    );
    expect(find.text('Good night'), findsOneWidget);
    expect(SavedButtons.read(store).single.action, saved.action);
    expect(SavedButtons.read(store).single.arguments, saved.arguments);

    // Delete: the row and the stored entry both go.
    await tester.tap(
      find.descendant(
        of: find.byKey(nexusSavedButtonKey(saved.id)),
        matching: find.byIcon(Icons.delete_outline),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Good night'), findsNothing);
    expect(SavedButtons.read(store), isEmpty);
    await tester.scrollUntilVisible(
      find.text('New button'),
      200,
      scrollable: scrollable,
    );
    expect(find.text(kNexusNoButtonsText), findsOneWidget);
  });

  group('the saved-button rules, without a screen', () {
    test('a button keeps the arguments its action example carried', () {
      final JobAction call = <JobAction>[
        for (final (ActionJob _, List<JobAction> inGroup)
            in actionsByJob(platform: 'android'))
          ...inGroup.where((JobAction a) => a.id == AgentActions.callPlace),
      ].first;

      final SavedButton? button = SavedButtons.create(
        id: 'b1',
        phrase: 'Call Sam',
        actionId: AgentActions.callPlace,
        example: 'call Sam',
      );

      expect(button, isNotNull);
      expect(button!.action, AgentActions.callPlace);
      // The interpreter's arguments are normalized lower-case; what matters is
      // that the name travelled into the saved action.
      expect(button.arguments['contact'], 'sam');
      expect(call.sentence.isNotEmpty, isTrue);
    });

    test('a phrase with no action is not a button', () {
      expect(
        SavedButtons.create(
          id: 'b1',
          phrase: '   ',
          actionId: AgentActions.callPlace,
          example: 'call Sam',
        ),
        isNull,
      );
    });

    test('an unreadable stored entry is skipped, not drawn', () {
      store.savedButtons = <String>[
        'not json at all',
        '{"id":"b2"}',
        '{"id":"b3","phrase":"Lights","action":"device.flashlight"}',
      ];

      final List<SavedButton> buttons = SavedButtons.read(store);
      expect(buttons, hasLength(1));
      expect(buttons.single.id, 'b3');
    });

    test('renaming a button never changes the action', () {
      const SavedButton button = SavedButton(
        id: 'b1',
        phrase: 'Old',
        action: AgentActions.appOpen,
        arguments: <String, dynamic>{'query': 'chrome'},
      );

      final SavedButton renamed = SavedButtons.rename(button, 'New');
      expect(renamed.phrase, 'New');
      expect(renamed.action, button.action);
      expect(renamed.arguments, button.arguments);
    });
  });
}
