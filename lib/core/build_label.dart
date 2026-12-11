// Which build this is, printed where a person can read it.
//
// Two builds of this app look identical on the Home screen: same version, same
// cards, same words. What separates them is the commit they came from and the
// day they were built, and neither is in the binary unless the build puts it
// there. Codemagic passes both as `--dart-define` (see `codemagic.yaml`), so
// these are compile-time constants: no network, no file, and no way for a
// device to claim a build it is not.
//
// A local `flutter run` passes neither, and says so — "Build not stamped" is
// the honest answer for a build nobody stamped.
const String kBuildCommit = String.fromEnvironment('NEXUS_BUILD_SHA');
const String kBuildDate = String.fromEnvironment('NEXUS_BUILD_DATE');

/// The short commit this build came from, or `null` when the build did not say.
String? get buildCommit => kBuildCommit.isEmpty ? null : kBuildCommit;

/// The line both screens print: the commit, then the day.
///
/// One line, because it is read in passing: "Build feca4d9 · 2026-12-11".
String get buildLabel {
  if (kBuildCommit.isEmpty && kBuildDate.isEmpty) {
    return 'Build not stamped';
  }
  if (kBuildDate.isEmpty) return 'Build $kBuildCommit';
  if (kBuildCommit.isEmpty) return 'Build of $kBuildDate';
  return 'Build $kBuildCommit · $kBuildDate';
}
