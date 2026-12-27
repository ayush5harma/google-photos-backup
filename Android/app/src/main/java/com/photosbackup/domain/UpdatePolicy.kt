package com.photosbackup.domain

/**
 * What is kept about update checks (2026-12-27). Times are epoch milliseconds, 0 for never. Only
 * the checks made on opening the app are timed, so a press of the button puts none off.
 */
data class UpdateSettings(
    /** "Check for updates automatically". */
    val automatic: Boolean = true,
    /** When GitHub last answered an automatic check. */
    val checkedAt: Long = 0,
    /** When an automatic check was begun and not answered; 0 once one is. */
    val failedAt: Long = 0,
    /** "Skip this version". */
    val skipped: String = "",
    /** The newer version the last answered check found, automatic or not; empty if none. */
    val found: String = "",
) {
    /**
     * Whether opening the app is to ask GitHub: a day after the last answer, and also at a start
     * ([starting]) while an update is waiting, so that the offer comes back after "Later".
     * [running] is the installed version.
     */
    fun due(now: Long, running: String, starting: Boolean): Boolean {
        // A clock set back counts as long ago, rather than putting checks off until it catches up.
        fun since(then: Long) = (now - then).let { if (it < 0) Long.MAX_VALUE else it }
        if (!automatic || since(failedAt) < HOUR) return false
        return since(checkedAt) > DAY || (starting && waits(running))
    }

    /** The version [found] is neither installed nor skipped. */
    private fun waits(running: String): Boolean {
        val update = AppVersion.parse(found) ?: return false
        val installed = AppVersion.parse(running) ?: return false
        return update > installed && !skips(update)
    }

    private fun skips(version: AppVersion) = AppVersion.parse(skipped)?.let { version <= it } == true

    /**
     * Whether the banner shows [version]. [asked] is the version a press of the button found,
     * which shows even when skipped; [later] hides either until the app is next started.
     */
    fun offers(version: String, asked: String, later: Boolean): Boolean {
        if (later) return false
        if (version == asked) return true
        val offered = AppVersion.parse(version) ?: return false
        return !skips(offered)
    }

    private companion object {
        const val HOUR = 60 * 60 * 1000L
        const val DAY = 24 * HOUR
    }
}
