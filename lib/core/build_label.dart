// Which build this is, printed where a person can read it.
//
// Two builds of this app look identical on the Home screen: same version, same
// cards, same words. What separates them is the commit they came from and the
// day they were built, and neither is in the binary unless the build puts it
// there. Codemagic passes both as `--dart-define` (see `codemagic.yaml`), so
// these are compile-time constants: no network, no file, and no way for a
// device to claim a build it is not.
//
// A person needs the day, not the hash: "Build 2026-12-11" answers "is this the
// one I just put on my phone". The hash answers a developer's question, so it
// lives in [kBuildCommitLabel] and is read in the developer logs instead.
const String kBuildCommit = String.fromEnvironment('NEXUS_BUILD_SHA');
const String kBuildDate = String.fromEnvironment('NEXUS_BUILD_DATE');

/// The short commit this build came from, or `null` when the build did not say.
String? get buildCommit => kBuildCommit.isEmpty ? null : kBuildCommit;

/// The line the user-facing screens print: the day, and only the day.
///
/// One line, read in passing: "Build 2026-12-11". A build nobody stamped — a
/// local `flutter run` — says "Test build", because that is what it is, and
/// "Build not stamped" was a sentence about the build system, not the app.
String get buildLabel {
  if (kBuildDate.isEmpty) {
    // No day: the commit is the only stamp there is, and it is better than
    // claiming nothing at all.
    return kBuildCommit.isEmpty ? 'Test build' : 'Build $kBuildCommit';
  }
  return 'Build $kBuildDate';
}

/// The same fact with the commit, for the developer logs and a bug report.
///
/// Never drawn on a user-facing page: a hash on the Settings screen is a word
/// in a language the person reading it did not ask to learn.
String get kBuildCommitLabel {
  if (kBuildCommit.isEmpty && kBuildDate.isEmpty) {
    return 'Build not stamped';
  }
  if (kBuildDate.isEmpty) return 'Build $kBuildCommit';
  if (kBuildCommit.isEmpty) return 'Build of $kBuildDate';
  return 'Build $kBuildCommit · $kBuildDate';
}
