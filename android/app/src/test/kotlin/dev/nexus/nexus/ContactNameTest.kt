package dev.nexus.nexus

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/// The rule that makes "call maman" reach a contact saved as `<3maman💚`:
/// the name is normalised on both sides, then matched exact, prefix, contains,
/// then one small typo away.
class ContactNameTest {
  @Test
  fun `symbols and emoji are stripped, letters and digits kept`() {
    assertEquals("3maman", normaliseContactName("<3maman\uD83D\uDC9A"))
    assertEquals("maman", normaliseContactName("Maman \u2764\uFE0F"))
    assertEquals("papa", normaliseContactName("Papa"))
    assertEquals("tvcraft01", normaliseContactName("TVcraft01"))
  }

  @Test
  fun `accents fold and spaces collapse`() {
    assertEquals("lea", normaliseContactName("Léa"))
    assertEquals("jose maria", normaliseContactName("  José   María "))
  }

  @Test
  fun `the plain word finds the decorated name`() {
    assertEquals(
      listOf("<3maman\uD83D\uDC9A"),
      matchContactNames(listOf("<3maman\uD83D\uDC9A"), "maman")?.names,
    )
    // The decorated spelling finds it too.
    assertEquals(
      listOf("<3maman\uD83D\uDC9A"),
      matchContactNames(listOf("<3maman\uD83D\uDC9A"), "<3maman")?.names,
    )
  }

  @Test
  fun `exact beats prefix beats contains`() {
    val names = listOf("Papa ours", "Papa", "Papa et maman")
    assertEquals(ContactMatchTier.EXACT, matchContactNames(names, "papa")?.tier)
    assertEquals(listOf("Papa"), matchContactNames(names, "papa")?.names)

    assertEquals(ContactMatchTier.PREFIX, matchContactNames(names, "pap")?.tier)
    assertEquals(
      ContactMatchTier.CONTAINS,
      matchContactNames(listOf("Mon papa"), "papa")?.tier,
    )
  }

  @Test
  fun `two contacts in the same tier are a question, not a dial`() {
    val names = listOf("Maman \u2764\uFE0F", "<3papa\uD83D\uDC9A")
    val match = matchContactNames(names, "papa")
    assertEquals(listOf("<3papa\uD83D\uDC9A"), match?.names)

    // Two contacts that normalise to the same word: same tier, so the
    // assistant asks which one instead of dialling either.
    val two = matchContactNames(listOf("Maman \u2764\uFE0F", "Maman"), "maman")
    assertEquals(2, two?.names?.size)
  }

  @Test
  fun `a swapped pair is one edit`() {
    assertEquals(1, contactEditDistance("mamna", "maman"))
    assertEquals(0, contactEditDistance("papa", "papa"))
  }

  @Test
  fun `a typo still finds the name`() {
    assertEquals(
      listOf("<3maman\uD83D\uDC9A"),
      matchContactNames(listOf("<3maman\uD83D\uDC9A"), "mamna")?.names,
    )
  }

  @Test
  fun `a short query never guesses, and a wrong word never matches`() {
    // A typo tier that never fires for a short word: "anq" is not "anna".
    assertNull(matchContactNames(listOf("Anna"), "anq"))
    assertNull(matchContactNames(listOf("Atom"), "tom"))
    assertTrue(matchContactNames(listOf("Atom", "Phantom"), "tom") == null)
  }
}
