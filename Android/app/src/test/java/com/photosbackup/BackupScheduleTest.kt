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
        assertTrue(schedule.isDue(now, now, NEVER, utc))
        assertEquals(now, schedule.nextRun(now, now, NEVER, utc))
        assertEquals(NEVER, schedule.after(now, utc))
    }

    @Test
    fun anIntervalCountsFromTheLastRunsStart() {
        for ((every, hours) in listOf(Every.THREE_HOURS to 3, Every.SIX_HOURS to 6, Every.TWELVE_HOURS to 12)) {
            val schedule = BackupSchedule(every)
            val last = at("2026-12-27T10:00")
            val next = last + hours * HOUR

            assertTrue(schedule.timed)
            assertEquals(next, schedule.after(last, utc))
            assertFalse(schedule.isDue(next - 1, last, next, utc))
            assertTrue(schedule.isDue(next, last, next, utc))
            assertEquals(next, schedule.nextRun(last + HOUR, last, next, utc))
            assertEquals(next + 1, schedule.nextRun(next + 1, last, next, utc))
        }
    }

    @Test
    fun anIntervalRunsOnAcrossMidnight() {
        val schedule = BackupSchedule(Every.SIX_HOURS)
        val last = at("2026-12-27T21:00")

        assertFalse(schedule.isDue(at("2026-12-28T02:59"), last, NEVER, utc))
        assertEquals(at("2026-12-28T03:00"), schedule.nextRun(at("2026-12-28T00:30"), last, NEVER, utc))
        assertTrue(schedule.isDue(at("2026-12-28T03:00"), last, NEVER, utc))
    }

    @Test
    fun onceADayATimeThatPassedIsOwedAlsoAfterMidnight() {
        val schedule = daily(23, 30)
        val last = at("2026-12-26T23:30")
        val aimed = at("2026-12-27T23:30")

        assertFalse(schedule.isDue(aimed - 1, last, aimed, utc))
        assertTrue(schedule.isDue(aimed, last, aimed, utc))
        assertTrue(schedule.isDue(at("2026-12-28T00:20"), last, aimed, utc))
    }

    @Test
    fun missedDaysAreOneRunNotOneEach() {
        val schedule = daily(23, 30)
        val aimed = at("2026-12-27T23:30")
        val back = at("2026-12-31T09:00")

        assertTrue(schedule.isDue(back, at("2026-12-26T23:30"), aimed, utc))
        assertEquals(back, schedule.nextRun(back, at("2026-12-26T23:30"), aimed, utc))
        // One run starts, and the next is the next time it is that time of day.
        val next = schedule.after(back, utc)
        assertEquals(at("2026-12-31T23:30"), next)
        assertFalse(schedule.isDue(back + 1, back, next, utc))
    }

    @Test
    fun aRunStartedSinceTheTimeAimedAtLeavesNothingOwed() {
        val schedule = daily(9)
        val aimed = at("2026-12-27T09:00")
        val now = at("2026-12-27T10:00")

        assertFalse(schedule.isDue(now, aimed + 1, aimed, utc))
        assertEquals(at("2026-12-28T09:00"), schedule.nextRun(now, aimed + 1, aimed, utc))
    }

    @Test
    fun aDayChosenAfterItsTimeWaitsForTheNextOne() {
        val now = at("2026-12-27T10:00")

        assertTrue(BackupSchedule(Every.TWELVE_HOURS).isDue(now, NEVER, NEVER, utc))
        assertFalse(daily(9).isDue(now, NEVER, NEVER, utc))
        assertEquals(at("2026-12-28T09:00"), daily(9).nextRun(now, NEVER, NEVER, utc))
        assertFalse(daily(11).isDue(now, NEVER, NEVER, utc))
        assertEquals(at("2026-12-27T11:00"), daily(11).nextRun(now, NEVER, NEVER, utc))
    }

    @Test
    fun aTimeStillToComeIsWorkedOutAfresh() {
        val now = at("2026-12-27T10:00", berlin)
        // Aimed in UTC before the phone moved to Berlin: 22:00 there is 23:00 here.
        val aimed = at("2026-12-27T22:00")

        assertEquals(at("2026-12-27T22:00", berlin), daily(22).nextRun(now, NEVER, aimed, berlin))
    }

    @Test
    fun aClockSetBackHoldsNoLongerThanTheNextTime() {
        val now = at("2026-12-27T10:00")
        val later = at("2026-12-29T10:00")

        assertTrue(BackupSchedule(Every.THREE_HOURS).isDue(now, later, later + 3 * HOUR, utc))
        assertEquals(at("2026-12-27T11:00"), daily(11).nextRun(now, later, at("2026-12-29T11:00"), utc))
    }

    @Test
    fun aTimeTheClocksSkipComesWhenTheyLand() {
        // Berlin goes from 02:00 to 03:00 on 2027-03-28.
        val schedule = daily(2, 30)
        val last = at("2027-03-27T02:30", berlin)
        val landed = at("2027-03-28T03:30", berlin)

        assertEquals(landed, schedule.nextRun(at("2027-03-28T01:00", berlin), last, NEVER, berlin))
        assertFalse(schedule.isDue(landed - 1, last, landed, berlin))
        assertTrue(schedule.isDue(landed, last, landed, berlin))
        assertEquals(at("2027-03-29T02:30", berlin), schedule.after(landed, berlin))
    }

    @Test
    fun aTimeTheClocksRepeatRunsOnce() {
        // Berlin goes from 03:00 back to 02:00 on 2026-10-25.
        val schedule = daily(2, 30)
        val first = at("2026-10-25T02:30", berlin)
        val next = schedule.after(first, berlin)

        assertEquals(at("2026-10-26T02:30", berlin), next)
        assertFalse(schedule.isDue(first + HOUR, first, next, berlin))
    }

    @Test
    fun anIntervalIsElapsedTimeWhateverTheClocksDo() {
        val schedule = BackupSchedule(Every.THREE_HOURS)
        val last = at("2027-03-28T00:30", berlin)

        assertEquals(last + 3 * HOUR, schedule.after(last, berlin))
        assertFalse(schedule.isDue(last + 3 * HOUR - 1, last, last + 3 * HOUR, berlin))
    }
}
