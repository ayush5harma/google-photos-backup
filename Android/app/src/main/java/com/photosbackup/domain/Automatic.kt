package com.photosbackup.domain

/** What the person chose for automatic backups: the iPhone app's switches and defaults. */
data class AutomaticSettings(
    val enabled: Boolean = false,
    val wifiOnly: Boolean = true,
    val onlyWhileCharging: Boolean = false,
    /** Android's nearest to the iPhone's "Pause in Low Power Mode". */
    val notWhenBatteryLow: Boolean = true,
    val schedule: BackupSchedule = BackupSchedule(),
)

data class DeviceConditions(
    val online: Boolean,
    val metered: Boolean,
    val charging: Boolean,
    val batteryLow: Boolean,
)

/** Why automatic backups hold, in the Mac's and iPhone's words. */
enum class WaitReason(val title: String) {
    OFFLINE("Waiting for a network connection"),
    METERED("Paused on a metered network"),
    BATTERY_LOW("Paused while the battery is low"),
    ON_BATTERY("Paused on battery power"),
    /** Not a condition of the settings: an update holds the app until it is installed. */
    UPDATE("Paused while an app update waits to be installed"),
}

/** The part of the settings that WorkManager's constraints say exactly. */
data class ScheduleSpec(val unmetered: Boolean, val charging: Boolean, val batteryNotLow: Boolean)

/** Everything an automatic run must not start beside. */
data class AppActivity(
    val backingUp: Boolean = false,
    /** A backup or Replicate worker has not exited yet. */
    val working: Boolean = false,
    val signingIn: Boolean = false,
    val replicating: Boolean = false,
    /** An update is being downloaded or installed, which restarts the app. */
    val updating: Boolean = false,
) {
    val busy get() = backingUp || working || signingIn || replicating || updating
}

object AutomaticPolicy {
    /** How long a run Android cut off waits before another may start: never an immediate loop. */
    const val CUT_OFF_PAUSE_MILLIS = 15 * 60_000L

    /** Android 15 counts a dataSync service's six hours over a day. */
    private const val FOREGROUND_DAY_MILLIS = 24 * 3_600_000L
    private const val FAILURE_ATTEMPTS = 3
    private const val BUSY_ATTEMPTS = 6

    sealed interface Gate {
        data object Open : Gate

        data object Off : Gate

        data object Busy : Gate

        data class Waiting(val reason: WaitReason) : Gate

        data object CutOffRecently : Gate
    }

    enum class Enqueue {
        NEW,
        AFTER_RUNNING,
        REPLACE,
        NOTHING,
    }

    /**
     * One reason, in a fixed order so the one shown does not flicker between two that apply.
     * A low battery holds even on the charger, as WorkManager's constraint does.
     */
    fun blocking(settings: AutomaticSettings, conditions: DeviceConditions): WaitReason? =
        when {
            !conditions.online -> WaitReason.OFFLINE
            settings.wifiOnly && conditions.metered -> WaitReason.METERED
            settings.notWhenBatteryLow && conditions.batteryLow -> WaitReason.BATTERY_LOW
            settings.onlyWhileCharging && !conditions.charging -> WaitReason.ON_BATTERY
            else -> null
        }

    /** What the screen gives as the reason: [gate] holds for an update too, as busy. */
    fun shown(settings: AutomaticSettings, conditions: DeviceConditions, updating: Boolean): WaitReason? =
        if (updating) WaitReason.UPDATE else blocking(settings, conditions)

    fun schedule(settings: AutomaticSettings) =
        ScheduleSpec(settings.wifiOnly, settings.onlyWhileCharging, settings.notWhenBatteryLow)

    /** Whether an automatic run may go on to look for work. */
    fun gate(
        settings: AutomaticSettings,
        activity: AppActivity,
        conditions: DeviceConditions,
        interruptedAt: Long,
        now: Long,
    ): Gate {
        if (!settings.enabled) return Gate.Off
        if (activity.busy) return Gate.Busy
        blocking(settings, conditions)?.let { return Gate.Waiting(it) }
        if (interruptedAt > 0 && now - interruptedAt in 0 until CUT_OFF_PAUSE_MILLIS) return Gate.CutOffRecently
        return Gate.Open
    }

    /** [attempt] is WorkManager's, from 0. What still fails waits for the next trigger. */
    fun retryFailure(attempt: Int) = attempt < FAILURE_ATTEMPTS - 1

    fun retryBusy(attempt: Int) = attempt < BUSY_ATTEMPTS - 1

    /**
     * What a trigger does to the one queued automatic run. There is never a second one waiting
     * and never two at once: one more may follow the running one, for what arrived during it.
     * Only a change the person made replaces a run, so it takes effect now.
     */
    fun enqueue(fromPerson: Boolean, running: Boolean, waiting: Boolean): Enqueue =
        when {
            !running && !waiting -> Enqueue.NEW
            fromPerson -> Enqueue.REPLACE
            waiting -> Enqueue.NOTHING
            else -> Enqueue.AFTER_RUNNING
        }

