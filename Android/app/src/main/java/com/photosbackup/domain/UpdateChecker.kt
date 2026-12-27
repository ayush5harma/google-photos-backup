package com.photosbackup.domain

import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.URI
import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject

/** Three numeric parts, compared as numbers: 0.10.0 is newer than 0.9.9. */
data class AppVersion(val major: Int, val minor: Int, val patch: Int) : Comparable<AppVersion> {
    override fun compareTo(other: AppVersion) =
        compareValuesBy(this, other, AppVersion::major, AppVersion::minor, AppVersion::patch)

    override fun toString() = "$major.$minor.$patch"

    companion object {
        private val shape = Regex("""(\d{1,6})\.(\d{1,6})\.(\d{1,6})""")

        fun parse(text: String): AppVersion? =
            shape.matchEntire(text)?.destructured?.let { (a, b, c) ->
                AppVersion(a.toInt(), b.toInt(), c.toInt())
            }
    }
}

/** An APK that passed the URL and digest checks, so it can be downloaded and verified. */
data class UpdateAsset(val url: String, val sha256: String, val size: Long)

sealed interface UpdateCheck {
    data class UpToDate(val version: String) : UpdateCheck

    /** A newer APK exists, whether or not it can be downloaded here. */
    sealed interface Newer : UpdateCheck {
        val version: String
        val releasePage: String
        val notes: WhatsNew
        /** The page with what [notes] shows: the list of all releases once they are cut. */
        val notesPage: String
            get() = if (notes.cut) "https://github.com/${UpdateChecker.REPOSITORY}/releases" else releasePage
    }

    data class Available(
        override val version: String,
        val asset: UpdateAsset,
        override val releasePage: String,
        override val notes: WhatsNew = WhatsNew(),
    ) : Newer

    /** A newer APK exists but GitHub gave no address or checksum that can be trusted. */
    data class NotCheckable(
        override val version: String,
        override val releasePage: String,
        override val notes: WhatsNew = WhatsNew(),
    ) : Newer
}

/** [final] when asking again cannot help: a refusal, or an answer that must not be used. */
class UpdateException(message: String, cause: Throwable? = null, val final: Boolean = false) :
    IOException(message, cause)

/**
 * Reads GitHub's release list and decides whether a newer Android APK exists.
 *
 * Only exact `v<major>.<minor>.<patch>` stable releases count. Previews use
 * other tag shapes or the pre-release flag, and the iOS preview tags look like
 * `v0.6.4-ios-preview.1`, so a pattern match is safer than reading the flags
 * alone. Android's version can lag the desktop's, so a stable release without
 * an Android APK is skipped, not reported.
 */
