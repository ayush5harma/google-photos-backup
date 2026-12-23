package com.photosbackup

import android.graphics.Bitmap
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.work.testing.TestWorkerBuilder
import androidx.work.workDataOf
import com.photosbackup.data.*
import java.io.File
import java.util.concurrent.Executors
import kotlinx.coroutines.launch
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class QueueSmokeTest {
    private val context = ApplicationProvider.getApplicationContext<android.content.Context>()

    private fun Store.reset() {
        state.value.accounts.forEach { remove(it.id) }
        update { BackupState() }
    }

    private fun runFixture(mode: String): ItemRecord {
        val store = Store.get(context)
        store.reset()
        store.connect("Email=synthetic%40example.test&Token=synthetic-test-only")
        val fixture = File(context.cacheDir, "synthetic.png")
        Bitmap.createBitmap(2, 2, Bitmap.Config.ARGB_8888).also { bitmap ->
            fixture.outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
            bitmap.recycle()
        }
        val item = MediaItem("synthetic-id", Uri.fromFile(fixture).toString(), "synthetic.png")
        store.update { it.copy(items = listOf(item)) }
        val generation = store.state.value.generation
        val executor = Executors.newSingleThreadExecutor()
        try {
            val worker =
                TestWorkerBuilder<DebugBackupWorker>(
                        context,
                        executor,
                        workDataOf(
                            "generation" to generation,
                            "selection" to arrayOf(item.id),
                            "fixture" to mode,
                        ),
                    )
                    .build()
            worker.doWork()
            return store.state.value.items.single().record("synthetic@example.test")
        } finally {
            executor.shutdownNow()
            fixture.delete()
        }
    }

    @Test
    fun successRequiresKeyAndCleansStaging() {
        val record = runFixture("success")
        assertEquals("synthetic-media-key", record.key)
        assertEquals("Backed up", record.status)
        assertTrue(context.cacheDir.listFiles().orEmpty().none { it.name.startsWith("upload-") })
    }

    @Test
    fun aBatchConfirmsEveryItemAndSendsDuplicateBytesOnce() {
        val store = Store.get(context)
        store.reset()
        store.connect("Email=synthetic%40example.test&Token=synthetic-test-only")
        // Distinct sizes give distinct bytes; the last row is the first one's bytes again.
        val fixtures = (1..3).map { side ->
            File(context.cacheDir, "synthetic-$side.png").also { file ->
                Bitmap.createBitmap(side + 1, side + 1, Bitmap.Config.ARGB_8888).also { bitmap ->
                    file.outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
                    bitmap.recycle()
                }
            }
        }
        val copy = File(context.cacheDir, "synthetic-copy.png").also { fixtures[0].copyTo(it, overwrite = true) }
        val items = (fixtures + copy).mapIndexed { index, file ->
            MediaItem("synthetic-$index", Uri.fromFile(file).toString(), file.name)
        }
        store.update { it.copy(items = items) }
        val executor = Executors.newSingleThreadExecutor()
        try {
            TestWorkerBuilder<DebugBackupWorker>(
                    context,
                    executor,
                    workDataOf(
                        "generation" to store.state.value.generation,
                        "selection" to items.map { it.id }.toTypedArray(),
                        "fixture" to "success",
                    ),
                )
                .build()
                .doWork()
            val rows = store.state.value.items.associateBy { it.id }
            val account = "synthetic@example.test"
            items.forEach { assertEquals("synthetic-media-key", rows.getValue(it.id).record(account).key) }
            assertEquals("Already backed up", rows.getValue("synthetic-3").record(account).status)
            assertTrue(context.cacheDir.listFiles().orEmpty().none { it.name.startsWith("upload-") })
        } finally {
            executor.shutdownNow()
            (fixtures + copy).forEach { it.delete() }
        }
    }

    @Test
    fun everyIncludedAccountConfirmsFromOneStaging() {
        val store = Store.get(context)
        store.reset()
        store.connect("Email=first%40example.test&Token=synthetic")
        store.connect("Email=second%40example.test&Token=synthetic")
        store.include("second@example.test", true)
        val fixture = File(context.cacheDir, "synthetic-two-accounts.png")
        Bitmap.createBitmap(2, 2, Bitmap.Config.ARGB_8888).also { bitmap ->
            fixture.outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
            bitmap.recycle()
        }
        store.update {
            it.copy(items = listOf(MediaItem("synthetic-id", Uri.fromFile(fixture).toString(), "synthetic.png")))
        }
        val executor = Executors.newSingleThreadExecutor()
        try {
            TestWorkerBuilder<DebugBackupWorker>(
                    context,
                    executor,
                    workDataOf(
                        "generation" to store.state.value.generation,
                        "selection" to arrayOf("synthetic-id"),
                        "fixture" to "success",
                    ),
                )
                .build()
                .doWork()
            val item = store.state.value.items.single()
            assertEquals("synthetic-media-key", item.record("first@example.test").key)
            assertEquals("synthetic-media-key", item.record("second@example.test").key)
            assertTrue(context.cacheDir.listFiles().orEmpty().none { it.name.startsWith("upload-") })
        } finally {
            executor.shutdownNow()
            fixture.delete()
        }
    }

    @Test
    fun failureNeverConfirms() {
        assertEquals("", runFixture("failure").key)
    }

    @Test
    fun cancellationNeverConfirms() {
        assertEquals("", runFixture("cancel").key)
    }

    @Test
    fun staleAccountCallbackCannotConfirmNewAccount() {
        val store = Store.get(context)
        store.reset()
        store.connect("Email=first%40example.test&Token=synthetic")
        val generation = store.state.value.generation
        store.connect("Email=second%40example.test&Token=synthetic")
        store.update {
            it.copy(items = listOf(MediaItem("same-id", "file:///synthetic", "synthetic.png")))
        }
        EventListener(store, "first@example.test", "same-id", generation)
            .event(JSONObject().put("type", "item").put("media_key", "stale-run").toString())
        assertTrue(store.state.value.items.single().records.isEmpty())
    }

    @Test
    fun interruptedAccountPersistenceLeavesTheExistingAccountAsItWas() {
        val store = Store.get(context)
        store.reset()
        store.connect("Email=first%40example.test&Token=synthetic-first")
        val generation = store.state.value.generation
        val queue = File(context.noBackupFilesDir, "queue.json.new")
        queue.deleteRecursively()
        assertTrue(queue.mkdir())
        File(queue, "blocker").writeText("synthetic persistence failure")
        try {
            assertTrue(
                runCatching { store.connect("Email=second%40example.test&Token=synthetic-second") }
                    .isFailure
            )
            assertEquals(listOf("first@example.test"), store.state.value.accounts.map { it.id })
            assertEquals(
                "Email=first%40example.test&Token=synthetic-first",
                store.auth(generation, "first@example.test"),
            )
        } finally {
            queue.deleteRecursively()
            store.reset()
        }
    }

    @Test
    fun accountConnectionAndBackupAreMutuallyExclusive() {
        val store = Store.get(context)
        store.reset()
        store.update { it.copy(running = true) }
        assertFalse(store.beginConnection())
        assertTrue(
            runCatching { store.connect("Email=other%40example.test&Token=synthetic") }.isFailure
        )
        store.update { it.copy(running = false) }
        assertTrue(store.beginConnection())
        BackupWorker.start(context)
        assertFalse(store.state.value.running)
        store.endConnection()
    }

    @Test
    fun embeddedGpmcImportsWithoutNetwork() {
        val python = com.chaquo.python.Python.getInstance()
        assertNotNull(python.getModule("gpmc").get("Client"))
        assertNotNull(python.getModule("requests"))
        assertNotNull(python.getModule("blackboxprotobuf"))
        assertNotNull(python.getModule("rich"))
    }

    @Test
    fun cancelledValidationReleasesAccountReservation() =
        kotlinx.coroutines.runBlocking {
            val store = Store.get(context)
            store.reset()
            val validation =
                launch(start = kotlinx.coroutines.CoroutineStart.UNDISPATCHED) {
                    store.connectValidated("synthetic") { kotlinx.coroutines.awaitCancellation() }
                }
            assertTrue(store.state.value.connecting)
            validation.cancel()
            validation.join()
            assertFalse(store.state.value.connecting)
            assertTrue(store.state.value.accounts.isEmpty())
        }

    @Test
    fun albumFailureKeepsConfirmedMediaForMembershipRetry() {
        val store = Store.get(context)
        store.reset()
        store.connect("Email=album%40example.test&Token=synthetic")
        val item = MediaItem(
            "album-item", "file:///synthetic", "synthetic.png", albumName = "Camera",
            records = mapOf("album@example.test" to ItemRecord(key = "confirmed-key", membership = "Adding to album")),
        )
        store.update { it.copy(items = listOf(item)) }
        AlbumListener(store, "album@example.test", mapOf(item.id to "confirmed-key"), store.state.value.generation, item.albumFolder)
            .event(JSONObject().put("type", "album_failed").toString())
        val retry = store.state.value.items.single().record("album@example.test")
        assertEquals("confirmed-key", retry.key)
        assertEquals("Album retry needed", retry.membership)
    }

    @Test
    fun albumAcknowledgementPersistsExactRemoteId() {
        val store = Store.get(context)
        store.reset()
        store.connect("Email=album%40example.test&Token=synthetic")
        val item = MediaItem(
            "album-item", "file:///synthetic", "synthetic.png", albumName = "Camera",
            records = mapOf("album@example.test" to ItemRecord(key = "confirmed-key", membership = "Adding to album")),
        )
        store.update { it.copy(items = listOf(item)) }
        AlbumListener(store, "album@example.test", mapOf(item.id to "confirmed-key"), store.state.value.generation, item.albumFolder)
            .event(JSONObject().put("type", "album").put("album_id", "remote-album-42").toString())
        val confirmed = store.state.value.items.single().record("album@example.test")
        assertEquals("confirmed-key", confirmed.key)
        assertEquals("remote-album-42", confirmed.albumId)
        assertEquals("Added", confirmed.membership)
    }

    @Test
    fun sameNamedBucketsKeepSeparateQueues() {
        val store = Store.get(context)
        store.reset()
        store.connect("Email=folders%40example.test&Token=synthetic")
        val generation = store.state.value.generation
        store.replaceFolderFor(
            generation,
            DeviceFolder("external:camera", "Camera", 1),
            listOf(DeviceMedia("external:1", "content://media/1", "one.jpg")),
        )
        store.replaceFolderFor(
            generation,
            DeviceFolder("external:shared-camera", "Camera", 1),
            listOf(DeviceMedia("external:2", "content://media/2", "two.jpg")),
        )
        assertEquals(setOf("external:camera", "external:shared-camera"), store.state.value.items.map { it.folderId }.toSet())
    }

    @Test
    fun staleFolderQueryCannotPopulateNewAccount() {
        val store = Store.get(context)
        store.reset()
        store.connect("Email=first%40example.test&Token=synthetic")
        val oldGeneration = store.state.value.generation
        store.connect("Email=second%40example.test&Token=synthetic")
        store.replaceFolderFor(
            oldGeneration,
            DeviceFolder("external:camera", "Camera", 1),
            listOf(DeviceMedia("external:1", "content://media/1", "one.jpg")),
        )
        assertTrue(store.state.value.items.isEmpty())
    }

    @Test
    fun interruptedNameCreationNeverAutomaticallyRetries() {
        val store = Store.get(context)
        store.reset()
        store.connect("Email=album%40example.test&Token=synthetic")
        val item = MediaItem(
            "uncertain-album", "file:///synthetic", "synthetic.png", albumName = "Camera",
            folderId = "external:camera",
            records = mapOf(
                "album@example.test" to ItemRecord(
                    key = "confirmed-key", membership = "Remote album creation needs review",
                ),
            ),
        )
        store.update {
            it.copy(items = listOf(item), albums = listOf(FolderAlbum("album@example.test", "external:camera")))
        }
        val executor = Executors.newSingleThreadExecutor()
        try {
            TestWorkerBuilder<DebugBackupWorker>(
                    context, executor,
                    workDataOf("generation" to store.state.value.generation, "selection" to arrayOf(item.id)),
                ).build().doWork()
        } finally { executor.shutdownNow() }
        val result = store.state.value.items.single().record("album@example.test")
        assertEquals("confirmed-key", result.key)
        assertEquals("", result.albumId)
        assertEquals("Remote album creation needs review", result.membership)
    }

    @Test
    fun userCanExplicitlyRecoverUncertainAlbumCreationButNotAcknowledgedAlbum() {
        val store = Store.get(context)
        store.reset()
        store.connect("Email=album%40example.test&Token=synthetic")
        val account = "album@example.test"
        val uncertain = MediaItem(
            "uncertain", "file:///one", "one.png", albumName = "Camera", folderId = "external:camera",
            records = mapOf(
                account to ItemRecord(
                    key = "key-one",
                    membership = "Remote album creation needs review",
                ),
            ),
        )
        val acknowledged = MediaItem(
            "acknowledged", "file:///two", "two.png", albumName = "Camera", folderId = "external:camera",
            records = mapOf(
                account to ItemRecord(
                    key = "key-two", albumId = "known-google-id",
                    membership = "Added",
                ),
            ),
        )
        store.update {
            it.copy(items = listOf(uncertain, acknowledged), albums = listOf(FolderAlbum(account, "external:camera")))
        }
        assertTrue(store.confirmAlbumCreateRetry(account, "external:camera"))
        val recovered = store.state.value.items.first { it.id == "uncertain" }.record(account)
        assertEquals("Pending album", recovered.membership)
        val known = store.state.value.items.first { it.id == "acknowledged" }.record(account)
        assertEquals("known-google-id", known.albumId)
        assertEquals("Added", known.membership)
        assertFalse(store.confirmAlbumCreateRetry(account, "external:unknown"))
    }
}
