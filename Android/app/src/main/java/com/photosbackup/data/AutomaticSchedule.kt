package com.photosbackup.data

import android.content.Context
import android.provider.MediaStore
import androidx.work.*
import com.photosbackup.domain.AutomaticPolicy
import com.photosbackup.domain.AutomaticSettings
import com.photosbackup.domain.ScheduleSpec
import java.time.ZoneId
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** WorkManager as the schedule uses it, so what it is asked for can be tested. */
interface WorkPort {
    fun states(name: String): List<WorkInfo.State>

    fun cancel(name: String)

    /** The armed timer's repeat interval; null with none armed. */
    fun timerInterval(): Long?

    /**
     * [nextAt] is the time of the next firing, null for the interval's own. [replace] lays
     * both over an armed timer; without it that one stays as it is.
     */
    fun armTimer(everyMillis: Long, nextAt: Long?, replace: Boolean)

    fun watchMedia(policy: ExistingWorkPolicy)

    /** Queues the one automatic run. */
    fun run(constraints: Constraints, policy: ExistingWorkPolicy)
}

fun runConstraints(spec: ScheduleSpec) =
    Constraints.Builder()
        .setRequiredNetworkType(if (spec.unmetered) NetworkType.UNMETERED else NetworkType.CONNECTED)
        .setRequiresCharging(spec.charging)
        .setRequiresBatteryNotLow(spec.batteryNotLow)
        .build()

/**
 * What starts automatic backups, and what ends them.
 *
 * With a timed schedule nothing starts a run unless [BackupSchedule] says one is due. The time
 * it aims at is kept with the marks, so that one which passed is still known after a reboot or
 * the end of the process.
 */
