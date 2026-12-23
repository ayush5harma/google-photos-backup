package com.photosbackup.data

import android.content.Context
import android.provider.MediaStore
import androidx.work.*
import com.photosbackup.domain.AutomaticPolicy
import com.photosbackup.domain.AutomaticSettings
import com.photosbackup.domain.ScheduleSpec
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** WorkManager as the schedule uses it, so what it is asked for can be tested. */
interface WorkPort {
    fun states(name: String): List<WorkInfo.State>

    fun cancel(name: String)

    fun armTimer()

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

/** What starts automatic backups, and what ends them. */
class Scheduler(private val work: WorkPort, private val settings: () -> AutomaticSettings) {
    /** Arms or removes the timer and the library watch to match the setting. */
    fun sync() {
        if (!settings().enabled) {
            work.cancel(AutomaticSchedule.TIMER)
            work.cancel(AutomaticSchedule.MEDIA)
            // A queued run finds the switch off and does nothing; one already uploading ends.
            return
        }
        work.armTimer()
        work.watchMedia(ExistingWorkPolicy.KEEP)
    }

    /** Asks for an automatic run, if the switch is on. */
    fun trigger(fromPerson: Boolean) {
        val current = settings()
        if (!current.enabled) return
        val states = work.states(AutomaticSchedule.RUN)
        val policy =
            when (
                AutomaticPolicy.enqueue(
                    fromPerson,
                    running = WorkInfo.State.RUNNING in states,
                    waiting = WorkInfo.State.ENQUEUED in states || WorkInfo.State.BLOCKED in states,
                )
            ) {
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
 * [Scheduler] on WorkManager: an hourly timer and a watch on the photo library, both of which
 * only ask for the one queued run. WorkManager keeps them across reboots and app updates.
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

    private val background = Executors.newSingleThreadExecutor()

    private class Port(context: Context) : WorkPort {
        private val work = WorkManager.getInstance(context)

        override fun states(name: String) = work.getWorkInfosForUniqueWork(name).get().map { it.state }

        override fun cancel(name: String) {
            work.cancelUniqueWork(name)
        }

        override fun armTimer() {
            work.enqueueUniquePeriodicWork(
                TIMER,
                ExistingPeriodicWorkPolicy.KEEP,
                PeriodicWorkRequestBuilder<AutomaticTimerWorker>(1, TimeUnit.HOURS).build(),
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
        Scheduler(Port(context)) { Store.get(context).state.value.automatic }

    fun sync(context: Context) = scheduler(context).sync()

    fun watchMedia(context: Context, policy: ExistingWorkPolicy) = Port(context).watchMedia(policy)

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
        AutomaticSchedule.sync(applicationContext)
        AutomaticSchedule.trigger(applicationContext)
        return Result.success()
    }
}

/** Runs when Android reports new or changed photos or videos. */
class MediaWatchWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    override fun doWork(): Result {
        if (!Store.get(applicationContext).state.value.automatic.enabled) return Result.success()
        // Behind this one, not in its place: replacing would cancel the work that is running.
        AutomaticSchedule.watchMedia(applicationContext, ExistingWorkPolicy.APPEND_OR_REPLACE)
        AutomaticSchedule.trigger(applicationContext)
        return Result.success()
    }
}
