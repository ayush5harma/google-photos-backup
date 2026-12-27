package com.photosbackup.data

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.work.*
import com.photosbackup.presentation.MainActivity
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking

/**
 * Keeps the update's download going when the person leaves the app. Measured 2026-12-27: Android
 * froze the app's process about ten seconds after it left the foreground, for 95 seconds, and the
 * download's connection died. Its input is only the job's token: a rerun after the process died
 * finds no job and does nothing, and the next tap on Update goes on from what is on disk.
 */
class UpdateDownloadWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    private val halted = AtomicBoolean(false)

    override fun onStopped() {
        halted.set(true)
        super.onStopped()
    }

    private fun foreground(version: String, bytes: Long, total: Long): ForegroundInfo {
        val manager = applicationContext.getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL, "App updates", NotificationManager.IMPORTANCE_LOW)
        )
        val open =
            PendingIntent.getActivity(
                applicationContext,
                0,
                Intent(applicationContext, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
                PendingIntent.FLAG_IMMUTABLE,
            )
        val notification =
            NotificationCompat.Builder(applicationContext, CHANNEL)
                .setSmallIcon(android.R.drawable.stat_sys_download)
                .setContentTitle("Downloading Photos Backup $version")
                .setProgress(STEPS, if (total > 0) (bytes * STEPS / total).toInt() else 0, total <= 0)
                .setContentIntent(open)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .addAction(0, "Stop", WorkManager.getInstance(applicationContext).createCancelPendingIntent(id))
                .build()
        return if (Build.VERSION.SDK_INT >= 29)
            ForegroundInfo(NOTIFICATION, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        else ForegroundInfo(NOTIFICATION, notification)
    }

    override fun doWork(): Result {
        val update = UpdateController.claim(inputData.getString(TOKEN).orEmpty()) ?: return Result.success()
        // Android 12 and later may refuse this when the app is not in front. The download then
        // runs as ordinary work, which Android ends after about ten minutes; what arrived is kept.
        val inForeground =
            runCatching { setForegroundAsync(foreground(update.version, 0, update.asset.size)).get() }.isSuccess
        val notifier =
            if (!inForeground) null
            else
                CoroutineScope(Dispatchers.Default).launch {
                    UpdateController.state.collect {
                        if (it is UpdateUi.Downloading)
                            setForegroundAsync(foreground(it.version, it.bytes, it.total))
                        delay(NOTIFY_EVERY_MILLIS)
                    }
                }
        try {
            UpdateController.runDownload(applicationContext, update, halted::get)
        } finally {
            notifier?.let { runBlocking { it.cancelAndJoin() } }
        }
        // How it ended is in the controller's state; nothing is queued behind it.
        return Result.success()
    }

    companion object {
        private const val TOKEN = "job"
        private const val CHANNEL = "update"
        private const val NOTIFICATION = 21
        private const val NOTIFY_EVERY_MILLIS = 1_000L
        private const val STEPS = 1_000

        fun start(context: Context, token: String) {
            WorkManager.getInstance(context)
                .enqueueUniqueWork(
                    "update-download",
                    // Only the controller says whether a download may start, and it just did:
                    // anything still queued under this name is from a dead process.
                    ExistingWorkPolicy.REPLACE,
                    OneTimeWorkRequestBuilder<UpdateDownloadWorker>()
                        .setInputData(workDataOf(TOKEN to token))
                        .build(),
                )
        }
    }
}
