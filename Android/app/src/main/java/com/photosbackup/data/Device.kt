package com.photosbackup.data

import android.content.Context
import android.net.ConnectivityManager
import android.os.storage.StorageManager

/** Unknown counts as metered: the lower upload cap is the safe side for a data plan. */
internal fun Context.activeNetworkMetered(): Boolean =
    getSystemService(ConnectivityManager::class.java)?.isActiveNetworkMetered ?: true

/** What the cache volume could give, counting cached data Android would clear; null if unknown. */
internal fun Context.allocatableCacheBytes(): Long? =
    runCatching {
            val storage = getSystemService(StorageManager::class.java)
            storage.getAllocatableBytes(storage.getUuidForPath(cacheDir))
        }
        .getOrNull()
