package com.photosbackup

import com.photosbackup.data.UpdateNetwork
import com.photosbackup.domain.SegmentedDownload
import com.photosbackup.domain.UpdateAsset
import com.photosbackup.domain.UpdateDownload
import com.photosbackup.domain.UpdateFiles
import org.junit.Assert.assertEquals
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * A check by hand against GitHub's real download host, which CI does not run:
 *
 *     UPDATE_DOWNLOAD_LIVE=1 ./gradlew testDebugUnitTest --rerun --tests '*UpdateDownloadLiveTest' -i
 *
 * Downloads a released APK (49 MB) with the app's own network code and prints the speed.
 */
class UpdateDownloadLiveTest {
    @get:Rule val folder = TemporaryFolder()

    @Test
    fun aReleasedApkDownloadsAndMatchesItsChecksum() {
        assumeTrue(System.getenv("UPDATE_DOWNLOAD_LIVE") == "1")
        val connection = UpdateNetwork.open(URL, "application/octet-stream")
        val size = connection.contentLengthLong
        connection.disconnect()
        val asset = UpdateAsset(URL, SHA256, size)
        var shown = 0L
        val began = System.nanoTime()

        val apk =
            UpdateFiles(folder.root)
                .fetch(
                    SegmentedDownload(UpdateNetwork.source(URL)),
                    "0.12.0",
                    asset,
                    onProgress = {
                        if (it - shown >= 5_000_000) {
                            shown = it
                            println("$it of $size after ${(System.nanoTime() - began) / 1_000_000_000} s")
                        }
                    },
                )

        val seconds = (System.nanoTime() - began) / 1e9
        println("%d bytes in %.1f s: %.0f bytes per second".format(apk.length(), seconds, apk.length() / seconds))
        assertEquals(SHA256, UpdateDownload.sha256(apk))
    }

    private companion object {
        const val URL =
            "https://github.com/ayush5harma/google-photos-backup/releases/download/v0.12.0/Photos-Backup-0.12.0-Android.apk"
        const val SHA256 = "4fa7ca5824a8028e74c2fdb47617272eb842488501acabb6bb2e65913fedf574"
    }
}
