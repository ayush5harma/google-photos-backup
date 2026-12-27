package com.photosbackup.data

import com.photosbackup.domain.UpdateCheck
import com.photosbackup.domain.UpdateChecker
import com.photosbackup.domain.UpdateSettings

/**
 * Asks GitHub for the release list (2026-12-27): for the button, and when the app is opened if
 * [UpdateSettings.due] says so. Only the version found is kept; its notes and its download are
 * asked for again by the next process.
 */
class UpdateWatch(
    private val fetch: () -> String,
    private val running: String,
    private val settings: () -> UpdateSettings,
    private val save: ((UpdateSettings) -> UpdateSettings) -> Unit,
    private val now: () -> Long = System::currentTimeMillis,
) {
    /** When a save last failed: the hour's wait holds even when it cannot be written. */
    @Volatile private var unsaved = 0L

    /** The button: asks whatever the settings say, and is not timed. */
    fun ask(): UpdateCheck {
        val result = UpdateChecker(fetch).check(running)
        // So that a later start knows an update is waiting.
        record { it.copy(found = found(result)) }
        return result
    }

    /**
     * The app was opened, for the first time in this process if [starting]. Null when no check is
     * due or it failed: neither shows anything.
     */
    @Synchronized
    fun onOpen(starting: Boolean): UpdateCheck? {
        val began = now()
        val kept = settings()
        if (!kept.copy(failedAt = maxOf(kept.failedAt, unsaved)).due(began, running, starting)) return null
        return try {
            val result = UpdateChecker(fetch).check(running)
            record { it.copy(found = found(result), checkedAt = began, failedAt = 0) }
            result
        } catch (_: Exception) {
            record { it.copy(failedAt = began) }
            null
        }
    }

    private fun found(result: UpdateCheck) = (result as? UpdateCheck.Newer)?.version.orEmpty()

    private fun record(change: (UpdateSettings) -> UpdateSettings) {
        runCatching { save(change) }.onFailure { unsaved = now() }
    }
}
