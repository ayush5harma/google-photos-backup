package com.photosbackup.data

import android.app.ForegroundServiceStartNotAllowedException
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.pm.ServiceInfo
import android.os.Build
import android.provider.OpenableColumns
import androidx.core.app.NotificationCompat
import androidx.core.net.toUri
import androidx.work.*
import com.chaquo.python.PyObject
import com.chaquo.python.Python
import com.photosbackup.domain.RunNotices
import com.photosbackup.domain.RunStop
import com.photosbackup.domain.StagingWindow
import com.photosbackup.domain.ThroughputMeter
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

open class BackupWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    private val cancellation = AtomicBoolean(false)
    protected val store = Store.get(applicationContext)
    private var generation = inputData.getString("generation") ?: ""
    private var inForeground = false
    /** The run the stop callback reaches, from another thread. */
    @Volatile private var current: AccountRun? = null
    /** How the run ended, for what comes after it. */
    protected var ended = RunStop.NONE
        private set
    protected open val title = "Backing up selected media"
    private val staging = StagingBudget()
    private val notifyLock = Any()
    private var notifiedAt = 0L
    @Volatile private var selected = emptySet<String>()
    /**
     * android_bridge.Session by account: one gpmc client and its kept connections for this run
     * (#59). One each, because a session holds one credential's client at a time.
     */
    private val bridgeSessions = HashMap<String, PyObject>()

    override fun onStopped() {
        cancellation.set(true)
        // Saved now as well as after the request returns, which the process may not live to
        // see. Only Android 12 and later say here why the work was stopped.
        if (Build.VERSION.SDK_INT >= 31 &&
            runStop(true, false, stopReason).let { it == RunStop.SYSTEM || it == RunStop.FOREGROUND_TIME }
        )
            runCatching { current?.deferInFlight() }
        super.onStopped()
    }

    private fun notification(text: String): Notification {
        val manager = applicationContext.getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel("backup", "Media backup", NotificationManager.IMPORTANCE_LOW)
        )
        return NotificationCompat.Builder(applicationContext, "backup")
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setContentTitle(title)
            .setContentText(text)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .addAction(
                0,
                "Cancel",
                WorkManager.getInstance(applicationContext).createCancelPendingIntent(id),
            )
            .build()
    }

    private fun foreground(text: String = "You can cancel at any time"): ForegroundInfo {
        val notification = notification(text)
        return if (Build.VERSION.SDK_INT >= 29)
            ForegroundInfo(14, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        else ForegroundInfo(14, notification)
    }

    /**
     * From the bridge's upload threads, once a second at most: the items' progress onto the
     * screen and "12 of 340 backed up · 3.4 MB/s" into the notification, led by the account's
     * number when there are several. Progress waits here rather than going to the screen per event: a
     * list copy per gpmc report from 8 threads.
     */
    private fun progressed(run: AccountRun, account: Account, progress: ConcurrentHashMap<String, Float>) {
        val now = monotonicMillis()
        synchronized(notifyLock) {
            if (now - notifiedAt < NOTIFY_EVERY_MILLIS) return
            notifiedAt = now
        }
        val shown = HashMap(progress)
        if (shown.isNotEmpty()) {
            store.showFor(generation) { s ->
                s.copy(items = s.items.map { row ->
                    val fraction = shown[row.id]
                    // Only a row still on its way: an answer may have landed since the snapshot.
                    if (
                        fraction == null || row.record(account.id).key.isNotBlank() ||
                            row.record(account.id).status !in listOf("Preparing", "Uploading")
                    ) row
                    else row.with(account.id) { it.copy(status = "Uploading", progress = fraction) }
                })
            }
            shown.forEach { (id, fraction) -> progress.remove(id, fraction) }
        }
        val rows = store.state.value.items.filter { it.id in selected }
        // Without a foreground service there is no notification to update.
        if (!inForeground) return
        val done = rows.count { it.record(account.id).key.isNotBlank() }
        val speed = run.meter.bytesPerSecond(now)?.let(ThroughputMeter::speed)
        val number = run.accounts.indexOfFirst { it.id == account.id } + 1
        setForegroundAsync(foreground(RunNotices.progress(number, run.accounts.size, done, rows.size, speed)))
    }

    override fun doWork(): Result {
        // Queued before a Replicate or automatic run took the accounts, and started during it.
        if (!store.beginWork()) return Result.retry()
        val failed =
            backUp(generation) {
                enterForeground()
                val renumbered =
                    runCatching { AutomaticRun(store, PhoneDevice(applicationContext)).relistIfRenumbered() }
                        .getOrDefault(false)
                val state = store.state.value
                // Work queued by an earlier build, and the instrumented tests, pass the ids as input.
                val chosen =
                    inputData.getStringArray("selection")?.toSet() ?: state.selection.toSet()
                // After a relist the ids chosen at the start name nothing: all that is pending goes.
                val selection =
                    if (renumbered) state.items.filter(state::isPending).map { it.id }.toSet() else chosen
                val plan = RunPlan.manual(state, selection)
                if (plan == null || state.generation != generation) return@backUp null
                store.updateFor(generation) {
                    it.copy(running = true, selection = selection.toList(), notice = "Preparing selected media…")
                }
                plan
            }
        return if (failed) Result.failure() else Result.success()
    }

    /** Shows the run's notification and keeps it alive past the system's ten minutes. */
    protected fun enterForeground() {
        setForegroundAsync(foreground()).get()
        inForeground = true
    }

    /**
     * The run itself, the same for a manual and an automatic backup, for a caller that has taken
     * the accounts (and releases them here, whatever [plan] does). True when something failed or
     * nothing could be done.
     */
    protected fun backUp(of: String, plan: () -> RunPlan?): Boolean {
        generation = of
        var run: AccountRun? = null
        var broke = false
        var refusedForeground = false
        var failed = true
        try {
            plan()?.let { planned ->
                selected = planned.selection
                val started =
                    planned.accountRun(
                        store, generation, bridge, cancellation,
                        stopped = { isStopped },
                        metered = applicationContext::activeNetworkMetered,
                        onProgress = { account, shown -> run?.let { progressed(it, account, shown) } },
                    )
                run = started
                current = started
                uploadAll(started)
                started.addMemberships()
                failed = started.failed
            }
        } catch (e: ExecutionException) {
            broke = true
            refusedForeground =
                Build.VERSION.SDK_INT >= 31 && e.cause is ForegroundServiceStartNotAllowedException
        } catch (e: Exception) {
            broke = true
        } finally {
            closeBridge()
            val cancelled = isStopped || cancellation.get()
            ended = runStop(isStopped, isStopped && cancelledByPerson(), stoppedFor())
            val finished = run
            runCatching { finished?.finish(cancelled) }
            runCatching { finished?.cutOff(ended) }
            if (ended == RunStop.FOREGROUND_TIME)
                runCatching { store.mark { it.copy(foregroundRefusedAt = System.currentTimeMillis()) } }
            runCatching {
                store.updateFor(generation) { s ->
                    s.copy(
                        running = false,
                        notice =
                            when {
                                refusedForeground ->
                                    "Android did not let the backup continue in the background. Start it again with the app open."
                                broke && !cancelled ->
                                    "Backup could not continue. Check device storage and reconnect if needed."
                                ended != RunStop.NONE && ended != RunStop.USER && s.items.any(s::isPending) ->
                                    "Android stopped the backup before it finished. Confirmed items are kept; the rest continues later. " +
                                        "For long uploads, keep the app open or set its battery use to Unrestricted."
                                finished != null -> finished.notice(cancelled)
                                s.items.none(s::isPending) -> "Selected media and albums are backed up."
                                else -> "Ready to back up your remaining selection."
                            },
                    )
                }
            }
            store.working(false)
        }
        return failed
    }

    /** Cancelled, or replaced and so gone. Before Android 12 there is no stop reason to read. */
    private fun cancelledByPerson() =
        runCatching {
                val info = WorkManager.getInstance(applicationContext).getWorkInfoById(id).get()
                info == null || info.state == WorkInfo.State.CANCELLED
            }
            .getOrDefault(false)

    private fun stoppedFor() =
        if (Build.VERSION.SDK_INT >= 31) stopReason else WorkInfo.STOP_REASON_UNKNOWN

    /**
     * Sends the selection in batches of up to [StagingWindow.BATCH_ITEMS] items or
     * [StagingWindow.BATCH_BYTES] bytes, several uploads at once (issue #59). While one batch
     * uploads, a single staging thread copies and hashes the next, within the staging window.
     * A batch is staged once and deleted after every account has had it.
     */
    private fun uploadAll(run: AccountRun) {
        // Touched by the staging thread only while a batch is being staged, and by this thread
        // only between a batch's Future completing and the next being submitted.
        val queue = ArrayDeque(run.uploadQueue())
        if (queue.isEmpty()) return
        val halt = AtomicBoolean(false)
        val stager = Executors.newSingleThreadExecutor()
        var next: Future<List<StagedItem>>? = stager.submit(Callable { stageBatch(run, queue, halt) })
        try {
            while (next != null) {
                val batch = next.get()
                next = null
                if (queue.isNotEmpty() && !run.stopping() && run.live)
                    next = stager.submit(Callable { stageBatch(run, queue, halt) })
                try {
                    run.send(batch)
                } finally {
                    batch.forEach(::discard)
                }
            }
        } finally {
            halt.set(true)
            next?.let { pending -> runCatching { pending.get() }.getOrNull()?.forEach(::discard) }
            stager.shutdownNow()
        }
    }

    /** One batch, closed by its count or bytes, or early when the staging window is full. */
    private fun stageBatch(
        run: AccountRun,
        queue: ArrayDeque<MediaItem>,
        halt: AtomicBoolean,
    ): List<StagedItem> {
        val batch = mutableListOf<StagedItem>()
        var bytes = 0L
        try {
            while (queue.isNotEmpty() && !StagingWindow.full(batch.size, bytes)) {
                if (halt.get() || run.stopping() || !run.live) break
                val item = queue.first()
                // Every account that lacked it has since been refused or has its bytes.
                if (run.wanting(item.id).isEmpty()) {
                    queue.removeFirst()
                    continue
                }
                if (!staging.mayStage(sizeOf(item), applicationContext.allocatableCacheBytes())) {
                    // Send what is staged; with nothing staged, wait for the batch uploading.
                    if (batch.isNotEmpty()) break
                    staging.awaitRelease()
                    continue
                }
                queue.removeFirst()
                val staged = stage(run, item, halt) ?: continue
                batch += staged
                bytes += staged.bytes
            }
        } catch (e: Throwable) {
            batch.forEach(::discard)
            throw e
        }
        return batch
    }

    private fun stage(run: AccountRun, item: MediaItem, halt: AtomicBoolean): StagedItem? {
        run.preparing(item.id)
        val temp =
            File.createTempFile(
                "upload-",
                "." + item.name.substringAfterLast('.', "bin").filter { it.isLetterOrDigit() }.take(10),
                applicationContext.cacheDir,
            )
        try {
            val digest = MessageDigest.getInstance("SHA-256")
            var bytes = 0L
            applicationContext.contentResolver.openInputStream(item.uri.toUri()).use { input ->
                requireNotNull(input) { "Selection is no longer accessible" }
                temp.outputStream().use { output ->
                    val buffer = ByteArray(1024 * 1024)
                    while (true) {
                        if (halt.get() || run.stopping()) throw InterruptedException()
                        val count = input.read(buffer)
                        if (count < 0) break
                        output.write(buffer, 0, count)
                        digest.update(buffer, 0, count)
                        bytes += count
                    }
                }
            }
            val sha256 = digest.digest().joinToString("") { "%02x".format(it) }
            store.updateFor(generation) { state ->
                state.copy(items = state.items.map { row ->
                    if (row.id == item.id) row.copy(sha256 = sha256) else row
                })
            }
            // Counted once nothing can fail: the catch deletes the file without a release.
            staging.add(bytes)
            return StagedItem(item, temp, bytes, sha256)
        } catch (e: Exception) {
            temp.delete()
            run.unstaged(
                item.id,
                if (isStopped || cancellation.get()) "Cancelled"
                else "Could not upload. Check connection and sign-in.",
            )
            return null
        }
    }

    /** A file that would not delete is removed at the next process start (BackupApplication). */
    private fun discard(staged: StagedItem) {
        staged.file.delete()
        staging.release(staged.bytes)
    }

    private fun sizeOf(item: MediaItem): Long? =
        runCatching {
                applicationContext.contentResolver
                    .query(item.uri.toUri(), arrayOf(OpenableColumns.SIZE), null, null, null)
                    ?.use { if (it.moveToFirst() && !it.isNull(0)) it.getLong(0) else null }
            }
            .getOrNull()

    private val bridge =
        object : RunBridge {
            override fun upload(
                account: String,
                payload: String,
                listener: EventListener,
                cancellation: AtomicBoolean,
            ) = this@BackupWorker.upload(account, payload, listener, cancellation)

            override fun addToAlbum(
                account: String,
                payload: String,
                listener: AlbumListener,
                cancellation: AtomicBoolean,
            ) = this@BackupWorker.addToAlbum(account, payload, listener, cancellation)
        }

    private fun session(account: String): PyObject =
        bridgeSessions.getOrPut(account) {
            Python.getInstance().getModule("android_bridge").callAttr("session")
        }

    /** Ends the run's gpmc clients and closes their kept connections. */
    private fun closeBridge() {
        bridgeSessions.values.forEach { session ->
            runCatching { session.callAttr("close") }
            session.close()
        }
        bridgeSessions.clear()
    }

    protected open fun upload(
        account: String,
        payload: String,
        listener: EventListener,
        cancellation: AtomicBoolean,
    ) {
        session(account).callAttr("run", payload, listener, cancellation)
    }

    protected open fun addToAlbum(
        account: String,
        payload: String,
        listener: AlbumListener,
        cancellation: AtomicBoolean,
    ) {
        session(account).callAttr("run", payload, listener, cancellation)
    }

    companion object {
        private const val NOTIFY_EVERY_MILLIS = 1_000L

        fun start(context: Context) {
            val store = Store.get(context)
            val current = store.beginRun() ?: return
            try {
                WorkManager.getInstance(context)
                    .enqueueUniqueWork(
                        "backup",
                        ExistingWorkPolicy.KEEP,
                        OneTimeWorkRequestBuilder<BackupWorker>()
                            .setInputData(workDataOf("generation" to current.generation))
                            .setConstraints(
                                Constraints.Builder()
                                    .setRequiredNetworkType(NetworkType.CONNECTED)
                                    .build()
                            )
                            .build(),
                    )
            } catch (error: Exception) {
                store.updateFor(current.generation) {
                    it.copy(
                        running = false,
                        notice = "Could not schedule backup. Please try again.",
                    )
                }
            }
        }

        fun cancel(context: Context) {
            AutomaticSchedule.cancelRuns(context)
            Store.get(context).update {
                it.copy(
                    running = false,
                    notice = "Cancellation requested. In-flight requests may finish.",
                )
            }
        }
    }
}

/** Bytes staged in the app's cache and not yet uploaded and deleted, across both threads. */
private class StagingBudget {
    private val lock = ReentrantLock()
    private val released = lock.newCondition()
    private var staged = 0L

    /** With nothing staged an item always may: the batch uploading goes whatever its size. */
    fun mayStage(next: Long?, freeSpace: Long?): Boolean =
        lock.withLock { staged == 0L || StagingWindow.mayStage(staged, next, freeSpace) }

    fun add(bytes: Long) = lock.withLock { staged += bytes }

    fun release(bytes: Long) =
        lock.withLock {
            staged -= bytes
            released.signalAll()
        }

    /** Bounded, so a stop is noticed even if no release comes. */
    fun awaitRelease() {
        lock.withLock { released.await(500, TimeUnit.MILLISECONDS) }
    }
}
