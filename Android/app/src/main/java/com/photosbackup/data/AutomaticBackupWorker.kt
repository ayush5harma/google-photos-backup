package com.photosbackup.data

import android.content.Context
import android.os.Build
import androidx.work.WorkerParameters
import com.photosbackup.domain.AutomaticPolicy

/**
 * One automatic run: [AutomaticRun] decides, [BackupWorker] uploads. It takes no input; the
 * accounts, credentials and selection are read where a manual backup reads them.
 *
 * Without a foreground service it is an ordinary job, which Android ends after about ten
 * minutes: what is confirmed is kept and the rest waits for a later run.
 */
class AutomaticBackupWorker(context: Context, params: WorkerParameters) : BackupWorker(context, params) {
    override val title = "Automatic backup"

    override fun doWork(): Result {
        val device = PhoneDevice(applicationContext)
        val automatic = AutomaticRun(store, device)
        val start = automatic.start(runAttemptCount) { isStopped }
        // A timed schedule counts from the start just recorded, or looks again from now.
        if (store.state.value.automatic.schedule.timed)
            runCatching { AutomaticSchedule.arm(applicationContext) }
        val begun =
            when (start) {
                is AutomaticRun.Start.Skip -> return if (start.retry) Result.retry() else Result.success()
                is AutomaticRun.Start.Go -> start
            }
        val foreground =
            AutomaticPolicy.foregroundAllowed(
                Build.VERSION.SDK_INT,
                exempt = applicationContext.batteryOptimizationIgnored(),
                visible = AppVisibility.visible,
                refusedAt = begun.state.marks.foregroundRefusedAt,
                now = System.currentTimeMillis(),
            )
        var refused = false
        val failed =
            backUp(begun.state.generation) {
                if (foreground)
                    try {
                        enterForeground()
                    } catch (e: Exception) {
                        // Run again without one, as an ordinary job: after a failed request
                        // WorkManager believes this one is in the foreground.
                        runCatching {
                            store.mark { it.copy(foregroundRefusedAt = System.currentTimeMillis()) }
                        }
                        refused = true
                        return@backUp null
                    }
                begun.plan
            }
        val finish = automatic.finish(begun, failed, ended, runAttemptCount, noForeground = refused)
        AutomaticNotifications.post(applicationContext, finish.notices)
        return if (finish.retry) Result.retry() else Result.success()
    }
}
