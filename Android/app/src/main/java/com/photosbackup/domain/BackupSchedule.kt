package com.photosbackup.domain

import java.time.Instant
import java.time.LocalTime
import java.time.ZoneId

/** The choices under "When", in the order shown. [everyMillis] is null for all but the intervals. */
enum class Every(val title: String, val everyMillis: Long? = null) {
    DAY_LONG("Through the day"),
    THREE_HOURS("Every 3 hours", 3 * 3_600_000L),
    SIX_HOURS("Every 6 hours", 6 * 3_600_000L),
    TWELVE_HOURS("Every 12 hours", 12 * 3_600_000L),
    DAILY("Once a day at"),
}

/**
 * When automatic backups may start. The iPhone and Mac apps carry the same rule in Swift
 * (2026-12-27), so a change here is a change there.
 *
 * A timed choice keeps one time a run is waited for, [slot]. It is set when the choice is made
 * and moved on by each automatic run's start: to that start plus the interval, or to the next
 * time it is T. Once it has passed it stands until a run starts, also after midnight, so a
 * timer held back or a phone that was off loses nothing, and missed times do not add up.
 *
 * [lastRun] is that start and [aimedAt] the time kept, in epoch milliseconds, 0 for none. A
 * [lastRun] later than now means the clock was set back and counts as none, and a time kept
 * that is still to come is worked out again, so neither holds runs longer than the schedule
 * would. [minuteOfDay] is local time, and is kept while another choice is shown.
 */
data class BackupSchedule(val every: Every = Every.DAY_LONG, val minuteOfDay: Int = 22 * 60) {
    /** Runs wait for a time of their own; new photos do not start one. */
    val timed get() = every != Every.DAY_LONG

    /** The time to keep; 0 through the day, which waits for none. */
    fun slot(now: Long, lastRun: Long, aimedAt: Long, zone: ZoneId): Long {
        if (!timed) return 0
        val last = if (lastRun in 1..now) lastRun else 0
        if (aimedAt in 1..now && last <= aimedAt) return aimedAt
        every.everyMillis?.let { return if (last == 0L) now else maxOf(last + it, now) }
        val today = dayTime(now, zone, 0)
        return if (today > now) today else dayTime(now, zone, 1)
    }

    fun isDue(now: Long, lastRun: Long, aimedAt: Long, zone: ZoneId) = slot(now, lastRun, aimedAt, zone) <= now

    /** The earliest moment, [now] or later, at which a run is due. */
    fun nextRun(now: Long, lastRun: Long, aimedAt: Long, zone: ZoneId) =
        maxOf(now, slot(now, lastRun, aimedAt, zone))

    /** The time to keep once a run has started at [start]. */
    fun after(start: Long, zone: ZoneId) = slot(start, start, 0, zone)

    /**
     * T on the local day [days] after [now]'s. A time the clocks skip comes out as far past the
     * gap as it was into it, and one they repeat as its first occurrence (java.time's `atZone`).
     */
    private fun dayTime(now: Long, zone: ZoneId, days: Long): Long =
        Instant.ofEpochMilli(now)
            .atZone(zone)
            .toLocalDate()
            .plusDays(days)
            .atTime(LocalTime.of(minuteOfDay / 60, minuteOfDay % 60))
            .atZone(zone)
            .toInstant()
            .toEpochMilli()
}
