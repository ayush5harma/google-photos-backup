package com.photosbackup.data

import android.content.Context
import android.provider.MediaStore
import androidx.work.*
import com.photosbackup.domain.AutomaticPolicy
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * What starts automatic backups: an hourly timer and a watch on the photo library, both of which
 * only ask for the one queued run. WorkManager keeps them across reboots and app updates.
 */
object AutomaticSchedule {
    const val RUN = "automatic-backup"
    private const val TIMER = "automatic-backup-timer"
    private const val MEDIA = "automatic-backup-media"

    /** The Mac's and iPhone's settle time after the library changes. */
    private const val SETTLE_SECONDS = 20L
    private const val LATEST_SECONDS = 120L

    private val background = Executors.newSingleThreadExecutor()

    /** [trigger] off the calling thread, for the screens. */
    fun triggerLater(context: Context, fromPerson: Boolean = false) {
        val application = context.applicationContext
        background.execute { runCatching { trigger(application, fromPerson) } }
    }

    /** Arms or removes the timer and the library watch to match the setting. */
    fun sync(context: Context) {
        val work = WorkManager.getInstance(context)
        if (!Store.get(context).state.value.automatic.enabled) {
            work.cancelUniqueWork(TIMER)
            work.cancelUniqueWork(MEDIA)
            // A queued run finds the switch off and does nothing; one already uploading ends.
            return
        }
        work.enqueueUniquePeriodicWork(
            TIMER,
            ExistingPeriodicWorkPolicy.KEEP,
            PeriodicWorkRequestBuilder<AutomaticTimerWorker>(1, TimeUnit.HOURS).build(),
        )
        watchMedia(context, ExistingWorkPolicy.KEEP)
    }

    /**
     * A content trigger fires once, so each firing arms the next one. Android cannot persist
     * such a job; WorkManager schedules it again after a reboot.
     */
    fun watchMedia(context: Context, policy: ExistingWorkPolicy) {
        val constraints =
            Constraints.Builder()
                .addContentUriTrigger(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, true)
                .addContentUriTrigger(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, true)
                .setTriggerContentUpdateDelay(SETTLE_SECONDS, TimeUnit.SECONDS)
                .setTriggerContentMaxDelay(LATEST_SECONDS, TimeUnit.SECONDS)
                .build()
        WorkManager.getInstance(context)
            .enqueueUniqueWork(
                MEDIA,
                policy,
                OneTimeWorkRequestBuilder<MediaWatchWorker>().setConstraints(constraints).build(),
            )
    }

    /**
     * Asks for an automatic run, if the switch is on. [fromPerson] is for a change they made,
     * which takes effect now. Reads WorkManager's database, so not for the main thread.
     */
    @Synchronized
    fun trigger(context: Context, fromPerson: Boolean = false) {
        val settings = Store.get(context).state.value.automatic
        if (!settings.enabled) return
        val work = WorkManager.getInstance(context)
        val states = work.getWorkInfosForUniqueWork(RUN).get().map { it.state }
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
        val spec = AutomaticPolicy.schedule(settings)
        val constraints =
            Constraints.Builder()
                .setRequiredNetworkType(if (spec.unmetered) NetworkType.UNMETERED else NetworkType.CONNECTED)
                .setRequiresCharging(spec.charging)
                .setRequiresBatteryNotLow(spec.batteryNotLow)
                .build()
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
