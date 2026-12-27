package com.photosbackup

import android.content.ContentUris
import android.content.ContentValues
import android.graphics.Bitmap
import android.media.MediaScannerConnection
import android.net.Uri
import android.provider.MediaStore
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.photosbackup.data.CaptureStamp
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Issue #118 against the device's real photo library: a picture with no capture time inside it
 * (a PNG, as a screenshot is), last changed years ago, must reach the upload as a copy that
 * carries that old time, not the moment it was copied.
 */
@RunWith(AndroidJUnit4::class)
class CaptureStampTest {
    private val context = ApplicationProvider.getApplicationContext<android.content.Context>()
    private val resolver = context.contentResolver
    private val old = 1_500_000_000_000L // 14 July 2017
    private var inserted: Uri? = null

    @After
    fun remove() {
        inserted?.let { resolver.delete(it, null, null) }
    }

    @Test
    fun aCopyOfAnOldPictureCarriesItsTime() {
        val uri =
            requireNotNull(
                resolver.insert(
                    MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY),
                    ContentValues().apply {
                        put(MediaStore.MediaColumns.DISPLAY_NAME, "photos-backup-118-${System.nanoTime()}.png")
                        put(MediaStore.MediaColumns.MIME_TYPE, "image/png")
                    },
                )
            )
        inserted = uri
        resolver.openOutputStream(uri).use { out ->
            Bitmap.createBitmap(2, 2, Bitmap.Config.ARGB_8888).compress(Bitmap.CompressFormat.PNG, 100, requireNotNull(out))
        }
        val path =
            resolver.query(uri, arrayOf(MediaStore.MediaColumns.DATA), null, null, null)!!.use {
                it.moveToFirst()
                it.getString(0)
            }
        assertTrue("the device let the file's time be set", File(path).setLastModified(old))
        val scanned = CountDownLatch(1)
        MediaScannerConnection.scanFile(context, arrayOf(path), null) { _, _ -> scanned.countDown() }
        assertTrue("the library rescanned the file", scanned.await(30, TimeUnit.SECONDS))

        // The app keeps the address DeviceLibrary builds: a row of the Files collection.
        val listed = ContentUris.withAppendedId(MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL), ContentUris.parseId(uri))
        val known = CaptureStamp.millis(resolver, listed)
        assertNotNull("the library knows a time for the picture", known)
        assertEquals(old / 1000, known!! / 1000)

        val copy = File.createTempFile("upload-", ".png", context.cacheDir)
        try {
            resolver.openInputStream(listed)!!.use { input -> copy.outputStream().use { input.copyTo(it) } }
            assertTrue("a fresh copy starts at the present", copy.lastModified() > old + 1000)
            CaptureStamp.stamp(resolver, listed, copy)
            // gpmc sends int(st_mtime): whole seconds.
            assertEquals(old / 1000, copy.lastModified() / 1000)
        } finally {
            copy.delete()
        }
    }
}
