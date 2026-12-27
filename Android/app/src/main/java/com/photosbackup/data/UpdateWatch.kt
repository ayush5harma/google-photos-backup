package com.photosbackup.data

import com.photosbackup.domain.UpdateCheck
import com.photosbackup.domain.UpdateChecker
import com.photosbackup.domain.UpdateSettings

/**
 * Asks GitHub for the release list and keeps the answer (2026-12-27); [UpdateSettings.due] says
 * when the app may ask by itself. The kept answer is what lets an offer come back after "Later"
 * or a restart without asking again.
 */
class UpdateWatch(
    private val fetch: () -> String,
    private val running: String,
    private val settings: () -> UpdateSettings,
    private val save: ((UpdateSettings) -> UpdateSettings) -> Unit,
    private val answer: DurableFile,
    private val now: () -> Long = System::currentTimeMillis,
) {
    /** The file takes one reader or writer at a time, and a press does not wait on a launch check. */
    private val file = Any()

    /** The button: asks whatever the settings say, and is not timed. */
    fun ask(): UpdateCheck {
        val text = fetch()
        val result = read(text)
        runCatching { synchronized(file) { answer.write(text.toByteArray()) } }
        return result
    }

    /** The app was opened. Null when no check is due or it failed: neither shows anything. */
    @Synchronized
    fun onOpen(): UpdateCheck? {
        val started = now()
        if (!settings().due(started)) return null
        return try {
            // Recorded before asking: a check that fails, or whose process dies, waits an hour,
            // and one that cannot be recorded is not made.
            save { it.copy(failedAt = started) }
            ask().also { runCatching { save { it.copy(checkedAt = started, failedAt = 0) } } }
        } catch (_: Exception) {
            null
        }
    }

    /** What the last answer means for the version running now. */
    fun remembered(): UpdateCheck? =
        runCatching { read(String(synchronized(file) { answer.read() })) }.getOrNull()

    private fun read(text: String) = UpdateChecker({ text }).check(running)
}
