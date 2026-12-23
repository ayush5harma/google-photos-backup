package com.photosbackup.data

import com.photosbackup.domain.PlanFile
import com.photosbackup.domain.PlanSummary
import com.photosbackup.domain.ReplicateCharge
import com.photosbackup.domain.ReplicateEligibility
import com.photosbackup.domain.ReplicateEvent
import com.photosbackup.domain.ReplicatePhase
import com.photosbackup.domain.ReplicateRateMeter
import com.photosbackup.domain.ReplicateRequest
import com.photosbackup.domain.ReplicateRules
import com.photosbackup.domain.ReplicateRunState
import com.photosbackup.domain.ReplicateTotals
import com.photosbackup.domain.SnapshotReport
import com.photosbackup.domain.TargetPlan
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update

/** One bridge request at a time; the controller's only door to the uploader. */
fun interface ReplicateBridge {
    /**
     * Blocks until the request has ended and nothing of it still runs, and returns the
     * bridge's exit status. [onEvent] may be called from several threads.
     */
    fun run(request: String, cancellation: AtomicBoolean, onEvent: (String) -> Unit): Int
}

data class FailedCopy(val name: String, val message: String)

data class FailedAlbum(val title: String, val message: String)

data class TargetResult(
    val totals: ReplicateTotals = ReplicateTotals(),
    /** What a fresh read and plan still find to do. */
    val left: PlanSummary? = null,
    /** What the target charges for the items this run copied; null if unread. */
    val charge: ReplicateCharge? = null,
    val failures: List<FailedCopy> = emptyList(),
    val failedAlbums: List<FailedAlbum> = emptyList(),
    val removalsConfirmed: Boolean = false,
    /** Confirmed, but the plan made after a rate limit listed something unseen. */
    val confirmationLapsed: Boolean = false,
    val titleFillsConfirmed: Boolean = false,
    val titleFillsLapsed: Boolean = false,
    /** A try ended without `replicate_done`, so some counts may be short. */
    val countsAreLowerBound: Boolean = false,
    /**
     * Only `replicate_done` counts trashed items and changed flags: a try that
     * ended without it may have done either, unheard.
     */
    val trashUnknown: Boolean = false,
    val flagsUnknown: Boolean = false,
)

data class RateHold(val seconds: Long, val retry: Int, val of: Int, val threads: Int)

data class ReadProgress(
    val planning: Boolean,
    val account: String,
    val isReference: Boolean,
    val index: Int,
    val count: Int,
    val pages: Int = 0,
    val items: Int = 0,
    val hold: RateHold? = null,
)

data class ApplyProgress(
    val account: String,
    val index: Int,
    val count: Int,
    val phase: String = "copy",
    val done: Long = 0,
    val total: Long = 0,
    val bytesDown: Long = 0,
    val bytesUp: Long = 0,
    val rateDown: Double? = null,
    val rateUp: Double? = null,
    val threads: Int = 0,
    val hold: RateHold? = null,
    val verifying: Boolean = false,
)

/** What the Replicate screen draws. Lives in memory only; no credential is ever in it. */
data class ReplicateScreen(
    val run: ReplicateRunState = ReplicateRunState(),
    val plans: Map<String, TargetPlan> = emptyMap(),
    val results: Map<String, TargetResult> = emptyMap(),
    val reads: Map<String, SnapshotReport> = emptyMap(),
    val reading: ReadProgress? = null,
    val applying: ApplyProgress? = null,
    val notice: String? = null,
)

/** The bridge's name for a step of an apply, as the screen says it. */
fun replicatePhaseLabel(phase: String) =
    when (phase) {
        "copy" -> "Copying photos"
        "albums" -> "Albums"
        "archive" -> "Archive"
        "favourite" -> "Favourites"
        "removals" -> "Moving to the trash"
        else -> "Working"
    }

/** The notification's line: steps and counts, never an address, a title or a file name. */
fun ReplicateScreen.notificationText(): String {
    val read = reading
    val apply = applying
    return when {
        read?.hold != null || apply?.hold != null -> "Google asked the app to slow down; waiting"
        read != null && read.planning -> "Planning · account ${read.index} of ${read.count}"
        read != null -> "Reading account ${read.index} of ${read.count} · ${read.items} items"
        apply != null && apply.verifying -> "Checking account ${apply.index} of ${apply.count}"
        apply != null && apply.total > 0 -> "${replicatePhaseLabel(apply.phase)} · ${apply.done} of ${apply.total}"
        apply != null -> replicatePhaseLabel(apply.phase)
        else -> "Starting"
    }
}

