package com.photosbackup

import com.photosbackup.data.UpdateUi
import com.photosbackup.data.afterVerification
import com.photosbackup.data.unanswered
import com.photosbackup.domain.UpdateDownload
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import org.junit.Assert.*
import org.junit.Test

class UpdateInstallRulesTest {
    @Test
    fun aDownloadThatEndsInFrontGoesOnToTheInstaller() =
        assertEquals(UpdateUi.Verified("0.13.0"), afterVerification("0.13.0", visible = true))

    @Test
    fun oneThatEndsBehindWaitsForATapAndKeepsNothingBusy() =
        assertEquals(
            UpdateUi.Failed("Open Photos Backup and tap Update to finish installing."),
            afterVerification("0.13.0", visible = false),
        )

    @Test
    fun anInstallIsGivenUpAfterAMinuteWithoutAnAnswer() {
        assertFalse(unanswered(committedAt = 5_000, now = 65_000))
        assertTrue(unanswered(committedAt = 5_000, now = 65_001))
        // Still being copied into the session: there is nothing to have answered.
        assertFalse(unanswered(committedAt = 0, now = 10_000_000))
    }

    @Test
    fun theCopyForTheInstallerIsHashedAsItGoes() {
        val bytes = content(200_000)
        val out = ByteArrayOutputStream()

        assertEquals(sha256(bytes), UpdateDownload.copyAndHash(ByteArrayInputStream(bytes), out))
        assertArrayEquals(bytes, out.toByteArray())
        assertEquals(sha256(ByteArray(0)), UpdateDownload.copyAndHash(ByteArrayInputStream(ByteArray(0)), out))
    }
}
