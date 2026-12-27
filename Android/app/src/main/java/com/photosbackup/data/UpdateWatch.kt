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
    /** The button: asks whatever the settings say, and is not timed. */
    fun ask(): UpdateCheck {
        val result = UpdateChecker(fetch).check(running)
        // So that a later start knows an update is waiting.
        runCatching { save { it.copy(found = (result as? UpdateCheck.Newer)?.version.orEmpty()) } }
        return result
    }

    /**
     * The app was opened, for the first time in this process if [starting]. Null when no check is
     * due or it failed: neither shows anything.
     */
    @Synchronized
    fun onOpen(starting: Boolean): UpdateCheck? {
        val began = now()
        if (!settings().due(began, running, starting)) return null
        return try {
            // Recorded before asking: a check that fails, or whose process dies, waits an hour,
            // and one that cannot be recorded is not made.
            save { it.copy(failedAt = began) }
            ask().also { runCatching { save { it.copy(checkedAt = began, failedAt = 0) } } }
        } catch (_: Exception) {
            null
        }
    }
}
