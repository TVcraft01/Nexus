// What a paired phone may ask a PC to do — and the one thing it may never do.
//
// The three verbs are checked one by one, on both platforms, and the shell-text
// refusal is checked on the request that would otherwise be the dangerous one:
// "run this command", with the command in the payload.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/pc_control.dart';
import 'package:nexus/core/store.dart';

/// Records every process the control would have started.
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
  late Directory elsewhere;

  setUp(() {
    shared = Directory.systemTemp.createTempSync('nexus_shared');
    elsewhere = Directory.systemTemp.createTempSync('nexus_elsewhere');
  });

  tearDown(() {
    for (final Directory dir in <Directory>[shared, elsewhere]) {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    }
  });

  PcControl control(
    _Spy spy, {
    String platform = 'linux',
    List<PcSavedCommand> commands = saved,
    List<String>? roots,
    List<String> windows = const <String>['Firefox — docs'],
  }) => PcControl(
    platform: platform,
    commands: commands,
    roots: roots ?? <String>[shared.path],
    run: spy.call,
    windowTitles: (String _) async => windows,
  );

  test('opening a folder inside a shared one opens it, on Linux', () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(spy).run(
      PcRequest(verb: PcVerb.openPath, path: shared.path),
    );

    expect(outcome.ok, isTrue, reason: outcome.message);
    expect(spy.started.single.$1, 'xdg-open');
    expect(spy.started.single.$2, <String>[shared.path]);
  });

  test('a path outside the folders the owner shared is refused', () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(spy).run(
      PcRequest(verb: PcVerb.openPath, path: elsewhere.path),
    );

    expect(outcome.refused, isTrue);
    expect(outcome.message, contains('outside the folders this PC shares'));
    expect(spy.started, isEmpty);
  });

  test('a path that climbs out with .. is outside, however it is spelled',
      () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(spy).run(
      PcRequest(
        verb: PcVerb.openPath,
        path: '${shared.path}/../${elsewhere.path.split('/').last}',
      ),
    );

    expect(outcome.refused, isTrue);
    expect(spy.started, isEmpty);
  });

  test('a path that no longer exists is refused', () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(spy).run(
      PcRequest(verb: PcVerb.openPath, path: '${shared.path}/gone.txt'),
    );

    expect(outcome.refused, isTrue);
    expect(outcome.message, contains('does not exist'));
  });

  test('opening a folder works on Windows too', () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(
      spy,
      platform: 'windows',
      roots: <String>[shared.path],
    ).run(PcRequest(verb: PcVerb.openPath, path: shared.path));

    expect(outcome.ok, isTrue, reason: outcome.message);
    expect(spy.started.single.$1, 'cmd');
    expect(spy.started.single.$2.first, '/c');
  });

  test('focusing a window asks the window manager, on Linux', () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(spy).run(
      const PcRequest(verb: PcVerb.focusWindow, title: 'Firefox'),
    );

    expect(outcome.ok, isTrue, reason: outcome.message);
    expect(spy.started.single.$1, 'wmctrl');
    expect(spy.started.single.$2, <String>['-a', 'Firefox']);
  });

  test('a window title that is not open is refused, and nothing moves',
      () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(spy).run(
      const PcRequest(verb: PcVerb.focusWindow, title: 'Photoshop'),
    );

    expect(outcome.refused, isTrue);
    expect(outcome.message, contains('No open window matches'));
    expect(spy.started, isEmpty);
  });

  test('focusing a window is refused on Windows, and says why', () async {
    final _Spy spy = _Spy();
    final String? reason = control(
      spy,
      platform: 'windows',
    ).refuse(const PcRequest(verb: PcVerb.focusWindow, title: 'Firefox'));

    expect(reason, isNotNull);
    expect(reason, contains('Windows'));
    expect(reason, contains('Linux'));
    expect(spy.started, isEmpty);
  });

  test('a saved command runs the text stored on the PC', () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(spy).run(
      const PcRequest(verb: PcVerb.runSavedCommand, id: 'build'),
    );

    expect(outcome.ok, isTrue, reason: outcome.message);
    expect(spy.started.single.$1, 'sh');
    expect(spy.started.single.$2, <String>['-c', 'make site']);
    expect(outcome.message, contains('Build the site'));
  });

  test('shell text sent with a request is refused, and nothing runs', () async {
    final _Spy spy = _Spy();
    // The payload names a real saved command AND carries its own command text:
    // the shape a phone would use if it could type a shell line.
    final PcRequest? request = PcRequest.fromJson(<String, dynamic>{
      'verb': 'runSavedCommand',
      'id': 'build',
      'command': 'rm -rf ~',
    });

    expect(request, isNotNull);
    final PcOutcome outcome = await control(spy).run(request!);

    expect(outcome.refused, isTrue);
    expect(outcome.message, kPcNoShellText);
    expect(spy.started, isEmpty);
  });

  test('a command that is not saved here is refused by name', () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(spy).run(
      const PcRequest(verb: PcVerb.runSavedCommand, id: 'not-saved'),
    );

    expect(outcome.refused, isTrue);
    expect(outcome.message, contains('not saved on this PC'));
    expect(spy.started, isEmpty);
  });

  test('the same command runs through cmd on Windows', () async {
    final _Spy spy = _Spy();
    await control(spy, platform: 'windows').run(
      const PcRequest(verb: PcVerb.runSavedCommand, id: 'build'),
    );

    expect(spy.started.single.$1, 'cmd');
    expect(spy.started.single.$2, <String>['/c', 'make site']);
  });

  test('each verb states where it works', () {
    expect(kPcVerbPlatforms[PcVerb.openPath], <String>{'linux', 'windows'});
    expect(kPcVerbPlatforms[PcVerb.focusWindow], <String>{'linux'});
    expect(
      kPcVerbPlatforms[PcVerb.runSavedCommand],
      <String>{'linux', 'windows'},
    );
    expect(pcVerbTruth(PcVerb.focusWindow), contains('Linux only'));
    expect(pcVerbTruth(PcVerb.runSavedCommand), contains('saved on the PC'));
  });

  test('saved commands come back from the store, and bad entries do not', () {
    final Directory dir = Directory.systemTemp.createTempSync('nexus_pc');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final NexusStore store = NexusStore(explicitPath: '${dir.path}/s.json');
    writePcCommands(store, saved);
    store.pcCommands = <String>['not json', '{"id":"x"}', ...store.pcCommands];

    final List<PcSavedCommand> read = savedPcCommands(store);
    expect(read, hasLength(1));
    expect(read.single.id, 'build');
    expect(read.single.command, 'make site');
  });

  test('the shared folders and the yeses are stored, once each', () {
    final Directory dir = Directory.systemTemp.createTempSync('nexus_pc2');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final NexusStore store = NexusStore(explicitPath: '${dir.path}/s.json');

    expect(pcSharedFolders(store), isEmpty);
    addPcSharedFolder(store, shared.path);
    addPcSharedFolder(store, shared.path);
    expect(pcSharedFolders(store), <String>[shared.path]);

    expect(pcApprovedCommands(store), isEmpty);
    approvePcCommand(store, 'build');
    approvePcCommand(store, 'build');
    expect(pcApprovedCommands(store), <String>{'build'});
  });

  test('a listing shows one level of a shared folder, and starts nothing',
      () async {
    final Directory folder = Directory('${shared.path}/docs')..createSync();
    File('${folder.path}/report.pdf').writeAsStringSync('x');
    Directory('${folder.path}/projects').createSync();

    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(spy).run(
      PcRequest(verb: PcVerb.browseFolder, path: folder.path),
    );

    expect(outcome.ok, isTrue, reason: outcome.message);
    final PcFolderListing listing = outcome.listing!;
    expect(
      listing.entries.map((PcFolderEntry entry) => entry.name),
      <String>['projects', 'report.pdf'],
      reason: 'folders first, then by name',
    );
    expect(listing.entries.first.isFolder, isTrue);
    for (final PcFolderEntry entry in listing.entries) {
      expect(entry.path, startsWith(folder.path));
    }
    expect(listing.parent, shared.path);
    expect(spy.started, isEmpty, reason: 'a listing never starts a process');
  });

  test('listing a folder outside the share is refused, and says it was',
      () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(spy).run(
      PcRequest(verb: PcVerb.browseFolder, path: elsewhere.path),
    );

    expect(outcome.refused, isTrue);
    expect(outcome.message, contains('outside the folders this PC shares'));
    expect(outcome.listing, isNull);
    expect(spy.started, isEmpty);
  });

  test('a listing path that climbs out with .. is refused', () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(spy).run(
      PcRequest(
        verb: PcVerb.browseFolder,
        path: '${shared.path}/../${elsewhere.path.split('/').last}',
      ),
    );

    expect(outcome.refused, isTrue);
    expect(outcome.message, contains('outside the folders this PC shares'));
    expect(spy.started, isEmpty);
  });

  test('listing a folder that is not there gives a plain message', () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(spy).run(
      PcRequest(
        verb: PcVerb.browseFolder,
        path: '${shared.path}/no-such-folder',
      ),
    );

    expect(outcome.refused, isTrue);
    expect(outcome.message, contains('no folder at that path'));
  });

  test('a file is not a folder, so it cannot be listed', () async {
    final File file = File('${shared.path}/notes.txt')
      ..writeAsStringSync('x');
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(spy).run(
      PcRequest(verb: PcVerb.browseFolder, path: file.path),
    );

    expect(outcome.refused, isTrue);
    expect(outcome.message, contains('is a file, not a folder'));
  });

  test('the shares list carries names and ids, and no command text', () async {
    final List<PcSavedCommand> commands = <PcSavedCommand>[
      PcSavedCommand(
        id: 'build',
        name: 'Build the site',
        command: 'make site',
        folder: shared.path,
      ),
    ];
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(spy, commands: commands).run(
      const PcRequest(verb: PcVerb.listShared),
    );

    expect(outcome.ok, isTrue, reason: outcome.message);
    final PcShares shares = outcome.shares!;
    expect(shares.folders.single.path, shared.path);
    expect(shares.commands.single.id, 'build');
    expect(shares.commands.single.name, 'Build the site');
    // The text stays on the PC: a phone gets an id to send, nothing to run.
    expect(outcome.data.toString(), isNot(contains('make site')));
    expect(spy.started, isEmpty);
  });

  test('a shared folder that is gone is not offered to the phone', () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(
      spy,
      roots: <String>['${shared.path}/gone'],
      commands: const <PcSavedCommand>[],
    ).run(const PcRequest(verb: PcVerb.listShared));

    expect(outcome.ok, isTrue);
    expect(outcome.shares!.folders, isEmpty);
    expect(outcome.message, contains('shares no folders yet'));
  });

  test('a saved command runs in its working folder', () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(
      spy,
      commands: <PcSavedCommand>[
        PcSavedCommand(
          id: 'build',
          name: 'Build the site',
          command: 'make site',
          folder: shared.path,
        ),
      ],
    ).run(const PcRequest(verb: PcVerb.runSavedCommand, id: 'build'));

    expect(outcome.ok, isTrue, reason: outcome.message);
    expect(spy.startedIn.single, shared.path);
  });

  test('a working folder that is gone stops the command', () async {
    final _Spy spy = _Spy();
    final PcOutcome outcome = await control(
      spy,
      commands: <PcSavedCommand>[
        const PcSavedCommand(
          id: 'build',
          name: 'Build the site',
          command: 'make site',
          folder: '/no/such/folder',
        ),
      ],
    ).run(const PcRequest(verb: PcVerb.runSavedCommand, id: 'build'));

    expect(outcome.refused, isTrue);
    expect(outcome.message, contains('working folder'));
    expect(spy.started, isEmpty);
  });
}
