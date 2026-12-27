package com.photosbackup.data

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import androidx.core.content.IntentCompat

/** Receives the installer's progress: the confirm screen to show, then success or the reason it failed. */
class UpdateInstallReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
        if (status == PackageInstaller.STATUS_PENDING_USER_ACTION) {
            val confirm = IntentCompat.getParcelableExtra(intent, Intent.EXTRA_INTENT, Intent::class.java)
            // Android 10 and later does not start a screen from the background, which is
            // where this runs if the person left the app, and need not say that it did not.
            val shown =
                confirm != null &&
                    AppVisibility.visible &&
                    runCatching { context.startActivity(confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }.isSuccess
            if (!shown)
                UpdateController.confirmNotShown(context, intent.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, -1))
            return
        }
        UpdateController.installStatus(context, status, intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE))
    }
}
