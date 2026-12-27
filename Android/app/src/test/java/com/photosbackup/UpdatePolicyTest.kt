package com.photosbackup

import com.photosbackup.domain.UpdateAsset
import com.photosbackup.domain.UpdateCheck
import com.photosbackup.domain.UpdateOffer
import com.photosbackup.domain.UpdateSettings
import java.io.IOException
import org.junit.Assert.*
import org.junit.Test

private const val HOUR = 60 * 60 * 1000L
private const val NOW = 1_800_000_000_000L

class UpdatePolicyTest {
    private fun UpdateSettings.due(starting: Boolean = false, running: String = "0.11.0") = due(NOW, running, starting)

    @Test
    fun checkingAutomaticallyIsOnUntilSwitchedOff() {
        assertTrue(UpdateSettings().due())
        assertFalse(UpdateSettings(automatic = false).due())
    }

    @Test
    fun aCheckIsDueOnlyMoreThanADayAfterTheLastOne() {
        assertFalse(UpdateSettings(checkedAt = NOW).due())
        assertFalse(UpdateSettings(checkedAt = NOW - 24 * HOUR).due())
        assertTrue(UpdateSettings(checkedAt = NOW - 24 * HOUR - 1).due())
        // A start with nothing waiting is held to the same day.
        assertFalse(UpdateSettings(checkedAt = NOW - HOUR).due(starting = true))
    }

    @Test
    fun aFailedCheckIsNotTriedAgainWithinAnHour() {
        assertFalse(UpdateSettings(failedAt = NOW).due())
        assertFalse(UpdateSettings(failedAt = NOW - HOUR + 1).due())
        assertTrue(UpdateSettings(failedAt = NOW - HOUR).due())
        // A day-old success does not get round the hour.
        assertFalse(UpdateSettings(checkedAt = NOW - 48 * HOUR, failedAt = NOW - 1).due())
    }

    @Test
    fun aClockSetBackDoesNotStopTheChecks() {
        assertTrue(UpdateSettings(checkedAt = NOW + 48 * HOUR).due())
        assertTrue(UpdateSettings(failedAt = NOW + 48 * HOUR).due())
    }

    /** Checked an hour ago, and 0.12.0 was found. */
    private val waiting = UpdateSettings(checkedAt = NOW - HOUR, found = "0.12.0")

    @Test
    fun aStartWithAnUpdateWaitingChecksInsideTheDay() {
        assertTrue(waiting.due(starting = true))
        // Skipping an older version says nothing about this one.
        assertTrue(waiting.copy(skipped = "0.11.5").due(starting = true))
    }

    @Test
    fun aStartDoesNotCheckForASkippedVersion() {
        assertFalse(waiting.copy(skipped = "0.12.0").due(starting = true))
        assertFalse(waiting.copy(skipped = "0.13.0").due(starting = true))
    }

    @Test
    fun aStartStillWaitsAnHourAfterAFailedCheck() {
        assertFalse(waiting.copy(failedAt = NOW - HOUR / 6).due(starting = true))
    }

    @Test
    fun aReturnToTheFrontKeepsTheDay() {
        assertFalse(waiting.due(starting = false))
    }

    @Test
    fun aStartChecksNothingForAnInstalledVersionOrWithTheSwitchOff() {
        assertFalse(waiting.due(starting = true, running = "0.12.0"))
        assertFalse(waiting.due(starting = true, running = "0.13.0"))
        assertFalse(waiting.copy(automatic = false).due(starting = true))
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

    private fun release(version: String) =
        UpdateCheck.Available(version, UpdateAsset("https://github.com/x/a.apk", "a".repeat(64), 1), "https://github.com/x")

    private fun UpdateOffer.daily(result: UpdateCheck) = after(Result.success(result), byButton = false)

    private val putOff = UpdateOffer(release("0.12.0"), later = true)

    @Test
    fun laterLastsUntilADailyCheckFindsANewerVersionAgain() {
        assertNull(putOff.shown(UpdateSettings()))
        assertEquals("0.12.0", putOff.daily(release("0.12.0")).shown(UpdateSettings())?.version)
        assertEquals("0.13.0", putOff.daily(release("0.13.0")).shown(UpdateSettings())?.version)
        // A check that failed found nothing.
        assertEquals(putOff, putOff.after(Result.failure(IOException()), byButton = false))
    }

    @Test
    fun skipWinsOverLaterAndTheDailyCheck() {
        val skipped = UpdateSettings(skipped = "0.12.0")
        // The button had shown it in spite of the skip, and then it was put off.
        val asked = putOff.copy(asked = "0.12.0")
        assertNull(asked.daily(release("0.12.0")).shown(skipped))
        assertEquals("0.13.0", asked.daily(release("0.13.0")).shown(skipped)?.version)
        // Still on screen from the button, a daily check leaves it there.
        assertNotNull(asked.copy(later = false).daily(release("0.12.0")).shown(skipped))
    }

    @Test
    fun aFailedPressOfTheButtonKeepsWhatIsOffered() {
        val offer = UpdateOffer(release("0.12.0"), asked = "0.12.0")
        val after = offer.after(Result.failure(IOException("offline")), byButton = true)
        assertEquals(offer, after)
        assertNotNull(after.shown(UpdateSettings()))
    }

    @Test
    fun anAnswerWithNothingNewerWithdrawsTheOffer() {
        val none = UpdateCheck.UpToDate("0.12.0")
        assertNull(UpdateOffer(release("0.12.0")).daily(none).shown(UpdateSettings()))
        assertNull(UpdateOffer(release("0.12.0")).after(Result.success(none), byButton = true).shown(UpdateSettings()))
    }
}
