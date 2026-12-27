package com.photosbackup.domain

/**
 * The time a staged copy is stamped with before it is uploaded.
 *
 * gpmc sends the uploaded file's modification time as the photo's time, and Google files a
 * photo under it whenever the file carries no capture time of its own (a screenshot, a picture
 * saved from a chat, some videos). The copy this app uploads is made a moment earlier, so
 * unstamped it filed every such photo under the day of the backup (issue #118, 2026-12-27).
 * The Mac stamps its exports the same way (AssetExporter.swift).
 */
object CaptureTime {
    /** A camera clock a day ahead is still believed; anything later is a wrong clock. */
    private const val FUTURE_SLACK_MILLIS = 24 * 60 * 60 * 1000L

    /**
     * 1 January 1971. Seconds handed over as milliseconds land in January 1970, as does a file
     * whose time was never set; a scanned print dated 1975 is a real day (review, 2026-12-27).
     */
    private const val EARLIEST_MILLIS = 365 * 24 * 60 * 60 * 1000L

    /**
     * The first of these the device knows that is neither in the clock's first year nor in the
     * future, in milliseconds:
     * when the photo was taken ([taken], MediaStore's DATE_TAKEN), when a document was last
     * changed ([documentModified], DocumentsContract's last_modified), when the library saw the
     * file last change ([modifiedSeconds], MediaStore's DATE_MODIFIED). Null when none is known:
     * the copy then keeps the time it was made, as before.
     */
    fun millis(taken: Long?, documentModified: Long?, modifiedSeconds: Long?, now: Long): Long? =
        sequenceOf(taken, documentModified, modifiedSeconds?.let { it * 1000 })
            .filterNotNull()
            .firstOrNull { it >= EARLIEST_MILLIS && it <= now + FUTURE_SLACK_MILLIS }
}
