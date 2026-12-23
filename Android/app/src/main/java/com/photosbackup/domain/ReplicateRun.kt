package com.photosbackup.domain

// Who takes part in a Replicate run and where it stands, decided without Android. Ported from
// the Mac's ReplicateRun.swift.

object ReplicateEligibility {
    /** A signed-in account and its "Include in backups" switch. */
    data class Candidate(val id: String, val included: Boolean)

    enum class Reason(val text: String) {
        NO_SIGN_IN("Its sign-in is missing; sign in again in Settings > Google Photos"),
        /**
         * Android has no storage check of its own: an account added next to another starts
         * left out until the owner includes it, and that switch is what stands for the check.
         */
        LEFT_OUT_OF_BACKUPS("It is left out of backups (Settings > Google Photos), so Replicate does not fill it"),
    }

    enum class Blocked(val text: String) {
        NEEDS_TWO_ACCOUNTS("Sign in a second Google account to use Replicate."),
        REFERENCE_SIGNED_OUT("The reference account's sign-in is missing. Sign in again in Settings > Google Photos."),
        NO_TARGET("No other account can be replicated to yet."),
        ALL_SWITCHED_OFF("Every account's \"Replicate to this account\" switch is off. Turn one on to preview."),
    }

    data class Result(
        /** The account the others follow. */
        val reference: String?,
        /** Accounts Replicate could fill: each has a switch on the page. */
        val eligible: List<String> = emptyList(),
        /** The eligible accounts whose switch is on: the only ones a preview or a run touches. */
        val targets: List<String> = emptyList(),
        val excluded: Map<String, Reason> = emptyMap(),
        val blocked: Blocked? = null,
    )

    /**
     * @param credentials the accounts whose sign-in can be read.
     * @param chosen the remembered reference; an account that is gone falls back to the first.
     * @param off accounts whose "Replicate to this account" switch is off.
     */
    fun evaluate(accounts: List<Candidate>, credentials: Set<String>, chosen: String, off: Set<String>): Result {
        if (accounts.size < 2)
            return Result(accounts.firstOrNull()?.id, blocked = Blocked.NEEDS_TWO_ACCOUNTS)
        val reference = (accounts.firstOrNull { it.id == chosen } ?: accounts.first()).id
        val eligible = mutableListOf<String>()
        val excluded = LinkedHashMap<String, Reason>()
        for (account in accounts.filter { it.id != reference }) {
            when {
                account.id !in credentials -> excluded[account.id] = Reason.NO_SIGN_IN
                !account.included -> excluded[account.id] = Reason.LEFT_OUT_OF_BACKUPS
                else -> eligible += account.id
            }
        }
        val targets = eligible.filter { it !in off }
        val blocked =
            when {
                reference !in credentials -> Blocked.REFERENCE_SIGNED_OUT
                targets.isNotEmpty() -> null
                eligible.isEmpty() -> Blocked.NO_TARGET
                else -> Blocked.ALL_SWITCHED_OFF
            }
        return Result(reference, eligible, targets, excluded, blocked)
    }
}

enum class ReplicatePhase {
    IDLE,
    /** Snapshots and plans: nothing is written to any account. */
    READING,
    PLANNED,
    APPLYING,
    /** The target read again after the copy, and planned once more. */
    VERIFYING,
    FINISHED,
    FAILED,
}

/**
 * Where a run stands. The rules that matter are [confirmsRemovals] and [confirmsTitleFills]:
 * they are the only source of `confirm_removals` and `allow_title_fills`.
 */
