package dev.nexus.nexus

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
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
  fun `the audio probes ask for music player, app music, audio files and media buttons`() {
    val probes = InstalledApps.audioProbes().map { it.action to it.receiver }
    assertEquals(4, probes.size)
    assertTrue(probes.contains(InstalledApps.ACTION_MUSIC_PLAYER to false))
    assertTrue(probes.contains(InstalledApps.ACTION_MAIN to false))
    assertTrue(probes.contains(InstalledApps.ACTION_VIEW to false))
    // Musify 10.6.0 answers only this one, as a receiver.
    assertTrue(probes.contains(InstalledApps.ACTION_MEDIA_BUTTON to true))
  }

  @Test
  fun `a media button answer only counts when the app may play audio`() {
    // Musify 10.6.0, on the real phone: takes media keys and asks for the
    // playback permission.
    assertTrue(
      InstalledApps.declaresMediaPlayback(
        arrayOf(
          "android.permission.INTERNET",
          "android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK",
        ),
      ),
    )
    // Termux and KDE Connect answer media buttons and declare nothing.
    assertFalse(InstalledApps.declaresMediaPlayback(arrayOf("android.permission.INTERNET")))
    assertFalse(InstalledApps.declaresMediaPlayback(null))
    assertFalse(InstalledApps.declaresMediaPlayback(emptyArray()))
  }
}
