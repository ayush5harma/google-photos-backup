package com.photosbackup.data

import android.content.ContentResolver
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.MediaStore
import com.photosbackup.domain.CaptureTime
import java.io.File

/** Gives a staged copy the time its photo was taken (CaptureTime has the why). */
object CaptureStamp {
    /**
     * When the photo at [uri] was taken, as its provider tells it, or null. Every column is
     * asked for because the kinds of address this app holds name different ones, and a provider
     * may refuse a column it does not know: the library's own rows have DATE_TAKEN and
     * DATE_MODIFIED, the photo picker's have DATE_TAKEN, a document's has last_modified.
     */
    fun millis(resolver: ContentResolver, uri: Uri, now: Long = System.currentTimeMillis()): Long? =
        runCatching {
                resolver.query(uri, null, null, null, null)?.use { cursor ->
                    if (!cursor.moveToFirst()) return@use null
                    fun column(name: String): Long? =
                        cursor.getColumnIndex(name).takeIf { it >= 0 && !cursor.isNull(it) }?.let(cursor::getLong)
                    CaptureTime.millis(
                        taken = column(MediaStore.MediaColumns.DATE_TAKEN),
                        documentModified = column(DocumentsContract.Document.COLUMN_LAST_MODIFIED),
                        modifiedSeconds = column(MediaStore.MediaColumns.DATE_MODIFIED),
                        now = now,
                    )
                }
            }
            .getOrNull()

    /** Stamps [copy]; a copy whose photo has no known time keeps the time it was made. */
    fun stamp(resolver: ContentResolver, uri: Uri, copy: File) {
        millis(resolver, uri)?.let(copy::setLastModified)
    }
}
