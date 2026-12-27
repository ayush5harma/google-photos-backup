package com.photosbackup

import com.photosbackup.data.UpdateNetwork
import com.photosbackup.domain.DownloadResponse
import com.photosbackup.domain.DownloadSource
import com.photosbackup.domain.SegmentedDownload
import com.photosbackup.domain.UpdateAsset
import com.photosbackup.domain.UpdateDownload
import com.photosbackup.domain.UpdateFiles
import java.io.FilterInputStream
import java.io.IOException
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
 * Downloads a released APK (49 MB) with the app's own network code, logs each request, goes on
 * from what was kept after a failure as a tap on Update would, and prints the speed. The JVM
 * tries only the first address of a name where Android tries each, so a connect failure can
 * repeat here that a phone would get past: on 2026-12-27 one of the download host's four
 * addresses never connected from the owner's link and a second failed now and then, and all
 * three runs that day ended in connect timeouts.
 */
class UpdateDownloadLiveTest {
    @get:Rule val folder = TemporaryFolder()

    private val began = System.nanoTime()

    private fun seconds() = (System.nanoTime() - began) / 1e9

    private fun log(line: String) = println("%6.1f s  %s".format(seconds(), line))

    private val logged = DownloadSource { range ->
        val real = UpdateNetwork.source(URL)
        val response =
            try {
                real.open(range)
            } catch (error: IOException) {
                log("$range: no answer: ${error.message}")
                throw error
            }
        log("$range: answered ${response.status}")
        var got = 0L
        val body =
            object : FilterInputStream(response.body) {
                override fun read(b: ByteArray, off: Int, len: Int) =
                    super.read(b, off, len).also { if (it > 0) got += it }
            }
        DownloadResponse(response.status, response.contentRange, response.length, body) {
            log("$range: closed with $got bytes")
            response.close()
        }
    }

    @Test
    fun aReleasedApkDownloadsAndMatchesItsChecksum() {
        assumeTrue(System.getenv("UPDATE_DOWNLOAD_LIVE") == "1")
        val files = UpdateFiles(folder.root)
        val asset = UpdateAsset(URL, SHA256, SIZE)
        fun fetch() = files.fetch(SegmentedDownload(logged), "0.12.0", asset)

        var tap = 1
        var apk = runCatching { fetch() }
        while (apk.isFailure && tap < TAPS) {
            log("try $tap failed: ${apk.exceptionOrNull()?.message}; ${files.resumableBytes(asset)} bytes kept")
            tap++
            apk = runCatching { fetch() }
        }

        val file = apk.getOrThrow()
        log("%d bytes in %d tries: %.0f bytes per second".format(file.length(), tap, file.length() / seconds()))
        assertEquals(SHA256, UpdateDownload.sha256(file))
    }

    private companion object {
        const val URL =
            "https://github.com/ayush5harma/google-photos-backup/releases/download/v0.12.0/Photos-Backup-0.12.0-Android.apk"
        const val SIZE = 49_468_368L
        const val SHA256 = "4fa7ca5824a8028e74c2fdb47617272eb842488501acabb6bb2e65913fedf574"
        const val TAPS = 3
    }
}
