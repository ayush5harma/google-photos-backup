package com.photosbackup

import com.photosbackup.domain.AppVersion
import com.photosbackup.domain.UpdateCheck
import com.photosbackup.domain.UpdateChecker
import com.photosbackup.domain.UpdateDownload
import com.photosbackup.domain.UpdateException
import java.io.ByteArrayInputStream
import java.io.File
import java.security.MessageDigest
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class UpdateCheckerTest {
    @get:Rule val folder = TemporaryFolder()

    private val hex = "a".repeat(64)

    private fun apk(
        version: String,
        digest: String = "sha256:$hex",
        url: String = "https://github.com/ayush5harma/google-photos-backup/releases/download/v$version/Photos-Backup-$version-Android.apk",
        name: String = "Photos-Backup-$version-Android.apk",
    ) = """{"name":"$name","browser_download_url":"$url","digest":"$digest","size":1234}"""

    private fun release(
        tag: String,
        assets: List<String> = emptyList(),
        draft: Boolean = false,
        prerelease: Boolean = false,
        page: String = "https://github.com/ayush5harma/google-photos-backup/releases/tag/$tag",
    ) =
        """{"tag_name":"$tag","draft":$draft,"prerelease":$prerelease,"html_url":"$page","assets":[${assets.joinToString(",")}]}"""

    private fun check(running: String, vararg releases: String) =
        UpdateChecker({ "[${releases.joinToString(",")}]" }).check(running)

    @Test
    fun versionsCompareAsNumbers() {
        assertTrue(AppVersion.parse("0.10.0")!! > AppVersion.parse("0.9.9")!!)
        assertTrue(AppVersion.parse("1.0.0")!! > AppVersion.parse("0.99.99")!!)
        assertEquals(AppVersion.parse("0.6.4"), AppVersion.parse("0.6.4"))
        assertNull(AppVersion.parse("0.6"))
        assertNull(AppVersion.parse("0.6.4-preview.1"))
        assertNull(AppVersion.parse("v0.6.4"))
        assertNull(AppVersion.parse("0.6.x"))
    }

    @Test
    fun aNewerStableApkIsAnUpdate() {
        val result = check("0.6.4", release("v0.6.4", listOf(apk("0.6.4"))), release("v0.10.0", listOf(apk("0.10.0"))), release("v0.9.9", listOf(apk("0.9.9"))))
        result as UpdateCheck.Available
        assertEquals("0.10.0", result.version)
        assertEquals(hex, result.asset.sha256)
        assertEquals(1234L, result.asset.size)
        assertTrue(result.asset.url.contains("v0.10.0"))
        assertEquals("https://github.com/ayush5harma/google-photos-backup/releases/tag/v0.10.0", result.releasePage)
    }

    @Test
    fun theSameOrAnOlderVersionIsUpToDate() {
        assertEquals(UpdateCheck.UpToDate("0.6.4"), check("0.6.4", release("v0.6.4", listOf(apk("0.6.4")))))
        assertEquals(UpdateCheck.UpToDate("0.7.0"), check("0.7.0", release("v0.6.4", listOf(apk("0.6.4")))))
        assertEquals(UpdateCheck.UpToDate("0.6.4"), check("0.6.4"))
    }

    @Test
    fun draftsPreReleasesAndOddTagsAreIgnored() {
        val result =
            check(
                "0.6.4",
                release("v0.9.0", listOf(apk("0.9.0")), draft = true),
                release("v0.8.0", listOf(apk("0.8.0")), prerelease = true),
                release("v0.7.0-preview.1", listOf(apk("0.7.0"))),
                release("v0.6.5-ios-preview.1", listOf(apk("0.6.5"))),
                release("0.6.6", listOf(apk("0.6.6"))),
                release("v0.6", listOf(apk("0.6.0"))),
                release("v0.6.7.1", listOf(apk("0.6.7"))),
                release("v0.6.4", listOf(apk("0.6.4"))),
            )
        assertEquals(UpdateCheck.UpToDate("0.6.4"), result)
    }

    @Test
    fun aStableTagCarryingThePreReleaseFlagIsStillIgnored() {
        assertEquals(UpdateCheck.UpToDate("0.6.4"), check("0.6.4", release("v0.6.5", listOf(apk("0.6.5")), prerelease = true)))
    }

    @Test
    fun aNewerReleaseWithoutAnAndroidApkFallsBackToTheOneThatHasIt() {
        val desktopOnly = release("v0.7.0", listOf(apk("0.7.0", name = "Photos-Backup-0.7.0-macOS.dmg")))
        val result = check("0.6.4", desktopOnly, release("v0.6.5", listOf(apk("0.6.5"))), release("v0.6.4", listOf(apk("0.6.4"))))
        assertEquals("0.6.5", (result as UpdateCheck.Available).version)
    }

    @Test
    fun anApkNamedForAnotherVersionDoesNotCount() {
        val wrong = release("v0.7.0", listOf(apk("0.7.0", name = "Photos-Backup-0.6.9-Android.apk")))
        assertEquals(UpdateCheck.UpToDate("0.6.4"), check("0.6.4", wrong, release("v0.6.4", listOf(apk("0.6.4")))))
    }

    @Test
    fun whenDesktopIsAheadAndNoNewerApkExistsTheAppIsUpToDate() {
        val result = check("0.6.4", release("v0.7.0"), release("v0.6.4", listOf(apk("0.6.4"))))
        assertEquals(UpdateCheck.UpToDate("0.6.4"), result)
    }

    @Test
    fun aMalformedDigestIsRefusedWithThePageToOpenInstead() {
        val bad =
            listOf(
                "",
                "sha256:abc",
                "sha1:$hex",
                "sha256:${"g".repeat(64)}",
                "sha256:${hex}0",
                hex,
            )
        for (digest in bad) {
            val result = check("0.6.4", release("v0.6.5", listOf(apk("0.6.5", digest = digest))))
            result as UpdateCheck.NotCheckable
            assertEquals("0.6.5", result.version)
            assertEquals("https://github.com/ayush5harma/google-photos-backup/releases/tag/v0.6.5", result.releasePage)
        }
    }

    @Test
    fun anUppercaseDigestIsAcceptedAndNormalised() {
        val result = check("0.6.4", release("v0.6.5", listOf(apk("0.6.5", digest = "sha256:${"AB".repeat(32)}"))))
        assertEquals("ab".repeat(32), (result as UpdateCheck.Available).asset.sha256)
    }

    @Test
    fun anAddressThatIsNotHttpsOnGithubIsRefused() {
        val file = "Photos-Backup-0.6.5-Android.apk"
        val bad =
            listOf(
                "http://github.com/ayush5harma/google-photos-backup/releases/download/v0.6.5/$file",
                "https://example.com/$file",
                "https://github.com.evil.example/$file",
                "https://evil.example/github.com/$file",
                "https://user@github.com/ayush5harma/$file",
                "https://api.github.com/$file",
                "ftp://github.com/$file",
                "",
                "not a url",
            )
        for (url in bad)
            assertTrue(url, check("0.6.4", release("v0.6.5", listOf(apk("0.6.5", url = url)))) is UpdateCheck.NotCheckable)
    }

    @Test
    fun aReleasePageOutsideGithubFallsBackToTheTagPage() {
        val result = check("0.6.4", release("v0.6.5", listOf(apk("0.6.5", digest = "")), page = "https://example.com/x"))
        assertEquals("https://github.com/ayush5harma/google-photos-backup/releases/tag/v0.6.5", (result as UpdateCheck.NotCheckable).releasePage)
    }

    @Test
    fun unreadableAnswersAreReportedNotCrashed() {
        assertThrows(UpdateException::class.java) { UpdateChecker({ "not json" }).check("0.6.4") }
        assertThrows(UpdateException::class.java) { UpdateChecker({ """{"message":"rate limited"}""" }).check("0.6.4") }
        assertThrows(UpdateException::class.java) { check("0.6.4-debug") }
    }

    private fun sha(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    @Test
    fun aMatchingChecksumKeepsTheFileEvenInUpperCase() {
        val bytes = ByteArray(200_000) { it.toByte() }
        val target = File(folder.root, "ok.apk")
        val seen = mutableListOf<Long>()
        var verifying = false
        UpdateDownload.store(ByteArrayInputStream(bytes), target, sha(bytes).uppercase(), onProgress = { seen += it }, onVerifying = { verifying = true })
        assertTrue(target.exists())
        assertArrayEquals(bytes, target.readBytes())
        assertEquals(bytes.size.toLong(), seen.last())
        assertTrue(verifying)
    }

    @Test
    fun aChecksumMismatchDeletesTheFile() {
        val target = File(folder.root, "bad.apk")
        val error = assertThrows(UpdateException::class.java) {
            UpdateDownload.store(ByteArrayInputStream("tampered".toByteArray()), target, sha("original".toByteArray()))
        }
        assertFalse(target.exists())
        assertTrue(error.message!!.contains("checksum"))
    }

    @Test
    fun aDownloadOverTheSizeCapIsStoppedAndDeleted() {
        val target = File(folder.root, "big.apk")
        val bytes = ByteArray(1000)
        assertThrows(UpdateException::class.java) {
            UpdateDownload.store(ByteArrayInputStream(bytes), target, sha(bytes), cap = 999)
        }
        assertFalse(target.exists())
    }

    @Test
    fun aBrokenConnectionDeletesThePartialFile() {
        val target = File(folder.root, "cut.apk")
        val broken = object : java.io.InputStream() {
            var served = 0
            override fun read() = error("unused")
            override fun read(b: ByteArray, off: Int, len: Int): Int {
                if (served > 0) throw java.io.IOException("connection reset")
                served = len
                return len
            }
        }
        assertThrows(java.io.IOException::class.java) { UpdateDownload.store(broken, target, hex) }
        assertFalse(target.exists())
    }
}
