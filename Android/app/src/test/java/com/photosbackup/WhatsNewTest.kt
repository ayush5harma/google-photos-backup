package com.photosbackup

import com.photosbackup.domain.ReleaseNote
import com.photosbackup.domain.UpdateCheck
import com.photosbackup.domain.UpdateChecker
import com.photosbackup.domain.WhatsNew
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class WhatsNewTest {
    private fun release(
        version: String,
        body: Any? = "Notes for $version",
        apk: Boolean = true,
        draft: Boolean = false,
        prerelease: Boolean = false,
        digest: String = "sha256:${"a".repeat(64)}",
        tag: String = "v$version",
    ): String {
        val assets =
            if (!apk) ""
            else
                """{"name":"Photos-Backup-$version-Android.apk","browser_download_url":"https://github.com/ayush5harma/google-photos-backup/releases/download/$tag/a.apk","digest":"$digest","size":1}"""
        return JSONObject()
            .put("tag_name", tag)
            .put("draft", draft)
            .put("prerelease", prerelease)
            .put("body", body ?: JSONObject.NULL)
            .put("published_at", "2026-12-26T08:23:45Z")
            .put("assets", org.json.JSONArray("[$assets]"))
            .toString()
    }

    private fun newer(running: String, vararg releases: String) =
        UpdateChecker({ "[${releases.joinToString(",")}]" }).check(running) as UpdateCheck.Newer

    @Test
    fun everyStableReleaseNewerThanTheRunningOneIsListedNewestFirst() {
        val result =
            newer(
                "0.10.0",
                release("0.10.0"),
                release("0.11.0"),
                release("0.12.0"),
                release("0.9.0"),
                release("0.13.0", draft = true),
                release("0.14.0", prerelease = true),
                release("0.15.0", tag = "v0.15.0-ios-preview.1"),
            )
        assertEquals("0.12.0", result.version)
        assertEquals(
            listOf(
                ReleaseNote("0.12.0", "2026-12-26", "Notes for 0.12.0"),
                ReleaseNote("0.11.0", "2026-12-26", "Notes for 0.11.0"),
            ),
            result.notes.releases,
        )
        assertFalse(result.notes.cut)
        assertEquals(result.releasePage, result.notesPage)
    }

    @Test
    fun onlyTheReleasesTheUpdateBringsAreListed() {
        val result =
            newer(
                "0.10.0",
                release("0.11.0"),
                release("0.11.5", apk = false),
                release("0.12.0"),
                release("0.13.0", apk = false),
            )
        assertEquals("0.12.0", result.version)
        assertEquals(listOf("0.12.0", "0.11.5", "0.11.0"), result.notes.releases.map { it.version })
    }

    @Test
    fun anOfferWithNoUsableChecksumHasTheNotesToo() {
        val result = newer("0.10.0", release("0.11.0", digest = ""))
        assertTrue(result is UpdateCheck.NotCheckable)
        assertEquals("Notes for 0.11.0", result.notes.releases.single().text)
    }

    @Test
    fun aReleaseWithNoNotesKeepsItsPlaceWithNoText() {
        val result = newer("0.10.0", release("0.11.0", body = null), release("0.12.0", body = ""))
        assertEquals(listOf("", ""), result.notes.releases.map { it.text })
    }

    @Test
    fun theNotesAreCutAtTwentyThousandCharactersInAll() {
        val result =
            newer(
                "0.10.0",
                release("0.11.0", body = "c".repeat(9_000)),
                release("0.12.0", body = "b".repeat(9_000)),
                release("0.13.0", body = "a".repeat(9_000)),
            )
        assertTrue(result.notes.cut)
        assertEquals(listOf(9_000, 9_000, 2_000), result.notes.releases.map { it.text.length })
        // One release's page does not have the other releases' notes.
        assertEquals("https://github.com/ayush5harma/google-photos-backup/releases", result.notesPage)
    }

    @Test
    fun exactlyTwentyThousandIsNotCutAndNothingIsListedPastIt() {
        val full = WhatsNew.of(listOf(ReleaseNote("0.12.0", "", "a".repeat(WhatsNew.CAP))))
        assertFalse(full.cut)
        assertEquals(WhatsNew.CAP, full.releases.single().text.length)

        val over =
            WhatsNew.of(listOf(ReleaseNote("0.12.0", "", "a".repeat(WhatsNew.CAP)), ReleaseNote("0.11.0", "", "b")))
        assertTrue(over.cut)
        assertEquals(listOf("0.12.0"), over.releases.map { it.version })
    }

    @Test
    fun theCutDoesNotSplitASurrogatePair() {
        val pair = "\uD835\uDC00"
        val cut = WhatsNew.of(listOf(ReleaseNote("0.12.0", "", "a".repeat(WhatsNew.CAP - 1) + pair)))
        assertTrue(cut.cut)
        assertEquals("a".repeat(WhatsNew.CAP - 1), cut.releases.single().text)
    }
}
