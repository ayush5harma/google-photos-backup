package com.photosbackup

import androidx.work.Constraints
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.WorkInfo
import com.photosbackup.data.*
import com.photosbackup.domain.AutomaticSettings
import com.photosbackup.domain.BackupSchedule
import com.photosbackup.domain.Every
import com.photosbackup.domain.ScheduleSpec
import java.time.LocalDateTime
import java.time.ZoneOffset
import org.junit.Assert.*
import org.junit.Test

private const val HOUR = 3_600_000L

private class FakeWork : WorkPort {
    val asked = mutableListOf<String>()
    var run = emptyList<WorkInfo.State>()
    var constraints: Constraints? = null

    override fun states(name: String) = run

    override fun cancel(name: String) {
        asked += "cancel $name"
    }

    var interval: Long? = null
    /** When the timer was last told to fire; null for its interval's own time. */
    var wake: Long? = null

    override fun timerInterval() = interval

    override fun armTimer(everyMillis: Long, nextAt: Long?, replace: Boolean) {
        asked += if (replace) "timer ${everyMillis / HOUR}h replaced" else "timer"
        if (replace || interval == null) {
            interval = everyMillis
            wake = nextAt
        }
    }

    override fun watchMedia(policy: ExistingWorkPolicy) {
        asked += "watch $policy"
    }

    override fun run(constraints: Constraints, policy: ExistingWorkPolicy) {
        this.constraints = constraints
        asked += "run $policy"
        this.run = listOf(WorkInfo.State.ENQUEUED)
    }
}

class ScheduleTest {
    private val work = FakeWork()
    private var settings = AutomaticSettings()
    private val zone = ZoneOffset.UTC
    private var now = at("2026-12-27T10:00")
    private var marks = AutomaticMarks()
    private val scheduler =
        Scheduler(
            work,
            { settings },
            { marks },
            { change -> marks = change(marks) },
            { now },
            { zone },
        )

    private fun at(text: String) = LocalDateTime.parse(text).toInstant(ZoneOffset.UTC).toEpochMilli()

    private fun choose(every: Every, minuteOfDay: Int = 22 * 60, lastStartedAt: Long = 0) {
        settings = AutomaticSettings(enabled = true, schedule = BackupSchedule(every, minuteOfDay))
        marks = AutomaticMarks(lastStartedAt = lastStartedAt)
    }

    @Test
    fun switchedOffNothingIsArmedOrAskedFor() {
        scheduler.sync()
        scheduler.trigger(fromPerson = true)

        assertEquals(listOf("cancel automatic-backup-timer", "cancel automatic-backup-media"), work.asked)
    }

    @Test
    fun switchedOnTheTimerAndTheLibraryWatchAreArmed() {
        settings = settings.copy(enabled = true)

        scheduler.sync()

        assertEquals(listOf("timer", "watch KEEP"), work.asked)
    }

    @Test
    fun aRunIsAskedForUnderThePersonsConditions() {
        settings = settings.copy(enabled = true)

        scheduler.trigger(fromPerson = false)

        assertEquals(listOf("run KEEP"), work.asked)
        assertEquals(NetworkType.UNMETERED, work.constraints!!.requiredNetworkType)
        assertFalse(work.constraints!!.requiresCharging())
        assertTrue(work.constraints!!.requiresBatteryNotLow())
    }

    @Test
    fun theConstraintsAreTheSpecs() {
        val any = runConstraints(ScheduleSpec(unmetered = false, charging = true, batteryNotLow = false))

        assertEquals(NetworkType.CONNECTED, any.requiredNetworkType)
        assertTrue(any.requiresCharging())
        assertFalse(any.requiresBatteryNotLow())
    }

    @Test
    fun cancelEndsTheManualAndTheAutomaticRun() {
        scheduler.cancelRuns()

        assertEquals(listOf("cancel backup", "cancel automatic-backup"), work.asked)
    }

    @Test
    fun goingBackToThroughTheDayReplacesTheSlowerTimer() {
        settings = settings.copy(enabled = true)
        work.interval = 6 * HOUR
        work.wake = now + HOUR

        scheduler.sync()

        assertEquals(listOf("timer 1h replaced", "watch KEEP"), work.asked)
        assertNull(work.wake)
    }

    @Test
    fun aTimedChoiceArmsItsOwnTimerAndDropsTheLibraryWatch() {
        choose(Every.SIX_HOURS, lastStartedAt = now - HOUR)

        scheduler.sync()

        assertEquals(listOf("cancel automatic-backup-media", "timer 6h replaced"), work.asked)
        assertEquals(now + 5 * HOUR, work.wake)
        assertEquals(now + 5 * HOUR, marks.dueAt)
    }

    @Test
    fun onceADayTheTimerIsAimedAtTheTime() {
        choose(Every.DAILY, 22 * 60)

        scheduler.sync()

        assertEquals(listOf("cancel automatic-backup-media", "timer 24h replaced"), work.asked)
        assertEquals(at("2026-12-27T22:00"), work.wake)
        assertEquals(at("2026-12-27T22:00"), marks.dueAt)
    }

    /** The timer held back by Doze, or the phone off at the time: nothing was running to owe it. */
    @Test
    fun aDaysTimeThatPassedUnseenIsAskedForAfterMidnight() {
        choose(Every.DAILY, 23 * 60 + 30, lastStartedAt = at("2026-12-26T23:30"))
        now = at("2026-12-27T12:00")
        scheduler.sync()
        work.asked.clear()

        now = at("2026-12-28T00:20")
        scheduler.sync()

        assertEquals(listOf("cancel automatic-backup-media", "run KEEP", "timer 24h replaced"), work.asked)
        assertEquals(at("2026-12-27T23:30"), marks.dueAt)
    }

