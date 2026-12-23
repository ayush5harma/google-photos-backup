package com.photosbackup

import android.app.Application
import com.chaquo.python.Python
import com.chaquo.python.android.AndroidPlatform
import com.photosbackup.data.AppVisibility
import com.photosbackup.data.AutomaticSchedule
import com.photosbackup.data.ReplicateStore

class BackupApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        cacheDir.listFiles()?.filter { it.name.startsWith("upload-") }?.forEach { it.delete() }
        // A plan is only ever applied by the process that showed it: this one has shown none.
        ReplicateStore(noBackupFilesDir, cacheDir).finishRun()
        if (!Python.isStarted()) Python.start(AndroidPlatform(this))
        Python.getInstance().getModule("android_bridge").callAttr("initialize")
        registerActivityLifecycleCallbacks(AppVisibility)
        AutomaticSchedule.sync(this)
    }
}