class UpdateChecker(
    private val fetchReleases: () -> String,
    private val repository: String = REPOSITORY,
) {
    fun check(running: String): UpdateCheck {
        val current =
            AppVersion.parse(running) ?: throw UpdateException("This version of the app has no number to compare.")
        val releases =
            try {
                parse(fetchReleases())
            } catch (error: org.json.JSONException) {
                throw UpdateException("GitHub's answer could not be read.", error)
            }
        val newest = releases.firstOrNull { it.apkName in it.assetNames } ?: return UpdateCheck.UpToDate(running)
        if (newest.version <= current) return UpdateCheck.UpToDate(running)
        // What the update brings (2026-12-27): after the running version, up to the one offered.
        val brought = releases.filter { it.version > current && it.version <= newest.version }
        val notes = WhatsNew.of(brought.map { ReleaseNote(it.version.toString(), it.date, it.notes) })
        val asset = newest.assets.first { it.name == newest.apkName }
        val page = releasePage(newest)
        val checked = checkedAsset(asset)
        return if (checked == null) UpdateCheck.NotCheckable(newest.version.toString(), page, notes)
        else UpdateCheck.Available(newest.version.toString(), checked, page, notes)
    }

    private class Asset(val name: String, val url: String, val digest: String, val size: Long)

    private class Release(
        val version: AppVersion,
        val tag: String,
        val page: String,
        val assets: List<Asset>,
        val date: String,
        val notes: String,
    ) {
        val apkName = "Photos-Backup-$version-Android.apk"
        val assetNames get() = assets.map { it.name }
    }

    private fun parse(json: String): List<Release> {
        val list = JSONArray(json)
        return (0 until list.length())
            .map { list.getJSONObject(it) }
            .filter { !it.optBoolean("draft") && !it.optBoolean("prerelease") }
            .mapNotNull { release ->
                val tag = release.optString("tag_name")
                if (!tag.startsWith("v")) return@mapNotNull null
                val version = AppVersion.parse(tag.drop(1)) ?: return@mapNotNull null
                val assets = release.optJSONArray("assets") ?: JSONArray()
                Release(
                    version,
                    tag,
                    release.optString("html_url"),
                    (0 until assets.length()).map { assets.getJSONObject(it).asset() },
                    release.text("published_at").take(10).takeIf { it.matches(DATE) }.orEmpty(),
                    release.text("body").replace("\r\n", "\n").trim(),
                )
            }
            .sortedByDescending { it.version }
    }

    /** Android's org.json reads a null as the word "null". */
    private fun JSONObject.text(key: String) = if (isNull(key)) "" else optString(key)

    private fun JSONObject.asset() =
        Asset(
            optString("name"),
            optString("browser_download_url"),
            optString("digest"),
            optLong("size", -1),
        )

    private fun releasePage(release: Release) =
        release.page.takeIf { githubHttps(it) } ?: "https://github.com/$repository/releases/tag/${release.tag}"

    private fun checkedAsset(asset: Asset): UpdateAsset? {
        val digest = asset.digest.lowercase()
        if (!githubHttps(asset.url) || !digest.matches(DIGEST)) return null
        return UpdateAsset(asset.url, digest.removePrefix("sha256:"), asset.size)
    }

    private fun githubHttps(value: String) =
        runCatching {
                val u = URI(value)
                u.scheme == "https" && u.host == "github.com" && u.userInfo == null &&
                    (u.port == -1 || u.port == 443)
            }
            .getOrDefault(false)

    companion object {
        const val REPOSITORY = "ayush5harma/google-photos-backup"
        const val RELEASES_URL = "https://api.github.com/repos/$REPOSITORY/releases?per_page=30"
        private val DIGEST = Regex("""sha256:[0-9a-f]{64}""")
        private val DATE = Regex("""\d{4}-\d{2}-\d{2}""")
    }
}

/** Streams an APK to disk and keeps it only if it is the file GitHub lists. */
object UpdateDownload {
    const val SIZE_CAP = 300L * 1024 * 1024
    const val MISMATCH = "The download does not match the checksum GitHub lists, so it was discarded."

    /** The SHA-256 of [input], hashed as it goes to [out] where there is one. */
    fun copyAndHash(input: InputStream, out: OutputStream? = null): String {
        val digest = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(64 * 1024)
        while (true) {
            val n = input.read(buffer)
            if (n < 0) break
            digest.update(buffer, 0, n)
            out?.write(buffer, 0, n)
        }
        return digest.digest().hex()
    }

    fun sha256(file: File): String = file.inputStream().use { copyAndHash(it) }

    private fun ByteArray.hex() = joinToString("") { "%02x".format(it) }

    /**
     * Writes [input] to [target] and checks its SHA-256 against [expectedSha256]
     * (case-insensitive). On any failure the partial or mismatched file is
     * deleted so an unchecked APK is never left where the installer could take it.
     */
    fun store(
        input: InputStream,
        target: File,
        expectedSha256: String,
        cap: Long = SIZE_CAP,
        onProgress: (bytes: Long) -> Unit = {},
        onVerifying: () -> Unit = {},
    ) {
        val digest = MessageDigest.getInstance("SHA-256")
        try {
            var total = 0L
            target.outputStream().use { out ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val n = input.read(buffer)
                    if (n < 0) break
                    total += n
                    if (total > cap) throw UpdateException("The update is larger than this app accepts.")
                    digest.update(buffer, 0, n)
                    out.write(buffer, 0, n)
                    onProgress(total)
                }
            }
            onVerifying()
            val actual = digest.digest().hex()
            if (!actual.equals(expectedSha256, ignoreCase = true))
                throw UpdateException(MISMATCH)
        } catch (error: Throwable) {
            target.delete()
            throw error
        }
    }
}
