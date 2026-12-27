package com.photosbackup

import android.util.Log
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.photosbackup.data.UpdateNetwork
import com.photosbackup.domain.SegmentedDownload
import com.photosbackup.domain.UpdateAsset
import com.photosbackup.domain.UpdateDownload
import com.photosbackup.domain.UpdateFiles
import java.io.File
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * A check by hand on a real phone against GitHub's real download host, which CI does not run:
 *
 *     ./gradlew connectedDebugAndroidTest \
 *       -Pandroid.testInstrumentationRunnerArguments.class=com.photosbackup.UpdateDownloadDeviceTest \
 *       -Pandroid.testInstrumentationRunnerArguments.updateDownloadLive=1
 *
 * The JVM check beside the unit tests cannot stand in for this: a JVM tries only the first
 * address of a name, and on 2026-12-27 one of the download host's four addresses never
 * connected from the link this was measured on, so every JVM run ended in connect timeouts.
 * Android tries each address. The speed is written to the log under the tag below.
 */
@RunWith(AndroidJUnit4::class)
class UpdateDownloadDeviceTest {
    private val folder = File(ApplicationProvider.getApplicationContext<android.content.Context>().cacheDir, "update-device-test")

    @After
    fun remove() {
        folder.deleteRecursively()
    }

    @Test
    fun aReleasedApkDownloadsInPartsAndMatchesItsChecksum() {
        assumeTrue(InstrumentationRegistry.getArguments().getString("updateDownloadLive") == "1")
        folder.deleteRecursively()
        folder.mkdirs()
        val files = UpdateFiles(folder)
        val asset = UpdateAsset(URL, SHA256, SIZE)
        val began = System.nanoTime()
        fun seconds() = (System.nanoTime() - began) / 1e9

        var tap = 1
        var apk = runCatching { files.fetch(SegmentedDownload(UpdateNetwork.source(URL)), "0.12.0", asset) }
        while (apk.isFailure && tap < TAPS) {
            Log.i(TAG, "try $tap failed after %.0f s: ${apk.exceptionOrNull()?.message}; ${files.resumableBytes(asset)} bytes kept".format(seconds()))
            tap++
            apk = runCatching { files.fetch(SegmentedDownload(UpdateNetwork.source(URL)), "0.12.0", asset) }
        }

        val file = apk.getOrThrow()
        Log.i(TAG, "%d bytes in %d tries, %.0f s: %.0f bytes per second".format(file.length(), tap, seconds(), file.length() / seconds()))
        assertEquals(SHA256, UpdateDownload.sha256(file))
    }

    private companion object {
        const val TAG = "UpdateDownloadDeviceTest"
        const val URL =
            "https://github.com/ayush5harma/google-photos-backup/releases/download/v0.12.0/Photos-Backup-0.12.0-Android.apk"
        const val SIZE = 49_468_368L
        const val SHA256 = "4fa7ca5824a8028e74c2fdb47617272eb842488501acabb6bb2e65913fedf574"
        const val TAPS = 3
    }
}
