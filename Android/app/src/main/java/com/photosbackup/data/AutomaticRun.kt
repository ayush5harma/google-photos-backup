package com.photosbackup.data

import androidx.work.WorkInfo
import com.photosbackup.domain.AppActivity
import com.photosbackup.domain.AutomaticPolicy
import com.photosbackup.domain.DeviceConditions
import com.photosbackup.domain.Notice
import com.photosbackup.domain.RunNotices
import com.photosbackup.domain.RunReport
import com.photosbackup.domain.RunStop
import java.time.ZoneId
import java.util.concurrent.atomic.AtomicBoolean

/** The phone as an automatic run sees it. */
interface AutomaticDevice {
    fun conditions(): DeviceConditions

    /** An update is downloading or installing. */
    fun updating(): Boolean

    /** What the folder holds now; null when Android gives no access to photos and videos. */
    fun media(folder: WatchedFolder): List<DeviceMedia>?

    /** [DeviceLibrary.version]. */
    fun mediaVersion(): String
}

/** [stopped] and [cancelled] are the worker's own; [reason] is WorkManager's stop reason. */
fun runStop(stopped: Boolean, cancelled: Boolean, reason: Int): RunStop =
    when {
        cancelled -> RunStop.USER
        !stopped -> RunStop.NONE
        reason == WorkInfo.STOP_REASON_CANCELLED_BY_APP -> RunStop.USER
        reason == WorkInfo.STOP_REASON_FOREGROUND_SERVICE_TIMEOUT -> RunStop.FOREGROUND_TIME
        reason in
            WorkInfo.STOP_REASON_CONSTRAINT_BATTERY_NOT_LOW..WorkInfo.STOP_REASON_CONSTRAINT_STORAGE_NOT_LOW ->
            RunStop.CONDITIONS
        else -> RunStop.SYSTEM
    }

/**
 * What a worker does as Android stops it: the request may still be out, and the process may end
 * before it returns. Before Android 12 there is no [reason] to tell a person's stop from the
 * system's, and the worker does not call this.
 */
fun onRunStopped(run: AccountRun?, cancellation: AtomicBoolean, reason: Int) {
    cancellation.set(true)
    val why = runStop(stopped = true, cancelled = false, reason)
    if (why == RunStop.SYSTEM || why == RunStop.FOREGROUND_TIME) run?.deferInFlight()
}

/**
 * What surrounds one automatic run: whether it may start, what it takes, and what it leaves
 * behind. The upload itself is BackupWorker's, the same for a manual backup.
 */
