package com.photosbackup.domain

/** One release's notes. [date] is yyyy-mm-dd, or empty; [text] is GitHub's Markdown, untrusted. */
data class ReleaseNote(val version: String, val date: String, val text: String)

/**
 * The notes of the releases an update brings, newest first: newer than the running version and no
 * newer than the one offered.
 */
data class WhatsNew(val releases: List<ReleaseNote> = emptyList(), val cut: Boolean = false) {
    companion object {
        /** Characters of notes in all (2026-12-27): the text is remote and drawn on the screen. */
        const val CAP = 20_000

        fun of(releases: List<ReleaseNote>): WhatsNew {
            var left = CAP
            val kept = mutableListOf<ReleaseNote>()
            for (release in releases) {
                if (release.text.length > left) {
                    val end = if (left > 0 && release.text[left - 1].isHighSurrogate()) left - 1 else left
                    if (end > 0) kept += release.copy(text = release.text.take(end))
                    return WhatsNew(kept, cut = true)
                }
                kept += release
                left -= release.text.length
            }
            return WhatsNew(kept)
        }
    }
}
