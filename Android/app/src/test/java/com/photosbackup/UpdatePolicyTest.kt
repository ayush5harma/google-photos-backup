package com.photosbackup

import com.photosbackup.domain.Foreground
import com.photosbackup.domain.UpdateSettings
import org.junit.Assert.*
import org.junit.Test

private const val HOUR = 60 * 60 * 1000L
private const val NOW = 1_800_000_000_000L

class UpdatePolicyTest {
    @Test
    fun checkingAutomaticallyIsOnUntilSwitchedOff() {
        assertTrue(UpdateSettings().due(NOW))
        assertFalse(UpdateSettings(automatic = false).due(NOW))
    }

    @Test
    fun aCheckIsDueOnlyMoreThanADayAfterTheLastOne() {
        assertFalse(UpdateSettings(checkedAt = NOW).due(NOW))
        assertFalse(UpdateSettings(checkedAt = NOW - 24 * HOUR).due(NOW))
        assertTrue(UpdateSettings(checkedAt = NOW - 24 * HOUR - 1).due(NOW))
    }

    @Test
    fun aFailedCheckIsNotTriedAgainWithinAnHour() {
        assertFalse(UpdateSettings(failedAt = NOW).due(NOW))
        assertFalse(UpdateSettings(failedAt = NOW - HOUR + 1).due(NOW))
        assertTrue(UpdateSettings(failedAt = NOW - HOUR).due(NOW))
        // A day-old success does not get round the hour.
        assertFalse(UpdateSettings(checkedAt = NOW - 48 * HOUR, failedAt = NOW - 1).due(NOW))
    }

    @Test
    fun aClockSetBackDoesNotStopTheChecks() {
        assertTrue(UpdateSettings(checkedAt = NOW + 48 * HOUR).due(NOW))
        assertTrue(UpdateSettings(failedAt = NOW + 48 * HOUR).due(NOW))
    }

    @Test
    fun aSkippedVersionIsHiddenUntilANewerOneExists() {
        val skipped = UpdateSettings(skipped = "0.12.0")
        assertFalse(skipped.offers("0.12.0", asked = "", later = false))
        assertFalse(skipped.offers("0.11.9", asked = "", later = false))
        assertTrue(skipped.offers("0.12.1", asked = "", later = false))
        assertTrue(skipped.offers("0.100.0", asked = "", later = false))
        assertTrue(UpdateSettings().offers("0.12.0", asked = "", later = false))
    }

    @Test
    fun aManualCheckStillShowsASkippedVersion() {
        val skipped = UpdateSettings(skipped = "0.12.0")
        assertTrue(skipped.offers("0.12.0", asked = "0.12.0", later = false))
        assertFalse(skipped.offers("0.12.0", asked = "0.11.9", later = false))
    }

    @Test
    fun laterHidesWhateverTheReasonItWasShown() {
        assertFalse(UpdateSettings().offers("0.12.0", asked = "", later = true))
        assertFalse(UpdateSettings().offers("0.12.0", asked = "0.12.0", later = true))
    }

    @Test
    fun theAppIsOpenedWhenItComesToTheFrontAndNotWhenItIsRedrawn() {
        val front = Foreground()
        assertTrue(front.started())
        // A second screen of the app over the first: still in front.
        assertFalse(front.started())
        front.stopped(recreating = false)
        front.stopped(recreating = false)
        assertTrue(front.started())
        // A rotation stops the screen and starts it again.
        front.stopped(recreating = true)
        assertFalse(front.started())
        front.stopped(recreating = false)
        assertTrue(front.started())
        assertTrue(front.visible)
        front.stopped(recreating = false)
        assertFalse(front.visible)
    }
}