/**
 * Replicate (docs/REPLICATE.md) on Android, ported from the Mac's ReplicateController. A preview
 * or an apply is begun by the screen, which takes the accounts and returns a token, and run by
 * the worker that holds that token.
 *
 * The plan the owner reviewed exists only here and in the files beside it. A process that dies
 * loses this object, so the token names nothing afterwards and no unreviewed plan can apply.
 */
class ReplicateController(
    private val store: Store,
    private val files: ReplicateStore,
    private val bridge: ReplicateBridge,
    private val metered: () -> Boolean,
    private val freeSpace: () -> Long?,
    private val clock: () -> Long = ::monotonicMillis,
    private val pause: (Long) -> Unit = Thread::sleep,
) {
    private class Party(val id: String, val auth: String)

    private class Job(
        val token: String,
        val apply: Boolean,
        val reference: Party,
        val targets: List<Party>,
        /** Settled when the run is begun: later taps cannot reach a run under way. */
        val confirmRemovals: Set<String> = emptySet(),
        val confirmTitleFills: Set<String> = emptySet(),
        val threads: Int = 1,
    ) {
        val cancellation = AtomicBoolean(false)
        var claimed = false
    }

    private enum class Kind { OK, STOPPED, RATE_LIMITED, FAILED }

    /** [untouched]: the request was never sent, or refused before it changed anything. */
    private class Outcome(val kind: Kind, val message: String? = null, val untouched: Boolean = false)

    /** Ends a run: the message for the screen, null when the owner stopped it. */
    private class Ended(val notice: String?) : Exception()

    private val _screen = MutableStateFlow(ReplicateScreen())
    val screen: StateFlow<ReplicateScreen> = _screen

    private var job: Job? = null
    /**
     * The account generation and backup count the plan on screen was made for. A backup uploads
     * and makes albums, so applying a plan read before one could make an album a second time.
     */
    private var plannedFor: Pair<String, Int>? = null
    private val events = Any()

    private fun show(change: (ReplicateScreen) -> ReplicateScreen) = _screen.update(change)

    // Choosing

    /**
     * Who would take part now. A credential that cannot be read leaves its account out, so this
     * reads the vault: callers on the main thread keep the result while the accounts are unchanged.
     */
    fun eligibility(state: BackupState = store.state.value): ReplicateEligibility.Result =
        ReplicateEligibility.evaluate(
            state.accounts.map { ReplicateEligibility.Candidate(it.id, it.included) },
            state.accounts.map { it.id }.filter { credential(state.generation, it) != null }.toSet(),
            state.replicateReference,
            state.replicateOff,
        )

    private fun credential(generation: String, account: String) =
        runCatching { store.auth(generation, account) }.getOrNull()

    @Synchronized
    fun chooseReference(account: String) {
        val state = store.state.value
        if (job != null || state.account(account) == null || eligibility(state).reference == account) return
        if (saved { store.replicateFrom(account) }) discardPlan()
    }

    @Synchronized
    fun setTarget(account: String, on: Boolean) {
        if (job != null) return
        saved { store.replicateTo(account, on) }
    }

    /** The store rethrows a write it could not make, which in a tap's handler ends the app. */
    private fun saved(write: () -> Unit): Boolean {
        val failed = runCatching(write).isFailure
        if (failed) show { it.copy(notice = CHOICE_NOT_SAVED_NOTICE) }
        return !failed
    }

    fun confirmRemovals(target: String) =
        show {
            if (it.plans[target]?.removalsUnlisted != false) it else it.copy(run = it.run.confirmRemovals(target))
        }

    fun withdrawRemovals(target: String) = show { it.copy(run = it.run.withdrawRemovals(target)) }

    fun confirmTitleFills(target: String) =
        show {
            if (it.plans[target]?.albumsUnlisted != false) it else it.copy(run = it.run.confirmTitleFills(target))
        }

    fun withdrawTitleFills(target: String) = show { it.copy(run = it.run.withdrawTitleFills(target)) }

    /** A plan made before an account change describes accounts that are no longer these. */
    @Synchronized
    fun dropStale() {
        if (job != null) return
        val reason = staleness(store.state.value) ?: return
        discardPlan()
        show { it.copy(notice = reason) }
    }

    /** Why the plan made for [plannedFor] no longer holds; null when it does or there is none. */
    private fun staleness(state: BackupState): String? {
        val (generation, backups) = plannedFor ?: return null
        return when {
            generation != state.generation -> ACCOUNTS_CHANGED_NOTICE
            backups != state.backupRuns -> BACKUP_RAN_NOTICE
            else -> null
        }
    }

    private fun discardPlan() {
        plannedFor = null
        show { ReplicateScreen() }
        files.finishRun()
    }

    // Beginning

    /** Takes the accounts for a preview; null, with the reason on screen, when it cannot start. */
    @Synchronized
    fun beginPreview(): String? {
        if (job != null) return null
        return taking {
            val state = store.state.value
            val eligibility = eligibility(state)
            eligibility.blocked?.let { return@taking refuse(it.text) }
            val reference = party(state, eligibility.reference!!) ?: return@taking refuse(SIGN_IN_AGAIN)
            val targets = eligibility.targets.mapNotNull { party(state, it) }
            if (targets.isEmpty()) return@taking refuse(ReplicateEligibility.Blocked.NO_TARGET.text)
            val next = Job(UUID.randomUUID().toString(), apply = false, reference, targets)
            job = next
            plannedFor = state.generation to state.backupRuns
            show { ReplicateScreen(run = ReplicateRunState().beginReading()!!) }
            next.token
        }
    }

    /**
     * The accounts first, then what [begin] reads of them, so none can change in between. They
     * are given back when [begin] makes no job.
     */
    private fun taking(begin: () -> String?): String? {
        if (!store.beginReplicate()) return refuse(BUSY_NOTICE)
        var token: String? = null
        try {
            token = begin()
            return token
        } finally {
            if (token == null) store.endReplicate()
        }
    }

    /** Takes the accounts to apply the plan on screen, with what has been confirmed. */
    @Synchronized
    fun beginApply(): String? {
        if (job != null || _screen.value.run.phase != ReplicatePhase.PLANNED) return null
        return taking { applyJob() }
    }

    private fun applyJob(): String? {
        val screen = _screen.value
        val state = store.state.value
        // With no record of what the plan was made for, it is not applied.
        val stale = if (plannedFor == null) ACCOUNTS_CHANGED_NOTICE else staleness(state)
        if (stale != null) {
            discardPlan()
            return refuse(stale)
        }
        val eligibility = eligibility(state)
        val reference = eligibility.reference?.let { party(state, it) } ?: return refuse(SIGN_IN_AGAIN)
        val targets =
            eligibility.targets.filter { screen.plans[it]?.hasWork == true }.mapNotNull { party(state, it) }
        if (targets.isEmpty()) return null
        val ids = targets.map { it.id }
        val next =
            Job(
                UUID.randomUUID().toString(),
                apply = true,
                reference,
                targets,
                confirmRemovals = ids.filter(screen.run::confirmsRemovals).toSet(),
                confirmTitleFills = ids.filter(screen.run::confirmsTitleFills).toSet(),
                threads = ReplicateRules.threads(state.parallelUploads, metered()),
            )
        job = next
        show { it.copy(run = it.run.beginApplying()!!, results = emptyMap(), notice = null) }
        return next.token
    }

    private fun party(state: BackupState, account: String) =
        credential(state.generation, account)?.let { Party(account, it) }

    private fun refuse(text: String): String? {
        show { it.copy(notice = text) }
        return null
    }

    // Running

    /** Runs the job [token] names, once; false when there is none. */
    fun run(token: String): Boolean {
        val mine =
            synchronized(this) {
                job?.takeIf { it.token == token && !it.claimed }?.also { it.claimed = true }
            } ?: return false
        try {
            if (mine.apply) apply(mine) else preview(mine)
        } catch (ended: Ended) {
            end(ended.notice)
        } catch (e: Throwable) {
            // Never the error's own text: it may quote a request, and so a credential.
            end(FAILED_NOTICE)
        } finally {
            release(mine)
        }
        return true
    }

    /**
     * Ends what is running or waiting to run. A request in flight ends at its next report.
     * [token] limits it to that job: a worker being cancelled must not end a later run.
     */
    @Synchronized
    fun stop(token: String? = null) {
        val current = job?.takeIf { token == null || it.token == token } ?: return
        current.cancellation.set(true)
        if (!current.claimed) {
            end(null)
            release(current)
        }
    }

    /** The work could not be scheduled: nothing will run this job. */
    @Synchronized
    fun abandon(token: String) {
        val current = job?.takeIf { it.token == token && !it.claimed } ?: return
        end("Replicate could not be scheduled. Please try again.")
        release(current)
    }

    @Synchronized
    private fun release(done: Job) {
        if (job !== done) return
        job = null
        store.endReplicate()
    }

    /** A run that began copying leaves its ledger; nothing else of it stays. */
    private fun end(notice: String?) {
        plannedFor = null
        runCatching { files.finishRun() }
        show {
            it.copy(
                run = it.run.fail(stopped = notice == null),
                reading = null,
                applying = null,
                notice = notice ?: STOPPED_NOTICE,
            )
        }
    }

    private fun checkStop(job: Job) {
        if (job.cancellation.get()) throw Ended(null)
    }

    private fun preview(job: Job) {
        files.finishRun()
        files.prepare()
        val parties = listOf(job.reference) + job.targets
        parties.forEachIndexed { index, party ->
            checkStop(job)
            show { it.copy(reading = ReadProgress(false, party.id, index == 0, index + 1, parties.size)) }
            val report = read(job, party)
            show { it.copy(reads = it.reads + (party.id to report)) }
        }
        job.targets.forEachIndexed { index, party ->
            checkStop(job)
            show { it.copy(reading = ReadProgress(true, party.id, false, index + 1, job.targets.size)) }
            val plan = plan(job, party)
            checkStop(job)
            show { it.copy(plans = it.plans + (party.id to plan)) }
        }
        show {
            it.copy(
                run =
                    it.run.planned(
                        it.plans.mapValues { (_, plan) -> plan.removalCount },
                        it.plans.mapValues { (_, plan) -> plan.titleMatchedIds },
                    ),
                reading = null,
            )
        }
    }

    private fun apply(job: Job) {
        val copied = mutableMapOf<String, Set<String>>()
        job.targets.forEachIndexed { index, party ->
            checkStop(job)
            copied[party.id] = applyTo(job, party, index)
        }
        // Read each target again and plan once more: what is left, and the storage the copied
        // items are charged.
        show { it.copy(run = it.run.beginVerifying()) }
        job.targets.forEachIndexed { index, party ->
            checkStop(job)
            show { it.copy(applying = ApplyProgress(party.id, index + 1, job.targets.size, verifying = true)) }
            read(job, party)
            val again = plan(job, party)
            val charge =
                try {
                    ReplicateCharge.of(files.snapshot(party.id).readText(), copied[party.id].orEmpty())
                } catch (e: Throwable) {
                    // A large library's snapshot may not fit in memory: unread, not zero.
                    null
                }
            checkStop(job)
            showResult(party.id) { it.copy(left = again.summary, charge = charge) }
        }
        plannedFor = null
        files.finishRun()
        show { it.copy(run = it.run.finish(), applying = null) }
    }

    private fun showResult(target: String, change: (TargetResult) -> TargetResult) =
        show { it.copy(results = it.results + (target to change(it.results[target] ?: TargetResult()))) }

    /** One target's copies, albums, flags and removals; returns the keys it uploaded. */
    private fun applyTo(job: Job, party: Party, index: Int): Set<String> {
        var plan = _screen.value.plans.getValue(party.id)
        var confirm = party.id in job.confirmRemovals
        // What the owner saw and confirmed, by content key; a new plan may only trash a subset.
        val confirmedTrash = plan.removals.trash.map { it.dedup }.toSet()
        var lapsed = false
        var allowTitleFills = party.id in job.confirmTitleFills
        var titleLapsed = false
        var width = job.threads
        var retries = 0
        val uploaded = mutableSetOf<String>()
        // What the tries that ended in a hold did, so a retry adds instead of replacing.
        var carried = ReplicateTotals()
        var lowerBound = false
        var trashUnknown = false
        var flagsUnknown = false
        var result = TargetResult()
        var attempt = ReplicateTotals()
        var done: ReplicateTotals? = null

        fun record(rest: ReplicateTotals) =
            showResult(party.id) {
                result.copy(
                    totals = carried + rest,
                    countsAreLowerBound = lowerBound,
                    trashUnknown = trashUnknown,
                    flagsUnknown = flagsUnknown,
                )
            }

        val meter = ReplicateRateMeter()
        show { it.copy(applying = ApplyProgress(party.id, index + 1, job.targets.size, threads = width)) }
        while (true) {
            // Failures belong to the try that reported them: the next plan lists them again.
            result =
                TargetResult(
                    removalsConfirmed = confirm,
                    confirmationLapsed = lapsed,
                    titleFillsConfirmed = allowTitleFills,
                    titleFillsLapsed = titleLapsed,
                )
            attempt = ReplicateTotals()
            done = null
            val free = freeSpace()
            if (plan.summary.copy > 0 && (!ReplicateRules.fits(plan.largestCopy, free) || ReplicateRules.tempBytes(free) == null))
                throw Ended("Not enough free storage on this device to copy the originals. Free some space, then preview again.")
            val request =
                ReplicateRequest.apply(
                    auth = party.auth,
                    sourceAuth = job.reference.auth,
                    plan = files.plan(party.id).path,
                    source = files.snapshot(job.reference.id).path,
                    target = files.snapshot(party.id).path,
                    ledger = files.ledger(job.reference.id, party.id).path,
                    workDir = files.workDirectory.path,
                    threads = width,
                    confirmRemovals = confirm,
                    allowTitleFills = allowTitleFills,
                    maxTempBytes = ReplicateRules.tempBytes(free) ?: ReplicateRules.MAX_TEMP_BYTES,
                )
            val outcome =
                execute(job, request, apply = true) { event ->
                    when (event) {
                        is ReplicateEvent.Progress -> {
                            meter.record(event.bytesDown, event.bytesUp, clock())
                            val rates = meter.rates()
                            show {
                                it.copy(
                                    applying =
                                        it.applying?.copy(
                                            phase = event.phase,
                                            done = event.done,
                                            total = event.total,
                                            bytesDown = event.bytesDown,
                                            bytesUp = event.bytesUp,
                                            rateDown = rates?.first,
                                            rateUp = rates?.second,
                                        )
                                )
                            }
                        }
                        is ReplicateEvent.Item ->
                            if (event.existing) attempt = attempt.copy(existing = attempt.existing + 1)
                            else {
                                attempt = attempt.copy(copied = attempt.copied + 1)
                                uploaded += event.dedup
                            }
                        is ReplicateEvent.Album ->
                            attempt =
                                attempt.copy(
                                    albumsCreated = attempt.albumsCreated + if (event.created) 1 else 0,
                                    albumsFilled = attempt.albumsFilled + if (!event.created && event.added > 0) 1 else 0,
                                    albumAdds = attempt.albumAdds + event.added,
                                    albumsAdopted = attempt.albumsAdopted + if (event.adopted) 1 else 0,
                                )
                        is ReplicateEvent.FlagFailed ->
                            attempt = attempt.copy(flagsFailed = attempt.flagsFailed + event.count)
                        is ReplicateEvent.ItemFailed -> {
                            attempt = attempt.copy(failed = attempt.failed + 1)
                            if (result.failures.size < FAILURE_LIMIT)
                                result = result.copy(failures = result.failures + FailedCopy(event.name, event.message))
                        }
                        is ReplicateEvent.AlbumFailed -> {
                            attempt = attempt.copy(albumsFailed = attempt.albumsFailed + 1)
                            if (result.failedAlbums.size < FAILED_ALBUM_LIMIT)
                                result =
                                    result.copy(failedAlbums = result.failedAlbums + FailedAlbum(event.title, event.message))
                        }
                        is ReplicateEvent.Done -> done = event.totals
                        else -> Unit
                    }
                }
            // A try that ended any other way is counted from what it reported as it went.
            if (done == null) {
                lowerBound = true
                if (!outcome.untouched) {
                    if (confirm) trashUnknown = true
                    if (plan.summary.archive + plan.summary.favourite > 0) flagsUnknown = true
                }
            }
            if (outcome.kind != Kind.RATE_LIMITED || retries >= ReplicateRules.RATE_LIMIT_RETRIES) {
                record(done ?: attempt)
                when {
                    outcome.kind == Kind.STOPPED -> throw Ended(null)
                    outcome.kind == Kind.RATE_LIMITED -> throw Ended(RATE_LIMITED_NOTICE)
                    outcome.kind == Kind.FAILED -> throw Ended(outcome.message)
                    // An apply that exits OK without its result is not a success.
                    done == null -> throw Ended(NO_RESULT_NOTICE)
                }
                return uploaded
            }
            retries += 1
            carried += done ?: attempt
            width = maxOf(1, width / 2)
            val held = width
            val fresh =
                try {
                    hold(job, retries, held) { hold -> show { it.copy(applying = it.applying?.copy(hold = hold)) } }
                    meter.reset()
                    show { it.copy(applying = ApplyProgress(party.id, index + 1, job.targets.size, threads = held)) }
                    read(job, party)
                    plan(job, party).also { checkStop(job) }
                } catch (ended: Ended) {
                    // What the tries so far did stays on the screen.
                    record(ReplicateTotals())
                    throw ended
                }
            show { it.copy(plans = it.plans + (party.id to fresh)) }
            plan = fresh
            if (confirm && (fresh.removalsUnlisted || !confirmedTrash.containsAll(fresh.removals.trash.map { it.dedup }))) {
                confirm = false
                lapsed = true
            }
            if (
                allowTitleFills &&
                    !_screen.value.run.titleFillsStillCovered(party.id, fresh.titleMatchedIds, !fresh.albumsUnlisted)
            ) {
                allowTitleFills = false
                titleLapsed = true
            }
            if (!fresh.hasWork) {
                result = result.copy(confirmationLapsed = lapsed, titleFillsLapsed = titleLapsed)
                record(ReplicateTotals())
                return uploaded
            }
        }
    }

    private fun hold(job: Job, retry: Int, threads: Int, show: (RateHold?) -> Unit) {
        val length = ReplicateRules.holdMillis(retry)
        val until = clock() + length
        show(RateHold(length / 1000, retry, ReplicateRules.RATE_LIMIT_RETRIES, threads))
        // In slices, so Stop is heard.
        while (!job.cancellation.get()) {
            val left = until - clock()
            if (left <= 0) break
            pause(minOf(left, 1_000))
        }
        show(null)
        checkStop(job)
    }

    /** One complete read into the account's snapshot file, held and repeated on a 429. */
    private fun read(job: Job, party: Party): SnapshotReport {
        var holds = 0
        while (true) {
            var report: SnapshotReport? = null
            val outcome =
                execute(job, ReplicateRequest.snapshot(party.auth, files.snapshot(party.id).path)) { event ->
                    when (event) {
                        is ReplicateEvent.SnapshotProgress ->
                            show { it.copy(reading = it.reading?.copy(pages = event.pages, items = event.items)) }
                        is ReplicateEvent.Snapshot -> report = event.report
                        else -> Unit
                    }
                }
            if (outcome.kind == Kind.RATE_LIMITED && holds < ReplicateRules.RATE_LIMIT_RETRIES) {
                holds += 1
                hold(job, holds, 0) { hold ->
                    show { it.copy(reading = it.reading?.copy(hold = hold), applying = it.applying?.copy(hold = hold)) }
                }
                continue
            }
            need(outcome)
            return report ?: throw Ended(NO_RESULT_NOTICE)
        }
    }

    /** Plans one target against the reference's snapshot and reads what the screen lists by name. */
    private fun plan(job: Job, party: Party): TargetPlan {
        var found: ReplicateEvent.Plan? = null
        val request =
            ReplicateRequest.plan(
                files.snapshot(job.reference.id).path,
                files.snapshot(party.id).path,
                files.ledger(job.reference.id, party.id).path,
                files.plan(party.id).path,
            )
        need(execute(job, request) { if (it is ReplicateEvent.Plan) found = it })
        val event = found ?: throw Ended(NO_RESULT_NOTICE)
        val file =
            try {
                PlanFile.parse(files.plan(party.id).readText())
            } catch (e: Throwable) {
                null
            }
        return TargetPlan.of(event, file)
    }

    private fun need(outcome: Outcome) {
        when (outcome.kind) {
            Kind.OK -> Unit
            Kind.STOPPED -> throw Ended(null)
            Kind.RATE_LIMITED -> throw Ended(RATE_LIMITED_NOTICE)
            Kind.FAILED -> throw Ended(outcome.message)
        }
    }

    private fun execute(
        job: Job,
        request: String,
        apply: Boolean = false,
        onEvent: (ReplicateEvent) -> Unit,
    ): Outcome {
        // A Stop between requests finds nothing in flight: the next one must not start.
        if (job.cancellation.get()) return Outcome(Kind.STOPPED, untouched = true)
        var fatal: String? = null
        var stopped = false
        val code =
            try {
                bridge.run(request, job.cancellation) { raw ->
                    synchronized(events) {
                        val event = ReplicateEvent.decode(raw) ?: return@synchronized
                        if (event is ReplicateEvent.Fatal) fatal = event.kind
                        if (event == ReplicateEvent.Stopped) stopped = true
                        onEvent(event)
                    }
                }
            } catch (e: Exception) {
                return if (job.cancellation.get()) Outcome(Kind.STOPPED) else Outcome(Kind.FAILED, FAILED_NOTICE)
            } finally {
                files.harden()
            }
        if (job.cancellation.get() || stopped || code == EXIT_STOPPED) return Outcome(Kind.STOPPED)
        // The exit status names its kind when the `fatal` line never came.
        val kind =
            fatal
                ?: when (code) {
                    2 -> "auth"
                    3 -> "network"
                    4 -> "request"
                    6 -> "rate_limit"
                    else -> null
                }
        return when {
            kind == "rate_limit" -> Outcome(Kind.RATE_LIMITED)
            // The bridge refuses a plan that does not belong to the files and accounts given.
            kind == "request" && apply ->
                Outcome(
                    Kind.FAILED,
                    "This plan no longer matches the accounts it was made for, so nothing was changed. Preview again.",
                    untouched = true,
                )
            kind != null -> Outcome(Kind.FAILED, describe(kind))
            code != 0 -> Outcome(Kind.FAILED, "The uploader ended unexpectedly (exit $code).")
            else -> Outcome(Kind.OK)
        }
    }

    /** Without the bridge's message, which is the provider's own text. */
    private fun describe(kind: String) =
        when (kind) {
            "auth" -> "Google refused an account. Sign in again in Settings > Google Photos."
            "network" -> "Google could not be reached. Start Replicate again to continue."
            "storage_full" -> "An account is out of storage. Free up space, then preview again."
            "request" -> "The app sent the uploader a bad request."
            else -> FAILED_NOTICE
        }

    companion object {
        private const val EXIT_STOPPED = 5
        private const val FAILURE_LIMIT = 200
        private const val FAILED_ALBUM_LIMIT = 100
        private const val FAILED_NOTICE = "The uploader failed."
        private const val SIGN_IN_AGAIN =
            "The reference account's sign-in is missing. Sign in again in Settings > Google Photos."
        private const val STOPPED_NOTICE = "Stopped. Preview again to continue where it left off."
        private const val NO_RESULT_NOTICE =
            "The uploader ended without a result, so what it did is not known. Preview again to see what is left."
        const val ACCOUNTS_CHANGED_NOTICE = "Accounts changed since the preview. Preview again."
        const val BACKUP_RAN_NOTICE = "A backup ran since the preview. Preview again."
        const val CHOICE_NOT_SAVED_NOTICE = "That choice could not be saved. Free device storage and try again."
        const val BUSY_NOTICE = "A backup or an account change is running. Replicate can start when it ends."
        const val RATE_LIMITED_NOTICE =
            "Google kept asking the app to slow down, so Replicate stopped. Preview again later; it continues where it left off."
    }
}
