package dev.nexus.nexus

import java.text.Normalizer

/// How a spoken or typed name matched a contact, best first.
///
/// The order is the whole rule: an exact name beats a prefix, a prefix beats a
/// name that contains the word, and a name one small typo away is last. Only
/// the best tier that found anything is used, and a tier that holds more than
/// one contact is a question — never a dial.
enum class ContactMatchTier { EXACT, PREFIX, CONTAINS, TYPO }

data class ContactMatch(val tier: ContactMatchTier, val names: List<String>)

/// The form two names are compared in.
///
/// Emoji, symbols and punctuation become spaces, accented letters fold to
/// plain ones, everything is lowercased, and letters and digits are kept. So
/// `<3maman💚` is `3maman` (and matches the spoken word `maman` at the word
/// tier), `Maman ❤️` is `maman`, and `Papa` is `papa`.
fun normaliseContactName(raw: String): String {
    val folded = Normalizer.normalize(raw.trim(), Normalizer.Form.NFD)
    val withoutMarks = folded.replace(Regex("\\p{Mn}+"), "")
    val out = StringBuilder(withoutMarks.length + 4)
    for (ch in withoutMarks.lowercase()) {
        out.append(if (ch.isLetterOrDigit()) ch else ' ')
    }
    return out.toString().trim().replace(Regex("\\s+"), " ")
}

/// Edit distance where a swapped pair counts as one edit, not two.
///
/// Fast typing swaps neighbouring letters ("mamna" for "maman"), and counting
/// that as two edits would put the real name out of reach.
fun contactEditDistance(a: String, b: String): Int {
    if (a == b) return 0
    if (a.isEmpty()) return b.length
    if (b.isEmpty()) return a.length
    val rows = Array(a.length + 1) { IntArray(b.length + 1) }
    for (i in 0..a.length) rows[i][0] = i
    for (j in 0..b.length) rows[0][j] = j
    for (i in 1..a.length) {
        for (j in 1..b.length) {
            val cost = if (a[i - 1] == b[j - 1]) 0 else 1
            var best = minOf(
                rows[i - 1][j] + 1,
                rows[i][j - 1] + 1,
                rows[i - 1][j - 1] + cost,
            )
            if (i > 1 && j > 1 &&
                a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1]
            ) {
                best = minOf(best, rows[i - 2][j - 2] + 1)
            }
            rows[i][j] = best
        }
    }
    return rows[a.length][b.length]
}

/// How many edits a normalised name may be away and still count.
/// Nothing under four letters is guessed: "ann" must not find "anna".
fun contactTypoTolerance(key: String): Int = if (key.length >= 4) 1 else 0

/// The best tier of matches for [query] among [candidates], or null.
///
/// [candidates] are display names as the address book shows them. The result
/// keeps every name in the winning tier, so a caller can tell one match
/// (dial it) from several (ask which one).
fun matchContactNames(candidates: List<String>, query: String): ContactMatch? {
    val wanted = normaliseContactName(query)
    if (wanted.isEmpty() || candidates.isEmpty()) return null
    val keyed = candidates.map { it to normaliseContactName(it) }
        .filter { it.second.isNotEmpty() }

    fun tier(tier: ContactMatchTier, names: List<String>) =
        if (names.isEmpty()) null else ContactMatch(tier, names)

    tier(ContactMatchTier.EXACT, keyed.filter { it.second == wanted }.map { it.first })
        ?.let { return it }
    tier(ContactMatchTier.PREFIX, keyed.filter { it.second.startsWith(wanted) }.map { it.first })
        ?.let { return it }
    // Word-boundary contains: "call tom" finds "Tom Smith", never "Atom", and
    // "maman" finds "3maman" because a digit ends the word before it.
    val boundary = Regex("(^|[^a-z])" + Regex.escape(wanted) + "([^a-z]|$)")
    tier(
        ContactMatchTier.CONTAINS,
        keyed.filter { boundary.containsMatchIn(it.second) }.map { it.first },
    )?.let { return it }
    val allowed = contactTypoTolerance(wanted)
    if (allowed == 0) return null
    // One small typo away, measured on the whole name and on each of its
    // words, so a decorated name is reached by the word the user typed.
    return tier(
        ContactMatchTier.TYPO,
        keyed.filter { (_, key) ->
            val forms = linkedSetOf(key)
            forms += key.split(' ')
            // A heart or a digit glued to the name ("3maman") must not hide it
            // from the typo tier: compare the letters-only form too.
            forms += key.replace(Regex("[0-9]"), " ").trim().replace(Regex("\\s+"), " ")
            forms.any { it.isNotEmpty() && contactEditDistance(wanted, it) <= allowed }
        }.map { it.first },
    )
}
