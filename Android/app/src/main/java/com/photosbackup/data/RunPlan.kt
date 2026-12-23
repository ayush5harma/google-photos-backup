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
    ) =
        AccountRun(
            store, generation, selection, bridge, cancellation,
            stopped = stopped,
            metered = metered,
            onProgress = onProgress,
            accounts = accounts,
            automatic = automatic,
        )
}