class Scheduler(
    private val work: WorkPort,
    private val settings: () -> AutomaticSettings,
    private val marks: () -> AutomaticMarks = { AutomaticMarks() },
    /** Changes the kept marks, under the store's lock. */
    private val mark: ((AutomaticMarks) -> AutomaticMarks) -> Unit = {},
    private val clock: () -> Long = System::currentTimeMillis,
    private val zone: () -> ZoneId = { ZoneId.systemDefault() },
) {
    /**
     * Arms or removes the timer and the library watch to match the setting. A timed run that
     * is due is asked for first: the timer is then moved on from now, and this may be the
     * process start that the timer's own firing caused.
     */
    fun sync() {
        val current = settings()
        if (!current.enabled) {
            work.cancel(AutomaticSchedule.TIMER)
            work.cancel(AutomaticSchedule.MEDIA)
            mark { it.copy(dueAt = 0) }
            // A queued run finds the switch off and does nothing; one already uploading ends.
            return
        }
        if (current.schedule.timed) {
            work.cancel(AutomaticSchedule.MEDIA)
            trigger(fromPerson = false)
            arm()
        } else {
            arm()
            work.watchMedia(ExistingWorkPolicy.KEEP)
        }
    }

    /**
     * A change the person made. The run is asked for first, so that [sync] finds it and does
     * not ask for one that this call would then replace while it was starting.
     */
    fun changed(rescheduled: Boolean = false) {
        trigger(fromPerson = true, rescheduled = rescheduled)
        sync()
    }

    /** Sets the timer alone: what a run does once it has started, which moves the next one on. */
    fun arm() {
        val current = settings()
        if (!current.enabled) return
        val schedule = current.schedule
        if (!schedule.timed) {
            // Hourly is left as it stands; a slower one from a timed schedule is replaced.
            val armed = work.timerInterval()
            work.armTimer(
                AutomaticSchedule.HOUR, null,
                replace = armed != null && armed != AutomaticSchedule.HOUR,
            )
        } else {
            val now = clock()
            var slot = 0L
            // Worked out and kept in one step: a run starting meanwhile is not written over.
            mark { kept ->
                slot = schedule.slot(now, kept.lastStartedAt, kept.dueAt, zone())
                kept.copy(dueAt = slot)
            }
            // A run that is due can still give up (other work holding the accounts, the pause
            // after a cut-off) or find one going, so it is looked for again within the hour.
            work.armTimer(
                schedule.every.everyMillis ?: AutomaticSchedule.DAY,
                if (slot <= now) now + AutomaticSchedule.HOUR else slot,
                replace = true,
            )
        }
    }

    /** New or changed photos: they wait for a timed schedule, and its watch is not renewed. */
    fun libraryChanged() {
        val current = settings()
        if (!current.enabled || current.schedule.timed) return
        // Behind the one running, not in its place: replacing would cancel that work.
        work.watchMedia(ExistingWorkPolicy.APPEND_OR_REPLACE)
        trigger(fromPerson = false)
    }

    /** Asks for an automatic run, if the switch is on and the schedule allows one. */
    fun trigger(fromPerson: Boolean, rescheduled: Boolean = false) {
        val current = settings()
        if (!current.enabled) return
        val states = work.states(AutomaticSchedule.RUN)
        val running = WorkInfo.State.RUNNING in states
        val waiting = WorkInfo.State.ENQUEUED in states || WorkInfo.State.BLOCKED in states
        // A condition the person changes takes effect at once; a change of When lets the
        // running run finish.
        val restart = fromPerson && !rescheduled
        if (current.schedule.timed) {
            if (running && !restart) return
            val now = clock()
            val kept = marks()
            if (!running && !current.schedule.isDue(now, kept.lastStartedAt, kept.dueAt, zone())) {
                // Queued under another schedule: it would do nothing, and would keep its old
                // conditions when a run is next asked for.
                if (fromPerson && waiting) work.cancel(AutomaticSchedule.RUN)
                return
            }
            // Its start moved the time on, so the run that replaces it is owed from now.
            if (running) mark { it.copy(dueAt = now) }
        }
        val policy =
            when (AutomaticPolicy.enqueue(restart, running, waiting)) {
                AutomaticPolicy.Enqueue.NEW -> ExistingWorkPolicy.KEEP
                AutomaticPolicy.Enqueue.AFTER_RUNNING -> ExistingWorkPolicy.APPEND_OR_REPLACE
                AutomaticPolicy.Enqueue.REPLACE -> ExistingWorkPolicy.REPLACE
                AutomaticPolicy.Enqueue.NOTHING -> return
            }
        work.run(runConstraints(AutomaticPolicy.schedule(current)), policy)
    }

    /** Cancel ends a manual run and an automatic one, running or waiting. */
    fun cancelRuns() {
        work.cancel(AutomaticSchedule.MANUAL)
        work.cancel(AutomaticSchedule.RUN)
    }
}

/**
 * [Scheduler] on WorkManager: a timer and, through the day, a watch on the photo library, both
 * of which only ask for the one queued run. WorkManager keeps them across reboots and app
 * updates. The timer carries no constraints; the run it asks for carries the person's.
 *
 * Read on 2026-12-27: a periodic request's interval is at least 15 minutes and its initial
 * delay holds only the first run; `setNextScheduleTimeOverride` (2.9.0) sets the one next
 * time, over interval and flex, and is cleared by that run. Once the timer has fired, 2.10.1
 * holds it at least 15 minutes after that. Content URI triggers cannot be periodic.
 */
object AutomaticSchedule {
    /** BackupWorker's own unique name. */
    const val MANUAL = "backup"
    const val RUN = "automatic-backup"
    const val TIMER = "automatic-backup-timer"
    const val MEDIA = "automatic-backup-media"

    /** The Mac's and iPhone's settle time after the library changes. */
    private const val SETTLE_SECONDS = 20L
    private const val LATEST_SECONDS = 120L

    const val HOUR = 3_600_000L
    const val DAY = 24 * HOUR

    private val background = Executors.newSingleThreadExecutor()

    private class Port(context: Context) : WorkPort {
        private val work = WorkManager.getInstance(context)

        override fun states(name: String) = work.getWorkInfosForUniqueWork(name).get().map { it.state }

        override fun cancel(name: String) {
            work.cancelUniqueWork(name)
        }

        override fun timerInterval() =
            work.getWorkInfosForUniqueWork(TIMER).get()
                .firstOrNull { !it.state.isFinished }
                ?.periodicityInfo
                ?.repeatIntervalMillis

