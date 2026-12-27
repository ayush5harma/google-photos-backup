package com.photosbackup.data

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Starts the process so the timer and the library watch are checked after an update of the app,
 * without which they would wait for the next thing that starts it, and after a change of the
 * clock or time zone, which moves a timed schedule. Both clock broadcasts are among Android's
 * exceptions to the ban on manifest receivers and need no permission (read 2026-12-27). A reboot
 * needs no receiver of its own: WorkManager's starts the process.
 */
class AutomaticRearmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (!rearms(intent.action)) return
        val pending = goAsync()
        AutomaticSchedule.sync(context) { pending.finish() }
    }
}

fun rearms(action: String?) =
    action == Intent.ACTION_MY_PACKAGE_REPLACED ||
        action == Intent.ACTION_TIMEZONE_CHANGED ||
        action == Intent.ACTION_TIME_CHANGED
