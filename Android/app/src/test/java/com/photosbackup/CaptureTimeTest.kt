package com.photosbackup

import com.photosbackup.domain.CaptureTime
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class CaptureTimeTest {
    private val now = 1_800_000_000_000L

    @Test
    fun theTimeThePhotoWasTakenWins() {
        assertEquals(1_600_000_000_000L, CaptureTime.millis(taken = 1_600_000_000_000L, documentModified = 1_700_000_000_000L, modifiedSeconds = 1_750_000_000L, now = now))
    }

    @Test
    fun aFileWithNoTakenTimeUsesWhenItWasLastChanged() {
        // A screenshot or a picture saved from a chat: the library has no taken time for it.
        assertEquals(1_750_000_000_000L, CaptureTime.millis(taken = null, documentModified = null, modifiedSeconds = 1_750_000_000L, now = now))
        assertEquals(1_750_000_000_000L, CaptureTime.millis(taken = 0, documentModified = null, modifiedSeconds = 1_750_000_000L, now = now))
        assertEquals(1_700_000_000_000L, CaptureTime.millis(taken = null, documentModified = 1_700_000_000_000L, modifiedSeconds = null, now = now))
    }

    @Test
    fun nothingKnownLeavesTheCopyAlone() {
        assertNull(CaptureTime.millis(taken = null, documentModified = null, modifiedSeconds = null, now = now))
        assertNull(CaptureTime.millis(taken = 0, documentModified = -1, modifiedSeconds = 0, now = now))
    }

    @Test
    fun aTimeInTheFutureIsNotBelieved() {
        // A camera with a wrong clock: fall through to the next source rather than file the
        // photo under a day that has not happened.
        val tomorrow = now + 2 * 24 * 60 * 60 * 1000L
        assertEquals(1_750_000_000_000L, CaptureTime.millis(taken = tomorrow, documentModified = null, modifiedSeconds = 1_750_000_000L, now = now))
        assertNull(CaptureTime.millis(taken = tomorrow, documentModified = null, modifiedSeconds = null, now = now))
    }
}
