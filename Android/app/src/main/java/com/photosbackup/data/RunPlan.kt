package com.photosbackup.data

import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

/** What a run uploads and to whom, and so how it is carried out. */
class RunPlan(
    val selection: Set<String>,
    /** As they stood when the run was taken. */
    val accounts: List<Account>,
    /** Nobody is watching: see [AccountRun] for what that holds back. */
    val automatic: Boolean = false,
) {
    companion object {
        /**
         * What the worker of a started backup does before it reads anything: lists the folders
         * a numbering anew left unread, then takes what was chosen, or all that is pending when
         * those ids may name nothing. Records the run, or null when there is nothing to send.
         */
        fun prepare(store: Store, phone: AutomaticRun, generation: String, chosen: Set<String>?): RunPlan? {
            val relisted = runCatching { phone.relist() }.getOrDefault(false)
            val state = store.state.value
            val selection =
                if (relisted)
                    state.items.filter { item -> state.included.any { item.needsWork(it.id) } }.map { it.id }.toSet()
                else chosen ?: state.selection.toSet()
            val plan = manual(state, selection)
            if (plan == null || state.generation != generation) return null
            store.updateFor(generation) {
                it.copy(running = true, selection = selection.toList(), notice = "Preparing selected media…")
            }
            return plan
        }

        /**
         * The run of a backup the person started, with no limit on album adds; null when
         * nothing is left of [selection].
         */
        fun manual(state: BackupState, selection: Set<String>): RunPlan? {
            val pending = state.items.any { item ->
                item.id in selection && state.included.any { item.needsWork(it.id) }
            }
            return if (pending) RunPlan(selection, state.included) else null
        }
    }

    fun accountRun(
        store: Store,
        generation: String,
        bridge: RunBridge,
        cancellation: AtomicBoolean,
        stopped: () -> Boolean,
        metered: () -> Boolean,
        onProgress: (Account, ConcurrentHashMap<String, Float>) -> Unit,
        readable: (MediaItem) -> Boolean,
    ) =
        AccountRun(
            store, generation, selection, bridge, cancellation,
            stopped = stopped,
            metered = metered,
            onProgress = onProgress,
            accounts = accounts,
            automatic = automatic,
            readable = readable,
        )
}
