package dev.nexus.nexus

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/// Unit tests for the two lists the phone now answers itself.
///
/// Both helpers are pure: they take entries and return entries, so they run on
/// the JVM without a device or a PackageManager. Only the thin PackageManager
/// calls stay in MainActivity.
class InstalledAppsTest {

  @Test
  fun `apps are sorted by label case-insensitively`() {
    val sorted = InstalledApps.sortAndDedupe(
      listOf(
        InstalledApps.AppEntry("com.z.app", "zeta"),
        InstalledApps.AppEntry("com.a.app", "Alpha"),
        InstalledApps.AppEntry("com.m.app", "beta"),
      ),
    )
    assertEquals(listOf("Alpha", "beta", "zeta"), sorted.map { it.label })
  }

  @Test
  fun `duplicate packages keep the first entry only`() {
    // The package manager returns one row per launcher activity, so a package
    // with two of them arrives twice.
    val sorted = InstalledApps.sortAndDedupe(
      listOf(
        InstalledApps.AppEntry("com.musify", "Pulse"),
        InstalledApps.AppEntry("com.musify", "Pulse (second activity)"),
        InstalledApps.AppEntry("com.other", "Notes"),
      ),
    )
    assertEquals(2, sorted.size)
    assertEquals("Pulse", sorted.first { it.id == "com.musify" }.label)
  }

  @Test
  fun `the app itself is never offered as an app to open`() {
    val sorted = InstalledApps.sortAndDedupe(
      listOf(
        InstalledApps.AppEntry("dev.nexus.nexus", "Nexus"),
        InstalledApps.AppEntry("com.other", "Notes"),
      ),
      skip = "dev.nexus.nexus",
    )
    assertEquals(listOf("com.other"), sorted.map { it.id })
  }

  @Test
  fun `entries with no package are dropped`() {
    val sorted = InstalledApps.sortAndDedupe(
      listOf(
        InstalledApps.AppEntry("", "Broken"),
        InstalledApps.AppEntry("com.other", "Notes"),
      ),
    )
    assertEquals(listOf("com.other"), sorted.map { it.id })
  }

  @Test
  fun `the audio probes ask for music player, app music and audio files`() {
    val probes = InstalledApps.audioProbes()

    // The literals are what Android actually matches, so assert on them rather
    // than on the constants (which could drift with a rename).
    assertTrue(
      "the old MUSIC_PLAYER intent is still asked",
      probes.any { it.action == "android.intent.action.MUSIC_PLAYER" },
    )
    assertTrue(
      "the launcher's music bucket is asked",
      probes.any {
        it.action == "android.intent.action.MAIN" &&
          it.category == "android.intent.category.APP_MUSIC"
      },
    )
    assertTrue(
      "anything that opens an audio file is asked",
      probes.any { it.action == "android.intent.action.VIEW" && it.mimeType == "audio/*" },
    )
  }
}