    /**
     * Android 12 refuses a foreground service started in the background unless the app is exempt
     * from battery optimisation, and Android 15 refuses one once the day's dataSync time is
     * spent until the person opens the app; [refusedAt] is when that last happened. Asking anyway is not harmless:
     * WorkManager then treats the work as in the foreground and ignores the system's stop.
     */
    fun foregroundAllowed(sdk: Int, exempt: Boolean, visible: Boolean, refusedAt: Long, now: Long): Boolean =
        when {
            visible -> true
            refusedAt > 0 && now - refusedAt in 0 until FOREGROUND_DAY_MILLIS -> false
            else -> sdk < 31 || exempt
        }
}

/** The most photos an automatic run adds to an album that already exists (the Mac's limit). */
const val ALBUM_ADD_LIMIT = 25

/** The Mac's words for photos held back from an album. */
object HeldAlbumText {
    fun title(count: Int, album: String) =
        "$count photo${if (count == 1) "" else "s"} waiting to be added to \u201C$album\u201D"

    fun body(account: String?) =
        "More than $ALBUM_ADD_LIMIT photos would have gone at once into a Google album that already exists" +
            "${account?.let { " in $it" } ?: ""}, so none were sent. If the album is shared, everyone in it would see them."
}

/** How a run ended, as far as the next one cares. */
enum class RunStop {
    NONE,
    /** Cancelled by the person, or by a change they made. */
    USER,
    /** A condition it waits for stopped holding: it continues when that returns. */
    CONDITIONS,
    /** Android cut it off: it is not finished and continues another time. */
    SYSTEM,
    /** The day's dataSync foreground service time ran out. */
    FOREGROUND_TIME,
}

/** What an automatic run did: distinct items, never names. */
data class RunReport(
    val uploaded: Int,
    val failed: Int,
    val finished: Boolean,
    /** What is left waits for the person, so no later run takes it up by itself. */
    val waits: Boolean = false,
    /** [RunNotices.shortfall]: nothing is left to do, yet not everything is there. */
    val shortfall: String? = null,
)

/** A notification's words. No address, album title or file name may reach one. */
data class Notice(val title: String, val body: String)

object RunNotices {
    private const val REPEAT_MILLIS = 3_600_000L

    val SIGN_IN =
        Notice(
            "Sign in to keep backing up",
            "Google did not accept an account's sign-in. Open Photos Backup and sign in again.",
        )

    val ALBUM_HELD =
        Notice(
            "Photos are waiting to be added to an album",
            "${HeldAlbumText.body(null)} Add them or skip them in Photos Backup.",
        )

    val CUT_OFF =
        Notice(
            "A backup was cut off",
            "Android stopped an automatic backup before it finished; it continues later. For long uploads, " +
                "keep Photos Backup open, or set its battery use to Unrestricted.",
        )

    val ALBUM_REVIEW =
        Notice("An album needs a look", "Open Photos Backup and check Activity before it is retried.")

    /** A run's ongoing line. A lock screen shows it, so several accounts are numbered, not named. */
    fun progress(account: Int, accounts: Int, done: Int, total: Int, speed: String?) =
        listOfNotNull(
                if (accounts > 1) "Account $account of $accounts" else null,
                "$done of $total backed up",
                speed,
            )
            .joinToString(" · ")

    /** The Mac's and iPhone's RunNotification; null when there is nothing to report. */
    fun result(report: RunReport): Notice? {
        val (uploaded, failed, finished, waits, shortfall) = report
        if (uploaded <= 0 && failed <= 0) return null
        if (uploaded <= 0)
            return Notice(
                "$failed ${if (failed == 1) "item" else "items"} couldn't be backed up",
                "Open Activity to see why and try again.",
            )
        return Notice(
            "$uploaded ${if (uploaded == 1) "photo" else "photos"} backed up",
            when {
                failed > 0 -> "$failed couldn't be backed up. Open Activity to try again."
                finished -> shortfall ?: "Everything you selected is in Google Photos."
                waits -> "The rest waits for you in Photos Backup."
                else -> "The rest continues with the next backup."
            },
        )
    }

    /** Why "everything is in Google Photos" would not be true though no run has work left; counts only. */
    fun shortfall(offPhone: Int, notAccepted: Int, unread: Int): String? =
        listOfNotNull(
                if (unread == 0) null
                else "$unread ${if (unread == 1) "item waits for its" else "items wait for their"} folder to be read again.",
                if (offPhone == 0) null
                else "$offPhone ${if (offPhone == 1) "item is" else "items are"} no longer on the phone " +
                    "and did not reach every account.",
                if (notAccepted == 0) null
                else "$notAccepted ${if (notAccepted == 1) "photo is not in its album: Google Photos did not accept it."
                    else "photos are not in their albums: Google Photos did not accept them."}",
            )
            .joinToString(" ")
            .ifEmpty { null }

    /** For a report of failures alone, which every run would otherwise repeat (the iPhone's throttle). */
    fun mayRepeat(lastAt: Long, now: Long) = now - lastAt >= REPEAT_MILLIS || now < lastAt
}