        /**
         * UPDATE keeps when the timer was last armed or fired, and also an earlier override,
         * which is why the hourly one clears it (WorkerUpdater, WorkManager 2.10.1).
         */
        override fun armTimer(everyMillis: Long, nextAt: Long?, replace: Boolean) {
            val request = PeriodicWorkRequestBuilder<AutomaticTimerWorker>(everyMillis, TimeUnit.MILLISECONDS)
            if (nextAt == null) request.clearNextScheduleTimeOverride() else request.setNextScheduleTimeOverride(nextAt)
            work.enqueueUniquePeriodicWork(
                TIMER,
                if (replace) ExistingPeriodicWorkPolicy.UPDATE else ExistingPeriodicWorkPolicy.KEEP,
                request.build(),
            )
        }

        /**
         * A content trigger fires once, so each firing arms the next one. Android cannot persist
         * such a job; WorkManager schedules it again after a reboot.
         */
        override fun watchMedia(policy: ExistingWorkPolicy) {
            val constraints =
                Constraints.Builder()
                    .addContentUriTrigger(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, true)
                    .addContentUriTrigger(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, true)
                    .setTriggerContentUpdateDelay(SETTLE_SECONDS, TimeUnit.SECONDS)
                    .setTriggerContentMaxDelay(LATEST_SECONDS, TimeUnit.SECONDS)
                    .build()
            work.enqueueUniqueWork(
                MEDIA,
                policy,
                OneTimeWorkRequestBuilder<MediaWatchWorker>().setConstraints(constraints).build(),
            )
        }

        override fun run(constraints: Constraints, policy: ExistingWorkPolicy) {
            work.enqueueUniqueWork(
                RUN,
                policy,
                OneTimeWorkRequestBuilder<AutomaticBackupWorker>()
                    .setConstraints(constraints)
                    .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 1, TimeUnit.MINUTES)
                    .build(),
            )
        }
    }

    private fun scheduler(context: Context) =
        Scheduler(
            Port(context),
            settings = { Store.get(context).state.value.automatic },
            marks = { Store.get(context).state.value.marks },
            mark = { change -> runCatching { Store.get(context).mark(change) } },
        )

    /** [syncNow] off the calling thread, then [done]. */
    fun sync(context: Context, done: () -> Unit = {}) {
        val application = context.applicationContext
        background.execute {
            runCatching { syncNow(application) }
            done()
        }
    }

    /** Reads WorkManager's database, as [trigger] does, so not for the main thread. */
    @Synchronized
    fun syncNow(context: Context) = scheduler(context).sync()

    @Synchronized
    fun arm(context: Context) = scheduler(context).arm()

    /** [Scheduler.changed] off the calling thread, for the screens. */
    fun changedLater(context: Context, rescheduled: Boolean) {
        val application = context.applicationContext
        background.execute { runCatching { synchronized(this) { scheduler(application).changed(rescheduled) } } }
    }

    @Synchronized
    fun libraryChanged(context: Context) = scheduler(context).libraryChanged()

    /**
     * [fromPerson] is for a change they made, which takes effect now. Reads WorkManager's
     * database, so not for the main thread.
     */
    @Synchronized
    fun trigger(context: Context, fromPerson: Boolean = false) = scheduler(context).trigger(fromPerson)

    /** [trigger] off the calling thread, for the screens. */
    fun triggerLater(context: Context, fromPerson: Boolean = false) {
        val application = context.applicationContext
        background.execute { runCatching { trigger(application, fromPerson) } }
    }

    fun cancelRuns(context: Context) = scheduler(context).cancelRuns()
}

class AutomaticTimerWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    override fun doWork(): Result {
        AutomaticSchedule.syncNow(applicationContext)
        AutomaticSchedule.trigger(applicationContext)
        return Result.success()
    }
}

/** Runs when Android reports new or changed photos or videos. */
class MediaWatchWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    override fun doWork(): Result {
        AutomaticSchedule.libraryChanged(applicationContext)
        return Result.success()
    }
}
