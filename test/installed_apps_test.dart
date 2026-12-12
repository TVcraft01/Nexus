// The phone's own answer to "what can you open", and what a mistyped name
// resolves to. No platform channel here: the list is seeded, which is exactly
// what the Kotlin side hands over on a real device.
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/installed_apps.dart';

void main() {
  final apps = <InstalledApp>[
    const InstalledApp(id: 'com.github.musify', label: 'Musify'),
    const InstalledApp(id: 'dev.nexus.nexus', label: 'Nexus'),
    const InstalledApp(id: 'com.android.chrome', label: 'Chrome'),
    const InstalledApp(id: 'com.example.pulse', label: 'Pulse'),
    const InstalledApp(id: 'com.google.android.calculator', label: 'Calculator'),
  ];

  setUp(() => installedApps.seedForTest(apps));
  tearDown(() => installedApps.resetForTest());

  test('the list is sorted by name, not by package', () {
    expect(
      installedApps.apps.map((a) => a.label),
      ['Calculator', 'Chrome', 'Musify', 'Nexus', 'Pulse'],
    );
  });

  test('one entry per package, the first one kept', () {
    final sorted = AppDirectory.sortApps(<InstalledApp>[
      const InstalledApp(id: 'b.app', label: 'Beta'),
      const InstalledApp(id: 'b.app', label: 'Beta again'),
      const InstalledApp(id: 'a.app', label: 'Alpha'),
    ]);
    expect(sorted.map((a) => a.label), ['Alpha', 'Beta']);
  });

  test('a name that is exact in any case is known', () {
    expect(installedApps.knows('musify'), isTrue);
    expect(installedApps.knows('The Pulse'), isTrue);
    expect(installedApps.knows('com.example.pulse'), isTrue);
    expect(installedApps.exact('pulse app')?.id, 'com.example.pulse');
  });

  test('an exact name is not a guess', () {
    expect(installedApps.closest('musify')?.label, 'Musify');
  });

  test('a typo finds the app it meant', () {
    expect(installedApps.closest('musif')?.label, 'Musify');
    expect(installedApps.closest('puls')?.label, 'Pulse');
    expect(installedApps.exact('musif'), isNull);
  });

  test('a name nothing resembles is not guessed', () {
    expect(installedApps.closest('zebra'), isNull);
    expect(installedApps.closest('vlc'), isNull);
  });

  test('search puts the exact name first, then the near ones', () {
    expect(installedApps.search('pulse').first.label, 'Pulse');
    expect(installedApps.search('chrome').first.label, 'Chrome');
    final near = installedApps.search('calcu');
    expect(near.first.label, 'Calculator');
  });

  test('a search with a typo still finds the app', () {
    expect(installedApps.search('musif').first.label, 'Musify');
  });

  test('an empty list is "no list", never "no apps"', () {
    installedApps.resetForTest();
    expect(installedApps.isLoaded, isFalse);
    expect(installedApps.knows('musify'), isFalse);
    expect(installedApps.closest('musify'), isNull);
  });
}