data class ReplicateRunState(
    val phase: ReplicatePhase = ReplicatePhase.IDLE,
    /** Trash removals in the current plan, by target. */
    private val plannedRemovals: Map<String, Int> = emptyMap(),
    /** The number of items the warning listed when the owner confirmed it, by target. */
    private val confirmed: Map<String, Int> = emptyMap(),
    /** The ids (never titles) of the albums each plan would fill by title alone. */
    private val plannedTitleFills: Map<String, Set<String>> = emptyMap(),
    private val confirmedTitleFills: Map<String, Set<String>> = emptyMap(),
) {
    val isRunning
        get() = phase == ReplicatePhase.READING || phase == ReplicatePhase.APPLYING || phase == ReplicatePhase.VERIFYING

    /** A new preview, from any state that is not running; it forgets every confirmation. */
    fun beginReading(): ReplicateRunState? =
        if (isRunning) null else ReplicateRunState(ReplicatePhase.READING)

    fun planned(removals: Map<String, Int>, titleFills: Map<String, Set<String>>) =
        if (phase != ReplicatePhase.READING) this
        else
            copy(
                phase = ReplicatePhase.PLANNED,
                plannedRemovals = removals.filterValues { it > 0 },
                plannedTitleFills = titleFills.filterValues { it.isNotEmpty() },
            )

    fun confirmRemovals(target: String): ReplicateRunState {
        val count = plannedRemovals[target]
        if (phase != ReplicatePhase.PLANNED || count == null) return this
        return copy(confirmed = confirmed + (target to count))
    }

    fun withdrawRemovals(target: String) =
        if (phase != ReplicatePhase.PLANNED) this else copy(confirmed = confirmed - target)

    fun confirmsRemovals(target: String): Boolean {
        val count = plannedRemovals[target] ?: return false
        return confirmed[target] == count
    }

    fun confirmTitleFills(target: String): ReplicateRunState {
        val ids = plannedTitleFills[target]
        if (phase != ReplicatePhase.PLANNED || ids == null) return this
        return copy(confirmedTitleFills = confirmedTitleFills + (target to ids))
    }

    fun withdrawTitleFills(target: String) =
        if (phase != ReplicatePhase.PLANNED) this else copy(confirmedTitleFills = confirmedTitleFills - target)

    fun confirmsTitleFills(target: String): Boolean {
        val ids = plannedTitleFills[target] ?: return false
        return confirmedTitleFills[target] == ids
    }

    /**
     * After a re-plan: the confirmation holds only if every album the new plan would fill by
     * title was listed. An unread list means unknown, never "nothing new".
     */
    fun titleFillsStillCovered(target: String, ids: Set<String>, listed: Boolean) =
        listed && confirmedTitleFills[target].orEmpty().containsAll(ids)

    fun beginApplying() = if (phase == ReplicatePhase.PLANNED) copy(phase = ReplicatePhase.APPLYING) else null

    fun beginVerifying() =
        if (phase == ReplicatePhase.APPLYING) copy(phase = ReplicatePhase.VERIFYING) else this

    fun finish() = if (phase == ReplicatePhase.VERIFYING) copy(phase = ReplicatePhase.FINISHED) else this

    /** A run that ends early. A preview starts again from nothing. */
    fun fail(stopped: Boolean): ReplicateRunState =
        if (isRunning) ReplicateRunState(ReplicatePhase.FAILED) else this
}

/** Bytes per second down and up over the last ten seconds, from the bridge's running totals. */
class ReplicateRateMeter(private val windowMillis: Long = 10_000) {
    private class Mark(val at: Long, val down: Long, val up: Long)

    private val marks = ArrayDeque<Mark>()

    fun record(down: Long, up: Long, at: Long) {
        marks.addLast(Mark(at, down, up))
        while (marks.size > 2 && marks[1].at <= at - windowMillis) marks.removeFirst()
    }

    fun reset() = marks.clear()

    /** Null until two readings a second apart. */
    fun rates(): Pair<Double, Double>? {
        val first = marks.firstOrNull() ?: return null
        val last = marks.last()
        val seconds = (last.at - first.at) / 1000.0
        if (seconds < 1) return null
        return maxOf(0, last.down - first.down) / seconds to maxOf(0, last.up - first.up) / seconds
    }
}

object ReplicateRules {
    /** The bridge's own default for downloads waiting on disk. */
    const val MAX_TEMP_BYTES = 2L * 1024 * 1024 * 1024
    /** Below this much room above the floor, copying is not started. */
    private const val MIN_TEMP_BYTES = 100_000_000L
    private const val FIRST_HOLD_MILLIS = 60_000L
    private const val MAX_HOLD_MILLIS = 600_000L
    /** Rate-limit holds one target may sit through before the run fails. */
    const val RATE_LIMIT_RETRIES = 3

    /**
     * Downloads and uploads at once. Replicate has no climb of its own, so Automatic starts at
     * the network's cap (the Mac sends its ramp's top); a chosen number stays within the cap.
     */
    fun threads(setting: Int, metered: Boolean): Int {
        val cap = UploadParallelism.networkCap(metered)
        return if (setting == UploadParallelism.AUTOMATIC) cap else setting.coerceIn(1, cap)
    }

    /** `max_temp_bytes` for this much allocatable space; null when there is no room to copy. */
    fun tempBytes(free: Long?): Long? {
        if (free == null) return MAX_TEMP_BYTES
        val room = free - StagingWindow.FREE_SPACE_FLOOR
        return if (room < MIN_TEMP_BYTES) null else minOf(room, MAX_TEMP_BYTES)
    }

    /** The bridge lets one file larger than the bound go alone, so it must fit by itself. */
    fun fits(largest: Long, free: Long?): Boolean = free == null || free - StagingWindow.FREE_SPACE_FLOOR >= largest

    /** The Mac's RateLimiter: a minute, doubling, at most ten. */
    fun holdMillis(retry: Int): Long = minOf(MAX_HOLD_MILLIS, FIRST_HOLD_MILLIS shl (retry - 1).coerceIn(0, 10))
}
