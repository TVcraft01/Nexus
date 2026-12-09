// The transport's two halves, without a socket in sight.
//
// The PC half is [PcGateway]: what it runs, what it refuses, and the one
// question it must ask the owner before a saved command runs from a phone.
//
// The phone half is [PcRemote]: the answer on screen is the PC's own sentence,
// a refusal is shown as a refusal, and a PC that never answers produces a plain
// message instead of a success.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/agent_contract.dart';
import 'package:nexus/core/pc_control.dart';
import 'package:nexus/core/pc_gateway.dart';
import 'package:nexus/core/pc_remote.dart';
import 'package:nexus/mesh/mesh_service.dart'
    show agentResultFromPayload, agentResultPayload, refusePeerActionFrame;

class _Spy {
  final List<(String, List<String>)> started = <(String, List<String>)>[];

  /// Where each command would have run, so the saved working folder is provable.
  final List<String?> startedIn = <String?>[];
  int exitCode = 0;

  Future<int> call(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) async {
    started.add((executable, arguments));
    startedIn.add(workingDirectory);
    return exitCode;
  }
}

void main() {
  const List<PcSavedCommand> saved = <PcSavedCommand>[
    PcSavedCommand(id: 'build', name: 'Build the site', command: 'make site'),
  ];

  late Directory shared;

  setUp(() {
    shared = Directory.systemTemp.createTempSync('nexus_gateway');
  });

  tearDown(() {
    if (shared.existsSync()) shared.deleteSync(recursive: true);
  });

  PcGateway gateway(
    _Spy spy, {
    Set<String> approved = const <String>{},
    void Function(String id)? remember,
  }) => PcGateway(
    control: PcControl(
      platform: 'linux',
      commands: saved,
      roots: <String>[shared.path],
      run: spy.call,
      windowTitles: (String _) async => const <String>['Firefox — docs'],
    ),
    approved: approved,
    remember: remember,
  );

  AgentRequest request(String action, Map<String, dynamic> arguments) =>
      AgentRequest(
        requestId: 'r-1',
        target: 'local',
        action: action,
        arguments: arguments,
      );

  test('a saved command needs the owner\'s first yes, and runs after it',
      () async {
    final _Spy spy = _Spy();
    final List<String> remembered = <String>[];
    final PcGateway pc = gateway(spy, remember: remembered.add);

    final PcOutcome first = await pc.handle(
      request(PcActions.runSaved, <String, dynamic>{'id': 'build'}),
    );
    expect(first.needsConfirm, isTrue);
    expect(first.message, contains('Build the site'));
    expect(spy.started, isEmpty, reason: 'nothing runs before the yes');

    final PcOutcome second = await pc.confirmed(
      request(PcActions.runSaved, <String, dynamic>{'id': 'build'}),
    );
    expect(second.ok, isTrue, reason: second.message);
    expect(spy.started.single.$2, <String>['-c', 'make site']);
    expect(remembered, <String>['build']);

    // The yes is remembered: the next request runs without asking again.
    final PcOutcome third = await pc.handle(
      request(PcActions.runSaved, <String, dynamic>{'id': 'build'}),
    );
    expect(third.ok, isTrue);
    expect(spy.started, hasLength(2));
  });

  test('shell text in the arguments is refused before anything runs', () async {
    final _Spy spy = _Spy();
    final PcGateway pc = gateway(spy);

    final PcOutcome outcome = await pc.handle(
      request(PcActions.runSaved, <String, dynamic>{
        'id': 'build',
        'command': 'rm -rf ~',
      }),
    );

    expect(outcome.refused, isTrue);
    expect(outcome.message, kPcNoShellText);
    expect(spy.started, isEmpty);
  });

  test('an id that is not saved is refused', () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await gateway(spy).handle(
      request(PcActions.runSaved, <String, dynamic>{'id': 'nope'}),
    );

    expect(outcome.refused, isTrue);
    expect(spy.started, isEmpty);
  });

  test('a path outside the owner\'s folders is refused', () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await gateway(spy).handle(
      request(PcActions.openPath, <String, dynamic>{'path': '/etc'}),
    );

    expect(outcome.refused, isTrue);
    expect(spy.started, isEmpty);
  });

  test('an action that is not a PC verb is not answered by the gateway',
      () async {
    final _Spy spy = _Spy();
    expect(PcGateway.handles(AgentActions.appOpen), isFalse);
    expect(PcGateway.handles(PcActions.openPath), isTrue);

    final PcOutcome outcome = await gateway(spy).handle(
      request(AgentActions.appOpen, <String, dynamic>{'query': 'chrome'}),
    );
    expect(outcome.refused, isTrue);
    expect(spy.started, isEmpty);
  });

  test('a request from an unpaired identity is dropped, and the log says so',
      () {
    // The gate the mesh applies before a frame becomes a request at all.
    expect(refusePeerActionFrame(encrypted: true, paired: true), isNull);

    final String? unpaired = refusePeerActionFrame(
      encrypted: true,
      paired: false,
    );
    expect(unpaired, isNotNull);
    expect(unpaired, contains('not paired'));

    final String? plain = refusePeerActionFrame(
      encrypted: false,
      paired: true,
    );
    expect(plain, isNotNull);
    expect(plain, contains('not encrypted'));
  });

  group('what the phone shows', () {
    test('the PC\'s own refusal is what is on screen', () async {
      final PcRemote remote = PcRemote(
        pcName: 'Studio',
        send: (AgentRequest _) async => const AgentDispatchResult(
          status: AgentResultStatus.denied,
          message: 'That path is outside the folders this PC shares.',
        ),
      );

      final PcOutcome outcome = await remote.openPath('/etc');

      expect(outcome.refused, isTrue);
      expect(outcome.message, 'That path is outside the folders this PC shares.');
    });

    test('a success is the PC\'s sentence too', () async {
      final PcRemote remote = PcRemote(
        pcName: 'Studio',
        send: (AgentRequest _) async => const AgentDispatchResult(
          status: AgentResultStatus.succeeded,
          message: 'Opened it on the PC.',
        ),
      );

      final PcOutcome outcome = await remote.openPath('/home/sam/Documents');

      expect(outcome.ok, isTrue);
      expect(outcome.message, 'Opened it on the PC.');
    });

    test('a PC that never answers gets a plain timeout, not a success',
        () async {
      final PcRemote remote = PcRemote(
        pcName: 'Studio',
        timeout: const Duration(milliseconds: 30),
        send: (AgentRequest _) => Completer<AgentDispatchResult?>().future,
      );

      final PcOutcome outcome = await remote.runSaved('build');

      expect(outcome.ok, isFalse);
      expect(outcome.refused, isTrue);
      expect(outcome.message, kPcNoAnswer('Studio'));
      expect(outcome.message, contains('nothing was run'));
    });

    test('a channel that cannot deliver says so, and runs nothing', () async {
      final PcRemote remote = PcRemote(
        pcName: 'Studio',
        send: (AgentRequest _) async => null,
      );

      final PcOutcome outcome = await remote.focusWindow('Firefox');

      expect(outcome.ok, isFalse);
      expect(outcome.message, contains('did not confirm'));
    });

    test('the three requests carry the three keys, and nothing else',
        () async {
      final List<AgentRequest> sent = <AgentRequest>[];
      final PcRemote remote = PcRemote(
        pcName: 'Studio',
        send: (AgentRequest request) async {
          sent.add(request);
          return const AgentDispatchResult(
            status: AgentResultStatus.succeeded,
            message: 'ok',
          );
        },
      );

      await remote.openPath('/a');
      await remote.focusWindow('b');
      await remote.runSaved('c');

      expect(sent.map((AgentRequest r) => r.action), <String>[
        AgentActions.pcOpenPath,
        AgentActions.pcFocusWindow,
        AgentActions.pcRunSaved,
      ]);
      expect(sent[0].arguments, <String, dynamic>{'path': '/a'});
      expect(sent[1].arguments, <String, dynamic>{'title': 'b'});
      expect(sent[2].arguments, <String, dynamic>{'id': 'c'});
    });
  });

  test('the command saved on the PC appears on the phone, without its text',
      () async {
    final PcGateway pc = gateway(_Spy());

    // The PC answers the listing…
    final PcOutcome listed = await pc.handle(
      request(PcActions.listShared, const <String, dynamic>{}),
    );
    expect(listed.ok, isTrue, reason: listed.message);

    // …and the phone reads what crossed the wire, not what it hoped for.
    final PcOutcome onPhone = await PcRemote(
      pcName: 'Studio',
      send: (AgentRequest _) async => AgentDispatchResult(
        status: AgentResultStatus.succeeded,
        message: listed.message,
        data: listed.data,
      ),
    ).listShared();

    expect(onPhone.shares, isNotNull);
    final PcShares shares = onPhone.shares!;
    expect(shares.commands.single.id, 'build');
    expect(shares.commands.single.name, 'Build the site');
    expect(shares.folders.single.path, shared.path);
    expect(onPhone.data.toString(), isNot(contains('make site')));
  });

  test('a listing the PC refuses reaches the phone in the PC\'s words',
      () async {
    final PcOutcome outcome = await PcRemote(
      pcName: 'Studio',
      send: (AgentRequest _) async => const AgentDispatchResult(
        status: AgentResultStatus.denied,
        message: 'No folder is shared from this PC yet, so there is nothing to '
            'list.',
      ),
    ).listShared();

    expect(outcome.refused, isTrue);
    expect(outcome.shares, isNull, reason: 'a refusal carries no list');
    expect(outcome.message, contains('No folder is shared from this PC'));
  });

  test('a listing request from an unpaired identity is dropped', () {
    // The same gate every PC request passes: the listing verbs are new ids on
    // the same frame, so nothing about them is trusted more than the rest.
    expect(PcGateway.handles(PcActions.listShared), isTrue);
    expect(PcGateway.handles(PcActions.browseFolder), isTrue);
    expect(refusePeerActionFrame(encrypted: true, paired: true), isNull);
    expect(
      refusePeerActionFrame(encrypted: true, paired: false),
      isNotNull,
    );
    expect(
      refusePeerActionFrame(encrypted: false, paired: true),
      isNotNull,
    );
  });

  test('a listing survives the wire, and a plain answer carries no data', () {
    const PcShares shares = PcShares(
      folders: <PcFolderShare>[
        PcFolderShare(name: 'Documents', path: '/home/sam/Documents'),
      ],
      commands: <PcCommandBrief>[PcCommandBrief(id: 'build', name: 'Build')],
    );
    final Map<String, dynamic> payload = agentResultPayload(
      AgentDispatchResult(
        status: AgentResultStatus.succeeded,
        message: 'This PC has 1 shared folder and 1 saved command.',
        data: shares.toJson(),
      ),
      'r-9',
    );

    final AgentDispatchResult read = agentResultFromPayload(payload);
    expect(read.status, AgentResultStatus.succeeded);
    expect(read.data?['folders'], isA<List<dynamic>>());
    expect(read.data?['commands'], isA<List<dynamic>>());
    expect(
      PcShares.fromJson(read.data)?.commands.single.id,
      'build',
      reason: 'the list the phone reads is the list the PC sent',
    );

    // An ordinary answer stays an ordinary answer: no empty data key on the
    // wire, so nothing downstream has to tell "none" from "empty".
    final Map<String, dynamic> plain = agentResultPayload(
      const AgentDispatchResult(
        status: AgentResultStatus.succeeded,
        message: 'Opened it on the PC.',
      ),
      'r-10',
    );
    expect(plain.containsKey('data'), isFalse);
    expect(agentResultFromPayload(plain).data, isNull);
  });
}
