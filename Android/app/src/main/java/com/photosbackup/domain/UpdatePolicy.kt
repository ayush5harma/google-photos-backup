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
) {
    fun due(now: Long): Boolean {
        // A clock set back counts as long ago, rather than putting checks off until it catches up.
        fun since(then: Long) = (now - then).let { if (it < 0) Long.MAX_VALUE else it }
        return automatic && since(checkedAt) > DAY && since(failedAt) >= HOUR
    }

    /**
     * Whether the banner shows [version]. [asked] is the version a press of the button found,
     * which shows even when skipped; [later] hides either until the app is next opened.
     */
    fun offers(version: String, asked: String, later: Boolean): Boolean {
        if (later) return false
        if (version == asked) return true
        val offered = AppVersion.parse(version) ?: return false
        val skip = AppVersion.parse(skipped) ?: return true
        return offered > skip
    }

    private companion object {
        const val HOUR = 60 * 60 * 1000L
        const val DAY = 24 * HOUR
    }
}

/**
 * Tells the app being opened from a screen being redrawn (2026-12-27): a rotation stops the
 * screen and starts it again, which must neither check for an update nor undo "Later".
 */
class Foreground {
    @Volatile private var started = 0
    private var recreating = false

    val visible get() = started > 0

    /** True when the app has just come to the front. */
    fun started(): Boolean {
        val opened = started++ == 0 && !recreating
        recreating = false
        return opened
    }

    fun stopped(recreating: Boolean) {
        started--
        this.recreating = recreating
    }
}
