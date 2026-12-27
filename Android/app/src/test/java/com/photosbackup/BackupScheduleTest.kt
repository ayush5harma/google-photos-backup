package com.photosbackup

import com.photosbackup.domain.BackupSchedule
import com.photosbackup.domain.Every
import java.time.LocalDateTime
import java.time.ZoneId
import java.time.ZoneOffset
import org.junit.Assert.*
import org.junit.Test

private const val HOUR = 3_600_000L
private const val NEVER = 0L

/** The same rule as the iPhone and Mac apps': see [BackupSchedule]. */
class BackupScheduleTest {
    private val utc = ZoneOffset.UTC
    private val berlin = ZoneId.of("Europe/Berlin")

    private fun at(text: String, zone: ZoneId = utc) =
        LocalDateTime.parse(text).atZone(zone).toInstant().toEpochMilli()

    private fun daily(hour: Int, minute: Int = 0) = BackupSchedule(Every.DAILY, hour * 60 + minute)

    @Test
    fun throughTheDayNothingIsHeldBack() {
        val schedule = BackupSchedule()
        val now = at("2026-12-27T10:00")

        assertFalse(schedule.timed)
        assertTrue(schedule.isDue(now, now, utc))
        assertEquals(now, schedule.nextRun(now, now, utc))
    }

    @Test
    fun anIntervalCountsFromTheLastRunsStart() {
        for ((every, hours) in listOf(Every.THREE_HOURS to 3, Every.SIX_HOURS to 6, Every.TWELVE_HOURS to 12)) {
            val schedule = BackupSchedule(every)
            val last = at("2026-12-27T10:00")
            val next = last + hours * HOUR

            assertTrue(schedule.timed)
            assertFalse(schedule.isDue(next - 1, last, utc))
            assertTrue(schedule.isDue(next, last, utc))
            assertEquals(next, schedule.nextRun(last + HOUR, last, utc))
            assertEquals(next + 1, schedule.nextRun(next + 1, last, utc))
        }
    }

    @Test
    fun anIntervalRunsOnAcrossMidnight() {
        val schedule = BackupSchedule(Every.SIX_HOURS)
        val last = at("2026-12-27T21:00")

        assertFalse(schedule.isDue(at("2026-12-28T02:59"), last, utc))
        assertEquals(at("2026-12-28T03:00"), schedule.nextRun(at("2026-12-28T00:30"), last, utc))
        assertTrue(schedule.isDue(at("2026-12-28T03:00"), last, utc))
    }

    @Test
    fun onceADayIsDueFromTodaysTimeUntilARunHasStartedSinceIt() {
        val schedule = daily(22, 30)
        val yesterday = at("2026-12-26T22:31")

        assertFalse(schedule.isDue(at("2026-12-27T22:29"), yesterday, utc))
        assertEquals(at("2026-12-27T22:30"), schedule.nextRun(at("2026-12-27T12:00"), yesterday, utc))
        assertTrue(schedule.isDue(at("2026-12-27T22:30"), yesterday, utc))
        // A run started before today's time does not count for it.
        assertTrue(schedule.isDue(at("2026-12-27T23:00"), at("2026-12-27T22:29"), utc))
        assertFalse(schedule.isDue(at("2026-12-27T23:00"), at("2026-12-27T22:30"), utc))
        assertEquals(
            at("2026-12-28T22:30"),
            schedule.nextRun(at("2026-12-27T23:00"), at("2026-12-27T22:30"), utc),
        )
    }

    @Test
    fun onceADayLooksAtTodaysTimeAfterMidnight() {
        val schedule = daily(23, 55)
        val beforeYesterdays = at("2026-12-26T12:00")

        // Yesterday's time was missed; only today's makes a run due.
        assertFalse(schedule.isDue(at("2026-12-28T00:05"), beforeYesterdays, utc))
        assertEquals(at("2026-12-28T23:55"), schedule.nextRun(at("2026-12-28T00:05"), beforeYesterdays, utc))
    }

    @Test
    fun withNoPreviousRunAnIntervalIsDueAndADayWaitsForItsTime() {
        val now = at("2026-12-27T10:00")

        assertTrue(BackupSchedule(Every.TWELVE_HOURS).isDue(now, NEVER, utc))
        assertEquals(now, BackupSchedule(Every.TWELVE_HOURS).nextRun(now, NEVER, utc))
        assertTrue(daily(9).isDue(now, NEVER, utc))
        assertFalse(daily(11).isDue(now, NEVER, utc))
        assertEquals(at("2026-12-27T11:00"), daily(11).nextRun(now, NEVER, utc))
    }

    @Test
    fun aPreviousRunInTheFutureHoldsNothingBack() {
        val now = at("2026-12-27T10:00")
        val later = at("2026-12-29T10:00")

        assertTrue(BackupSchedule(Every.THREE_HOURS).isDue(now, later, utc))
        assertTrue(daily(9).isDue(now, later, utc))
        assertFalse(daily(11).isDue(now, later, utc))
        assertEquals(at("2026-12-27T11:00"), daily(11).nextRun(now, later, utc))
    }

    @Test
    fun aTimeTheClocksSkipComesWhenTheyLand() {
        // Berlin goes from 02:00 to 03:00 on 2027-03-28.
        val schedule = daily(2, 30)
        val last = at("2027-03-27T02:30", berlin)
        val landed = at("2027-03-28T03:30", berlin)

        assertEquals(landed, schedule.nextRun(at("2027-03-28T01:00", berlin), last, berlin))
        assertFalse(schedule.isDue(landed - 1, last, berlin))
        assertTrue(schedule.isDue(landed, last, berlin))
        assertEquals(at("2027-03-29T02:30", berlin), schedule.nextRun(landed, landed, berlin))
    }

    @Test
    fun aTimeTheClocksRepeatRunsOnce() {
        // Berlin goes from 03:00 back to 02:00 on 2026-10-25.
        val schedule = daily(2, 30)
        val first = at("2026-10-25T02:30", berlin)
        val second = first + HOUR

        assertTrue(schedule.isDue(first, first - 24 * HOUR, berlin))
        assertFalse(schedule.isDue(second, first, berlin))
        assertEquals(at("2026-10-26T02:30", berlin), schedule.nextRun(second, first, berlin))
    }

    @Test
    fun anIntervalIsElapsedTimeWhateverTheClocksDo() {
        val schedule = BackupSchedule(Every.THREE_HOURS)
        val last = at("2027-03-28T00:30", berlin)

        assertEquals(last + 3 * HOUR, schedule.nextRun(last + HOUR, last, berlin))
        assertFalse(schedule.isDue(last + 3 * HOUR - 1, last, berlin))
    }

    @Test
    fun theNextWakeIsAlwaysAheadEvenWhileARunIsDue() {
        val now = at("2026-12-27T10:00")
        val three = BackupSchedule(Every.THREE_HOURS)

        assertEquals(now + 3 * HOUR, three.wakeAfter(now, NEVER, utc))
        assertEquals(now + 2 * HOUR, three.wakeAfter(now, now - HOUR, utc))
        assertEquals(at("2026-12-28T09:00"), daily(9).wakeAfter(now, NEVER, utc))
        assertEquals(at("2026-12-27T11:00"), daily(11).wakeAfter(now, NEVER, utc))
    }
}
