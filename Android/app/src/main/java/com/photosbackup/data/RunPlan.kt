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