class AutomaticRun(
    private val store: Store,
    private val device: AutomaticDevice,
    private val clock: () -> Long = System::currentTimeMillis,
    private val zone: () -> ZoneId = { ZoneId.systemDefault() },
) {
    sealed interface Start {
        /** The accounts are taken: [state] holds the frozen selection. */
        data class Go(val state: BackupState, val accounts: List<Account>) : Start {
            val plan get() = RunPlan(state.selection.toSet(), accounts, automatic = true)
        }

        /** Nothing was begun. [retry] asks WorkManager to back off and try again. */
        data class Skip(val retry: Boolean) : Start
    }

    data class Finish(val notices: List<Notice>, val retry: Boolean)

    fun start(attempt: Int, stopped: () -> Boolean = { false }): Start {
        val before = store.state.value
        // Before anything is looked at: a wake before the schedule's time does nothing.
        val marks = before.marks
        if (before.automatic.enabled &&
            !before.automatic.schedule.isDue(clock(), marks.lastStartedAt, marks.dueAt, zone())
        ) return Start.Skip(false)
        val gate =
            AutomaticPolicy.gate(
                before.automatic,
                AppActivity(
                    backingUp = before.running,
                    working = before.working,
                    signingIn = before.connecting,
                    replicating = before.replicating,
                    updating = device.updating(),
                ),
                device.conditions(),
                before.marks.interruptedAt,
                clock(),
            )
        when (gate) {
            AutomaticPolicy.Gate.Open -> Unit
            AutomaticPolicy.Gate.Busy,
            is AutomaticPolicy.Gate.Waiting -> return Start.Skip(AutomaticPolicy.retryBusy(attempt))
            AutomaticPolicy.Gate.Off,
            AutomaticPolicy.Gate.CutOffRecently -> return Start.Skip(false)
        }
        if (before.automaticAccounts.isEmpty()) return Start.Skip(false)
        look()
        // Replaced or cancelled while it was looking: what is owed belongs to the run after it.
        if (stopped()) return Start.Skip(false)
        val accounts = store.state.value.automaticAccounts
        val waiting = store.state.value.items.any { item -> accounts.any { item.actionable(it.id) } }
        if (!waiting) {
            // Looking and finding nothing was this time's run. Through the day no time waits
            // on it, and the mark would rewrite the queue at every check.
            if (store.state.value.automatic.schedule.timed) {
                val now = clock()
                val next = store.state.value.automatic.schedule.after(now, zone())
                mark { it.copy(lastStartedAt = now, dueAt = next) }
            }
            return Start.Skip(false)
        }
        val begun =
            store.beginAutomaticRun(accounts.map { it.id })
                ?: return Start.Skip(AutomaticPolicy.retryBusy(attempt))
        // The accounts are taken from here: nothing may throw before the run releases them.
        val now = clock()
        val next = store.state.value.automatic.schedule.after(now, zone())
        mark { it.copy(interruptedAt = now, lastStartedAt = now, dueAt = next) }
        return Start.Go(begun, accounts)
    }

    /**
     * A backup reads its rows by their uris: rows waiting since MediaStore numbered its files
     * anew are listed first. True when there were any, and ids chosen before may name nothing.
     */
    fun relist(): Boolean {
        noteVersion()
        val state = store.state.value
        val waiting = waiting(state)
        list(state, waiting)
        return waiting.isNotEmpty()
    }

    /** Lists what is new in the watched folders, and any other that has rows waiting. */
    private fun look() {
        noteVersion()
        val state = store.state.value
        list(state, state.folders + waiting(state).filter { w -> state.folders.none { it.id == w.id } })
    }

    /** Saved before any folder is read, so that rows of one that cannot be are not read either. */
    private fun noteVersion() {
        val state = store.state.value
        val version = device.mediaVersion()
        if (version.isNotEmpty() && version != state.mediaVersion)
            store.updateFor(state.generation) { it.withMediaVersion(version) }
    }

    /** The folders with rows that cannot be read until they are listed. */
    private fun waiting(state: BackupState) =
        state.items
            .filter { it.was.isNotEmpty() }
            .map { WatchedFolder(it.folderId, it.albumName) }
            .distinctBy { it.id }

    /** A folder that cannot be read keeps its list; one no longer watched gets nothing new. */
    private fun list(state: BackupState, folders: List<WatchedFolder>) {
        val version = device.mediaVersion()
        for (folder in folders) {
            val media = runCatching { device.media(folder) }.getOrNull() ?: continue
            store.replaceFolderFor(
                state.generation,
                DeviceFolder(folder.id, folder.name, media.size),
                media,
                byPerson = false,
                version = version,
                knownOnly = state.folders.none { it.id == folder.id },
            )
        }
    }

    /** A mark that cannot be written loses a pause or a throttle, not the run. */
    private fun mark(change: (AutomaticMarks) -> AutomaticMarks) {
        runCatching { store.mark(change) }
    }

    /**
     * Called once the worker has let go of the accounts. With [noForeground], Android having
     * refused the foreground service, the run is asked for again whatever the attempt.
     */
    fun finish(begun: Start.Go, failed: Boolean, stop: RunStop, attempt: Int, noForeground: Boolean = false): Finish {
        val now = clock()
        mark {
            when (stop) {
                RunStop.SYSTEM -> it.copy(interruptedAt = now)
                RunStop.FOREGROUND_TIME -> it.copy(interruptedAt = now, foregroundRefusedAt = now)
                else -> it.copy(interruptedAt = 0)
            }
        }
        val after = store.state.value
        val accounts = begun.accounts.map { it.id }
        val selection = begun.state.selection.toSet()
        val earlier = begun.state.items.associateBy { it.id }
        val selected = after.items.filter { it.id in selection }
        // A run that wrote nothing has backed nothing up, whatever its rows say.
        val uploaded =
            if (after.backupRuns == begun.state.backupRuns) 0
            else selected.count { item ->
                accounts.any {
                    val record = item.record(it)
                    record.status == "Backed up" && earlier[item.id]?.record(it)?.key.isNullOrBlank()
                }
            }
        val failures =
            selected.count { item ->
                accounts.any {
                    val record = item.record(it)
                    record.key.isBlank() &&
                        (record.status.startsWith("Upload failed") || record.status.startsWith("Could not upload"))
                }
            }
        val refused = accounts.any { after.account(it)?.signInNeeded == true }
        // Once per folder: later photos of one already waiting are not news.
        val review =
            selected.any { item ->
                accounts.any { account ->
                    item.record(account).albumNeedsReview &&
                        begun.state.items.none { it.folderId == item.folderId && it.record(account).albumNeedsReview }
                }
            }
        val held =
            selected.any { item ->
                accounts.any {
                    item.record(it).albumHold == ItemRecord.HELD &&
                        earlier[item.id]?.record(it)?.albumHold != ItemRecord.HELD
                }
            }
        val left = after.automaticAccounts.filter { it.id in accounts }
        val retry =
            failed && stop == RunStop.NONE && AutomaticPolicy.retryFailure(attempt) &&
                selected.any { item -> left.any { item.actionable(it.id) } }
        // The same run goes again, though its start moved the time on: due from now. Not a run
        // Android cut off, whose remainder waits for the next time.
        val again = retry || noForeground
        // Before Android 12 a stop for a condition reads as the system's, so they are asked.
        val stoppedForConditions =
            stop == RunStop.CONDITIONS ||
                stop == RunStop.SYSTEM && AutomaticPolicy.blocking(after.automatic, device.conditions()) != null
        if (after.automatic.enabled && after.automatic.schedule.timed && (again || stoppedForConditions))
            mark { it.copy(dueAt = now) }
        val finished = after.items.none { item -> after.included.any { item.needsWork(it.id) } }
        val waits = !finished && after.items.none { item -> after.automaticAccounts.any { item.actionable(it.id) } }

        val notices = mutableListOf<Notice>()
        // Someone who stopped the run is watching it; failures still being retried are not news.
        val result =
            RunNotices.result(RunReport(uploaded, failures, finished, waits, after.shortfall(after.included)))
        if (result != null && stop != RunStop.USER) {
            if (uploaded > 0) notices += result
            else if (!retry && RunNotices.mayRepeat(after.marks.failureNotifiedAt, now)) {
                notices += result
                mark { it.copy(failureNotifiedAt = now) }
            }
        }
        if (refused) notices += RunNotices.SIGN_IN
        val cut = stop == RunStop.SYSTEM || stop == RunStop.FOREGROUND_TIME
        val unsent = selected.any { item -> accounts.any(item::needsUpload) }
        if (cut && unsent && after.marks.cutOffNotifiedAt == 0L) {
            notices += RunNotices.CUT_OFF
            mark { it.copy(cutOffNotifiedAt = now) }
        } else if (!cut && !unsent) mark { it.copy(cutOffNotifiedAt = 0) }
        if (review) notices += RunNotices.ALBUM_REVIEW
        if (held) notices += RunNotices.ALBUM_HELD
        return Finish(notices, again)
    }
}
