package com.photosbackup

import com.photosbackup.domain.SegmentedDownload
import com.photosbackup.domain.UpdateAsset
import com.photosbackup.domain.UpdateException
import com.photosbackup.domain.UpdateFiles
import java.io.File
import java.io.IOException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

private const val MIB = 1 shl 20
private const val DAY = 24 * 60 * 60 * 1000L

class UpdateFilesTest {
    @get:Rule val folder = TemporaryFolder()

    private val files by lazy { UpdateFiles(File(folder.root, "updates")) }
    private val host = FakeHost(content(2 * MIB))
    private val asset = UpdateAsset("https://github.com/a.apk", sha256(host.file), host.file.size.toLong())
    private val other = asset.copy(sha256 = "0".repeat(64))

    private fun fetch(of: UpdateAsset = asset) = files.fetch(SegmentedDownload(host, retryWait = { 0 }), "0.13.0", of)

    /** The first half arrives, the second never does. */
    private fun breakOff() {
        val first = CountDownLatch(1)
        host.answer = { _, range ->
            if (range!!.first == 0L) host.part(range, host.honest(range).body) { first.countDown() }
            else {
                // The first half is on disk before the second gives up and stops the download.
                check(first.await(20, TimeUnit.SECONDS))
                throw IOException("unreachable")
            }
        }
        assertThrows(IOException::class.java) { fetch() }
        host.answer = { _, _ -> null }
        host.asked.clear()
    }

    private fun names() = File(folder.root, "updates").list().orEmpty().toSortedSet()

    @Test
    fun aFinishedDownloadBecomesTheApkAndNothingElseIsLeft() {
        val apk = fetch()

        assertEquals("Photos-Backup-0.13.0-Android.apk", apk.name)
        assertArrayEquals(host.file, apk.readBytes())
        assertEquals(sortedSetOf(apk.name), names())
        assertEquals(apk, files.verified("0.13.0", asset))
    }

    @Test
    fun aFailedDownloadSaysItCanGoOnOnlyWhenSomethingWasKept() {
        assertEquals("It broke.", files.failure("It broke.", asset))

        breakOff()

        assertEquals(MIB.toLong(), files.resumableBytes(asset))
        assertEquals(0, files.resumableBytes(other))
        assertEquals("It broke. Tap Update to continue where it stopped.", files.failure("It broke.", asset))
    }

    @Test
    fun aDownloadThatFailedTheChecksumLeavesNothing() {
        assertThrows(UpdateException::class.java) { fetch(other) }

        assertEquals(sortedSetOf<String>(), names())
        assertEquals("It broke.", files.failure("It broke.", other))
    }

    @Test
    fun aKeptApkThatNoLongerMatchesIsDiscarded() {
        assertNull(files.verified("0.13.0", asset))
        fetch().appendBytes(byteArrayOf(1))

        assertNull(files.verified("0.13.0", asset))
        assertEquals(sortedSetOf<String>(), names())
    }

    @Test
    fun aCheckKeepsWhatBelongsToTheReleaseItFound() {
        breakOff()
        files.apk("0.13.0").writeBytes(host.file)
        files.apk("0.12.0").writeText("an earlier release")
        File(folder.root, "updates/stray").writeText("x")

        files.keepOnly("0.13.0", asset)

        assertEquals(sortedSetOf("download.json", "download.part", "Photos-Backup-0.13.0-Android.apk"), names())
    }

    @Test
    fun aCheckThatFindsAnotherFileOrNothingRemovesTheRest() {
        breakOff()
        files.apk("0.13.0").writeBytes(host.file)

        files.keepOnly("0.14.0", other)
        assertEquals(sortedSetOf<String>(), names())

        breakOff()
        files.keepOnly(null, null)
        assertEquals(sortedSetOf<String>(), names())
    }

    @Test
    fun whatIsOlderThanSevenDaysIsRemoved() {
        breakOff()
        files.apk("0.13.0").writeBytes(host.file)
        val now = System.currentTimeMillis()

        files.sweep(now + 6 * DAY)
        assertEquals(3, names().size)

        files.sweep(now + 8 * DAY)
        assertEquals(sortedSetOf<String>(), names())
    }

    @Test
    fun noFolderIsNothingToDo() {
        files.sweep(System.currentTimeMillis())
        files.keepOnly(null, null)
        assertNull(files.verified("0.13.0", asset))
        assertEquals(0, files.resumableBytes(asset))
    }
}
