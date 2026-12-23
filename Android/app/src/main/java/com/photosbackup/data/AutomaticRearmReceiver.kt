package com.photosbackup.data

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * After an update of the app, starts the process so the timer and the library watch are checked;
 * without it they would wait for the next thing that starts the app. A reboot needs no receiver
 * of its own: WorkManager's starts the process.
 */
class AutomaticRearmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_MY_PACKAGE_REPLACED) AutomaticSchedule.sync(context)
    }
}