    @Test
    fun anOverdueRunIsAskedForAsTheTimerMovesOn() {
        choose(Every.SIX_HOURS, lastStartedAt = now - 7 * HOUR)

        scheduler.sync()

        assertEquals(listOf("cancel automatic-backup-media", "run KEEP", "timer 6h replaced"), work.asked)
        assertEquals(now, marks.dueAt)
        // Looked at again soon: should the run give up, nothing else would ask for it.
        assertEquals(now + HOUR, work.wake)
    }

    @Test
    fun aRunStillOwedIsLookedForAgainWithinTheHour() {
        choose(Every.DAILY, 22 * 60, lastStartedAt = now - HOUR)
        marks = marks.copy(dueAt = now - HOUR)

        scheduler.arm()

        assertEquals(now + HOUR, work.wake)
    }

    @Test
    fun aRunDueWhileTheLastOneStillGoesIsLookedForAgainWithinTheHour() {
        choose(Every.THREE_HOURS, lastStartedAt = now - 4 * HOUR)
        work.run = listOf(WorkInfo.State.RUNNING)

        scheduler.sync()

        assertEquals(now + HOUR, work.wake)
    }

    @Test
    fun aChangeThatLeavesARunDueAsksForItOnce() {
        choose(Every.SIX_HOURS)

        scheduler.changed()

        assertEquals(1, work.asked.count { it.startsWith("run ") })
    }

    @Test
    fun nothingThatHappensStartsATimedRunBeforeItIsDue() {
        choose(Every.THREE_HOURS, lastStartedAt = now - HOUR)

        scheduler.trigger(fromPerson = false)
        scheduler.trigger(fromPerson = true)

        assertEquals(emptyList<String>(), work.asked)
    }

    @Test
    fun aRunLeftQueuedByAnotherScheduleIsDroppedWhenThePersonChangesSomething() {
        choose(Every.THREE_HOURS, lastStartedAt = now - HOUR)
        work.run = listOf(WorkInfo.State.ENQUEUED)

        scheduler.trigger(fromPerson = false)
        assertEquals(emptyList<String>(), work.asked)

        scheduler.trigger(fromPerson = true)

        assertEquals(listOf("cancel automatic-backup"), work.asked)
    }

    @Test
    fun aRunStillOwedIsAskedForThoughItsDaysTimeHasNotComeRoundAgain() {
        choose(Every.DAILY, 23 * 60, lastStartedAt = at("2026-12-25T23:00"))
        marks = marks.copy(dueAt = at("2026-12-26T23:00"))

        scheduler.trigger(fromPerson = true)

        assertEquals(listOf("run KEEP"), work.asked)
    }

    @Test
    fun aChangeThePersonMakesRestartsTheRunningRunAndNothingElseDoes() {
        choose(Every.THREE_HOURS, lastStartedAt = now - 60_000)
        work.run = listOf(WorkInfo.State.RUNNING)

        scheduler.trigger(fromPerson = false)
        assertEquals(emptyList<String>(), work.asked)

        scheduler.trigger(fromPerson = true)

        assertEquals(listOf("run REPLACE"), work.asked)
        assertEquals(now, marks.dueAt)
    }

    @Test
    fun aChangeOfWhenLetsTheRunningRunFinishAndOwesNothing() {
        choose(Every.DAILY, 22 * 60, lastStartedAt = now - 60_000)
        work.run = listOf(WorkInfo.State.RUNNING)

        scheduler.changed(rescheduled = true)

        assertEquals(listOf("cancel automatic-backup-media", "timer 24h replaced"), work.asked)
        assertEquals(at("2026-12-27T22:00"), marks.dueAt)
    }

    @Test
    fun aChangeBackToThroughTheDayLetsTheRunningRunFinishToo() {
        settings = settings.copy(enabled = true)
        work.run = listOf(WorkInfo.State.RUNNING)

        scheduler.changed(rescheduled = true)

        assertEquals("run APPEND_OR_REPLACE", work.asked.first())
    }

    @Test
    fun newPhotosStartARunThroughTheDayOnly() {
        settings = settings.copy(enabled = true)
        scheduler.libraryChanged()
        assertEquals(listOf("watch APPEND_OR_REPLACE", "run KEEP"), work.asked)

        work.asked.clear()
        choose(Every.THREE_HOURS)
        scheduler.libraryChanged()

        assertEquals(emptyList<String>(), work.asked)
    }

    @Test
    fun cancelLeavesAPassedTimeOwedUntilARunStarts() {
        marks = AutomaticMarks(dueAt = now - HOUR)

        scheduler.cancelRuns()

        assertEquals(now - HOUR, marks.dueAt)
    }

    @Test
    fun switchingOffForgetsTheTimeAimedAt() {
        marks = AutomaticMarks(dueAt = now - HOUR)

        scheduler.sync()

        assertEquals(0, marks.dueAt)
    }

    @Test
    fun anUpdateAndAChangeOfClockArmTheScheduleAgain() {
        assertTrue(rearms("android.intent.action.MY_PACKAGE_REPLACED"))
        assertTrue(rearms("android.intent.action.TIMEZONE_CHANGED"))
        assertTrue(rearms("android.intent.action.TIME_SET"))
        assertFalse(rearms("android.intent.action.BATTERY_LOW"))
        assertFalse(rearms(null))
    }
}
