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
    fun aTimeInTheFirstYearOfTheClockIsNotBelieved() {
        // Seconds handed over as milliseconds land in January 1970, and so does a file whose
        // time was never set. Neither is a day anyone took a photo with this phone.
        assertEquals(1_750_000_000_000L, CaptureTime.millis(taken = 1_750_000_000L, documentModified = null, modifiedSeconds = 1_750_000_000L, now = now))
        assertNull(CaptureTime.millis(taken = 5_000L, documentModified = null, modifiedSeconds = 5L, now = now))
        // 1975 is a real day for a scanned print.
        assertEquals(157_766_400_000L, CaptureTime.millis(taken = 157_766_400_000L, documentModified = null, modifiedSeconds = 1_750_000_000L, now = now))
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
