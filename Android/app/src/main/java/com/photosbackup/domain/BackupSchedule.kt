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
 * (2026-12-27), so a change here is a change there: an interval counts from the last automatic
 * run's start; once a day at T is due from today's T until a run has started since it.
 *
 * [lastRun] is that start in epoch milliseconds, 0 for never. One later than [now] means the
 * clock was set back, and counts as none, so that it cannot hold runs for as long as the step.
 * [minuteOfDay] is local time, and is kept while another choice is shown.
 */
data class BackupSchedule(val every: Every = Every.DAY_LONG, val minuteOfDay: Int = 22 * 60) {
    /** Runs wait for a time of their own; new photos do not start one. */
    val timed get() = every != Every.DAY_LONG

    fun isDue(now: Long, lastRun: Long, zone: ZoneId): Boolean {
        if (!timed) return true
        val last = if (lastRun in 1..now) lastRun else 0
        every.everyMillis?.let { return last == 0L || now - last >= it }
        val today = dayTime(now, zone, 0)
        return now >= today && last < today
    }

    /** The earliest moment, [now] or later, at which a run is due. */
    fun nextRun(now: Long, lastRun: Long, zone: ZoneId): Long =
        if (isDue(now, lastRun, zone)) now
        else every.everyMillis?.let { lastRun + it }
            ?: dayTime(now, zone, if (now < dayTime(now, zone, 0)) 0 else 1)

    /**
     * When to look again, always after [now]: [nextRun], or while a run is due (and about to be
     * asked for) the time after it, so that a look is never scheduled into the past.
     */
    fun wakeAfter(now: Long, lastRun: Long, zone: ZoneId): Long =
        if (!isDue(now, lastRun, zone)) nextRun(now, lastRun, zone)
        else every.everyMillis?.let { now + it }
            ?: dayTime(now, zone, if (now < dayTime(now, zone, 0)) 0 else 1)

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
