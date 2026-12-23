package com.photosbackup.data

import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.pm.ServiceInfo
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.work.*
import com.chaquo.python.Python
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking

/** The controller of this process, and with it any reviewed plan. */
object Replicate {
    @Volatile private var instance: ReplicateController? = null

    fun controller(context: Context): ReplicateController =
        instance
            ?: synchronized(this) {
                instance ?: open(context.applicationContext).also { instance = it }
            }

    private fun open(context: Context) =
        ReplicateController(
            Store.get(context),
            ReplicateStore(context.noBackupFilesDir, context.cacheDir),
            PythonReplicateBridge(),
            metered = context::activeNetworkMetered,
            freeSpace = context::allocatableCacheBytes,
        )
}

/** What android_bridge calls with each event, from its own threads. */
private class ReplicateListener(private val onEvent: (String) -> Unit) {
    @Suppress("unused")
    fun event(raw: String) = onEvent(raw)
}

private class PythonReplicateBridge : ReplicateBridge {
    override fun run(request: String, cancellation: AtomicBoolean, onEvent: (String) -> Unit): Int =
        Python.getInstance()
            .getModule("android_bridge")
            .callAttr("replicate", request, ReplicateListener(onEvent), cancellation)
            .toInt()
}

/**
 * Keeps one preview or apply alive with the screen off, as BackupWorker does for a backup. Its
 * input is only the job's token: what to do, the credentials and the plan are in the process.
 * A rerun after the process died finds no such job and does nothing.
 *
 * No network constraint: WorkManager would stop a run whose connection changed, and a stopped
 * run cannot resume. Without a connection the bridge reports it and the run ends.
 */
class ReplicateWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    private val token = inputData.getString(TOKEN).orEmpty()

    override fun onStopped() {
        Replicate.controller(applicationContext).stop(token)
        super.onStopped()
    }

    private fun foreground(text: String): ForegroundInfo {
        val manager = applicationContext.getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL, "Replicate", NotificationManager.IMPORTANCE_LOW)
        )
        val notification =
            NotificationCompat.Builder(applicationContext, CHANNEL)
                .setSmallIcon(android.R.drawable.stat_sys_upload)
                .setContentTitle("Replicating between your accounts")
                .setContentText(text)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .addAction(0, "Stop", WorkManager.getInstance(applicationContext).createCancelPendingIntent(id))
                .build()
        return if (Build.VERSION.SDK_INT >= 29)
            ForegroundInfo(NOTIFICATION, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        else ForegroundInfo(NOTIFICATION, notification)
    }

    override fun doWork(): Result {
        val controller = Replicate.controller(applicationContext)
        try {
            setForegroundAsync(foreground("Starting")).get()
        } catch (e: Exception) {
            controller.abandon(token)
            return Result.failure()
        }
        val notifier =
            CoroutineScope(Dispatchers.Default).launch {
                controller.screen.collect {
                    setForegroundAsync(foreground(it.notificationText()))
                    delay(NOTIFY_EVERY_MILLIS)
                }
            }
        return try {
            if (controller.run(token)) Result.success() else Result.failure()
        } finally {
            runBlocking { notifier.cancelAndJoin() }
        }
    }

    companion object {
        private const val WORK = "replicate"
        private const val TOKEN = "job"
        private const val CHANNEL = "replicate"
        private const val NOTIFICATION = 15
        private const val NOTIFY_EVERY_MILLIS = 1_000L

        fun preview(context: Context) {
            Replicate.controller(context).beginPreview()?.let { enqueue(context, it) }
        }

        fun apply(context: Context) {
            Replicate.controller(context).beginApply()?.let { enqueue(context, it) }
        }

        private fun enqueue(context: Context, token: String) {
            try {
                WorkManager.getInstance(context)
                    .enqueueUniqueWork(
                        WORK,
                        // Only the controller says whether a run may start, and it just did:
                        // anything still queued under this name is from a dead process.
                        ExistingWorkPolicy.REPLACE,
                        OneTimeWorkRequestBuilder<ReplicateWorker>()
                            .setInputData(workDataOf(TOKEN to token))
                            .build(),
                    )
            } catch (e: Exception) {
                Replicate.controller(context).abandon(token)
            }
        }
    }
}
