package com.photosbackup.domain

import java.io.File
import java.io.IOException

/**
 * The app's updates folder. It may hold a part file with its record, from which a download goes
 * on, and the verified APK, kept until it is installed so that a dismissed or unshown install
 * screen does not cost the download again. Both go when a check finds another release, and after
 * seven days untouched.
 */
class UpdateFiles(private val dir: File) {
    val part get() = File(dir, "download.part")
    val record get() = File(dir, "download.json")

    /** Only a file that passed the checksum gets this name. */
    fun apk(version: String) = File(dir, "Photos-Backup-$version-Android.apk")

    fun fetch(
        download: SegmentedDownload,
        version: String,
        asset: UpdateAsset,
        stopped: () -> Boolean = { false },
        onProgress: (bytes: Long) -> Unit = {},
        onVerifying: () -> Unit = {},
    ): File {
        dir.mkdirs()
        download.run(part, record, asset.sha256, asset.size, stopped, onProgress, onVerifying)
        val apk = apk(version)
        if (!part.renameTo(apk)) throw IOException("The update could not be saved.")
        record.delete()
        return apk
    }

    /** The APK an earlier download left, hashed again; one that no longer matches is deleted. */
    fun verified(version: String, asset: UpdateAsset): File? {
        val apk = apk(version)
        if (!apk.isFile) return null
        val matches = runCatching { UpdateDownload.sha256(apk).equals(asset.sha256, ignoreCase = true) }
        if (matches.getOrDefault(false)) return apk
        apk.delete()
        return null
    }

    /** What a new download of [asset] would not have to ask for again. */
    fun resumableBytes(asset: UpdateAsset): Long =
        DownloadRecord.load(record, part, asset.sha256, asset.size)?.sum() ?: 0

    fun failure(message: String, asset: UpdateAsset) =
        if (resumableBytes(asset) > 0) "$message Tap Update to continue where it stopped." else message

    /** After a check: keeps what belongs to the release it found, and nothing when it found none. */
    fun keepOnly(version: String?, asset: UpdateAsset?) {
        val keep = mutableSetOf<String>()
        if (version != null && asset != null) {
            keep += apk(version).name
            if (DownloadRecord.load(record, part, asset.sha256, asset.size) != null) {
                keep += part.name
                keep += record.name
            }
        }
        dir.listFiles()?.filter { it.name !in keep }?.forEach { it.deleteRecursively() }
    }

    fun sweep(now: Long) {
        dir.listFiles()?.filter { now - it.lastModified() > KEPT_MILLIS }?.forEach { it.deleteRecursively() }
    }

    private companion object {
        const val KEPT_MILLIS = 7 * 24 * 60 * 60 * 1000L
    }
}
