package com.photosbackup.data

import android.Manifest
import android.app.Activity
import android.app.ActivityManager
import android.app.Application
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.BatteryManager
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import com.photosbackup.domain.DeviceConditions
import com.photosbackup.domain.Foreground
import com.photosbackup.domain.Notice
import com.photosbackup.domain.RunNotices
import com.photosbackup.presentation.MainActivity

class PhoneDevice(private val context: Context) : AutomaticDevice {
    override fun conditions(): DeviceConditions {
        val network = context.getSystemService(ConnectivityManager::class.java)
        val online =
            network?.activeNetwork
                ?.let(network::getNetworkCapabilities)
                ?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) == true
        return DeviceConditions(
            online = online,
            metered = context.activeNetworkMetered(),
            charging = context.getSystemService(BatteryManager::class.java)?.isCharging == true,
            batteryLow = batteryLow(),
        )
    }

    /** Before Android 9 nothing says so; WorkManager's constraint still holds the job. */
    private fun batteryLow() =
        Build.VERSION.SDK_INT >= 28 &&
            context
                .registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
                ?.getBooleanExtra(BatteryManager.EXTRA_BATTERY_LOW, false) == true

    override fun updating() =
        when (UpdateController.state.value) {
            is UpdateUi.Downloading,
            is UpdateUi.Verifying,
            is UpdateUi.Verified,
            is UpdateUi.Installing -> true
            else -> false
        }

    override fun media(folder: WatchedFolder): List<DeviceMedia>? =
        if (!context.mayReadMedia()) null
        else DeviceLibrary(context).media(DeviceFolder(folder.id, folder.name, 0))

    override fun mediaVersion() = DeviceLibrary(context).version()
}

/** Any access counts: with partial access the library lists only what was granted. */
internal fun Context.mayReadMedia(): Boolean {
    val wanted =
        when {
            Build.VERSION.SDK_INT >= 34 ->
                listOf(
                    Manifest.permission.READ_MEDIA_IMAGES,
                    Manifest.permission.READ_MEDIA_VIDEO,
                    Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED,
                )
            Build.VERSION.SDK_INT >= 33 ->
                listOf(Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VIDEO)
            else -> listOf(Manifest.permission.READ_EXTERNAL_STORAGE)
        }
    return wanted.any { checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }
}

/** Battery use "Unrestricted", which also lets a foreground service start in the background. */
internal fun Context.batteryOptimizationIgnored() =
    getSystemService(PowerManager::class.java)?.isIgnoringBatteryOptimizations(packageName) == true

/** Battery use "Restricted": Android then runs none of the app's background work. */
internal fun Context.backgroundRestricted() =
    Build.VERSION.SDK_INT >= 28 &&
        getSystemService(ActivityManager::class.java)?.isBackgroundRestricted == true

/** Whether a screen of the app is showing, which Android asks before a foreground service. */
object AppVisibility : Application.ActivityLifecycleCallbacks {
    private val front = Foreground()
    val visible get() = front.visible

    override fun onActivityStarted(activity: Activity) {
        // The main screen only, where the offer shows: a test's bare activity asks GitHub nothing.
        if (front.started() && activity is MainActivity) UpdateController.opened(activity)
    }

    override fun onActivityStopped(activity: Activity) {
        front.stopped(recreating = activity.isChangingConfigurations)
    }

    override fun onActivityCreated(activity: Activity, state: Bundle?) {}

    override fun onActivityResumed(activity: Activity) {}

    override fun onActivityPaused(activity: Activity) {}

    override fun onActivitySaveInstanceState(activity: Activity, state: Bundle) {}

    override fun onActivityDestroyed(activity: Activity) {}
}

/** What an automatic run says when it is over. A channel each, so each can be silenced. */
object AutomaticNotifications {
    private const val RESULTS = "backup-results"
    private const val ATTENTION = "backup-attention"
    private const val RESULT_ID = 16
    private const val SIGN_IN_ID = 17
    private const val ALBUM_ID = 18
    private const val HELD_ID = 19
    private const val CUT_OFF_ID = 20

    fun post(context: Context, notices: List<Notice>) {
        if (notices.isEmpty()) return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        manager.createNotificationChannel(
            NotificationChannel(RESULTS, "Automatic backup results", NotificationManager.IMPORTANCE_DEFAULT)
        )
        manager.createNotificationChannel(
            NotificationChannel(ATTENTION, "Backup needs you", NotificationManager.IMPORTANCE_DEFAULT)
        )
        val open =
            PendingIntent.getActivity(
                context,
                0,
                Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
                PendingIntent.FLAG_IMMUTABLE,
            )
        notices.forEach { notice ->
            val (channel, id) =
                when (notice) {
                    RunNotices.SIGN_IN -> ATTENTION to SIGN_IN_ID
                    RunNotices.ALBUM_REVIEW -> ATTENTION to ALBUM_ID
                    RunNotices.ALBUM_HELD -> ATTENTION to HELD_ID
                    RunNotices.CUT_OFF -> ATTENTION to CUT_OFF_ID
                    else -> RESULTS to RESULT_ID
                }
            manager.notify(
                id,
                NotificationCompat.Builder(context, channel)
                    .setSmallIcon(android.R.drawable.stat_sys_upload_done)
                    .setContentTitle(notice.title)
                    .setContentText(notice.body)
                    .setStyle(NotificationCompat.BigTextStyle().bigText(notice.body))
                    .setContentIntent(open)
                    .setAutoCancel(true)
                    .build(),
            )
        }
    }
}
