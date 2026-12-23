package com.photosbackup

import com.photosbackup.data.*
import com.photosbackup.domain.AutomaticSettings
import kotlin.concurrent.thread
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

private const val A = "a@example.com"
private const val B = "b@example.com"

class AutomaticStoreTest {
    private val files = MemoryFiles()
    private val key = softwareKey()
    private val store = open().also { it.connect(auth(A)) }
    private val camera = DeviceFolder("7", "Camera", 2)

    /** A new one is what the next process start sees. */
    private fun open() = Store(files::get, { key }, files::names)

    private fun media(vararg ids: String) = ids.map { DeviceMedia("external:$it", "content://media/$it", "$it.jpg") }

    private fun add(vararg ids: String) =
        store.replaceFolderFor(store.state.value.generation, camera, media(*ids))

    private fun refresh(vararg ids: String) =
        store.replaceFolderFor(store.state.value.generation, camera, media(*ids), byPerson = false)

    private fun confirm(account: String, id: String, album: String = "") =
        store.updateRecords(store.state.value.generation, account, setOf("external:$id")) {
            it.copy(status = "Backed up", key = "key-$id", albumId = album, membership = "Added")
        }

    private fun ids() = store.state.value.items.map { it.id.removePrefix("external:") }.sorted()

    @Test
    fun theSettingsAreOffAtFirstAndKept() {
        assertEquals(AutomaticSettings(), store.state.value.automatic)
        store.update { it.copy(automatic = it.automatic.copy(enabled = true, wifiOnly = false)) }
        assertEquals(AutomaticSettings(enabled = true, wifiOnly = false), open().state.value.automatic)
    }

    @Test
    fun aNewFolderIsNotOfferedForReviewWhenItIsAboutToBeBackedUp() {
        add("1")
        assertEquals("1 currently accessible items in Camera. Review before backup.", store.state.value.notice)

        store.update { it.copy(automatic = it.automatic.copy(enabled = true)) }
        add("1")

        assertEquals(
            "1 currently accessible items in Camera. Automatic backups include them and new ones.",
            store.state.value.notice,
        )
    }

    @Test
    fun aQueueFromBeforeWatchesTheFoldersItHolds() {
        add("1")
        val old = JSONObject(QueueCodec.encode(store.state.value))
        listOf("automatic", "folders", "dismissed", "marks").forEach(old::remove)

        val state = QueueCodec.decode(old.toString())

        assertEquals(listOf(WatchedFolder("7", "Camera")), state.folders)
        assertFalse(state.automatic.enabled)
    }

    @Test
    fun aFolderIsWatchedOnceAddedAndNoLongerOnceStopped() {
        add("1")
        add("1", "2")
        assertEquals(listOf(WatchedFolder("7", "Camera")), open().state.value.folders)

        store.stopWatching("7")

        assertTrue(open().state.value.folders.isEmpty())
        assertEquals(listOf("1", "2"), ids())
    }

    @Test
    fun whatThePersonRemovedStaysRemovedUntilTheyAddTheFolderAgain() {
        add("1", "2")
        store.removeItem("external:2")

        refresh("1", "2", "3")
        assertEquals(listOf("1", "3"), ids())

        add("1", "2", "3")
        assertEquals(listOf("1", "2", "3"), ids())
        assertTrue(store.state.value.dismissed.isEmpty())
    }

    @Test
    fun aRefreshKeepsWhatGoogleConfirmedEvenWhenItLeftThePhone() {
        add("1", "2")
        confirm(A, "1", "album-a")

        refresh("3")

        assertEquals(listOf("1", "3"), ids())
        val kept = store.state.value.items.first { it.id == "external:1" }
        assertEquals("album-a", kept.record(A).albumId)
    }

    private val holiday = DeviceFolder("8", "Holiday", 1)

    private fun refreshHoliday(vararg ids: String) =
        store.replaceFolderFor(store.state.value.generation, holiday, media(*ids), byPerson = false)

    private fun assertMoved() {
        val item = store.state.value.items.single()
        assertEquals("8" to "Holiday", item.folderId to item.albumName)
        assertEquals("key-1", item.record(A).key)
        assertEquals("" to "", item.record(A).albumId to item.record(A).membership)
        assertTrue("it goes into the album of where it now is", item.needsAlbum(A))
    }

    @Test
    fun aPhotoMovedToAnotherWatchedFolderStaysOneRow() {
        add("1")
        confirm(A, "1", "album-camera")

        refresh()
        refreshHoliday("1")

        assertMoved()
    }

    @Test
    fun aMoveIsTheSameWhicheverFolderIsLookedAtFirst() {
        add("1")
        confirm(A, "1", "album-camera")

        refreshHoliday("1")
        refresh()

        assertMoved()
    }

    @Test
    fun aQueueHoldingAPhotoTwiceIsReadAsOneRow() {
        add("1")
        confirm(A, "1", "album-camera")
        val first = store.state.value.items.single()
        // As 0.6.4 left it after a move: the old folder not refreshed, the new one added.
        val second = first.copy(folderId = "8", albumName = "Holiday", records = emptyMap())
        store.update { it.copy(items = listOf(first, second)) }

        val read = open().state.value.items

        assertEquals(1, read.size)
        assertEquals("8" to "key-1", read.single().folderId to read.single().record(A).key)
    }

    @Test
    fun aPhotoThatLeftThePhoneIsNotWaitedForByAnAccountSwitchedOnLater() {
        add("1", "2")
        confirm(A, "1", "album-a")
        store.connect(auth(B))
        store.include(B, true)

        refresh("2")

        val gone = open().state.value.items.first { it.id == "external:1" }
        assertFalse(gone.needsUpload(B))
        assertFalse(gone.actionable(B))
        assertFalse(gone.needsWork(B))
        assertEquals("No longer in its folder on this phone", gone.status(B))
        assertEquals("Backed up", gone.status(A))

        refresh("1", "2")
        assertTrue(store.state.value.items.first { it.id == "external:1" }.needsUpload(B))
    }

    @Test
    fun anItemWithAnAlbumIdReadsAsAddedWhateverTheFolderMarkSaid() {
        add("1")
        store.updateRecords(store.state.value.generation, A, setOf("external:1")) {
            it.copy(key = "key-1", albumId = "album-a", membership = "Creating remote album", albumCreation = "Attempted")
        }

        val record = open().state.value.items.single().record(A)

        assertEquals("Added" to "Acknowledged", record.membership to record.albumCreation)
    }

    @Test
    fun aSignInGoogleRefusedIsRememberedUntilTheAccountSignsInAgain() {
        store.signInRefused(store.state.value.generation, A)
        assertTrue(open().state.value.account(A)!!.signInNeeded)

        store.connect(auth(A, "again"))

        assertFalse(store.state.value.account(A)!!.signInNeeded)
    }

    @Test
    fun anAutomaticRunTakesTheAccountsAsAManualOneDoes() {
        add("1", "2")
        confirm(A, "1")
        val before = store.state.value.backupRuns

        val begun = store.beginAutomaticRun(listOf(A))!!

        assertEquals(listOf("external:2"), begun.selection)
        assertTrue(begun.running)
        assertTrue(begun.working)
        assertEquals("nothing has been written yet", before, begun.backupRuns)
        assertNull("a manual start beside it", store.beginRun())
        assertFalse("a queued manual worker waits", store.beginWork())
        assertFalse(store.beginReplicate())
        assertFalse(store.beginConnection())
    }

    @Test
    fun anAutomaticRunDoesNotStartBesideAnythingElse() {
        add("1")
        assertTrue(store.beginConnection())
        assertNull(store.beginAutomaticRun(listOf(A)))
        store.endConnection()

        assertTrue(store.beginReplicate())
        assertNull(store.beginAutomaticRun(listOf(A)))
        store.endReplicate()

        store.beginRun()
        assertNull(store.beginAutomaticRun(listOf(A)))
    }

    @Test
    fun anEmptyAutomaticRunLeavesAReviewedReplicatePlanAlone() {
        add("1")
        confirm(A, "1")
        val before = store.state.value.backupRuns

        assertNull(store.beginAutomaticRun(listOf(A)))

        assertEquals(before, store.state.value.backupRuns)
        assertFalse(store.state.value.running)
    }

    @Test
    fun aWriteToGoogleSaidWhileTheQueueIsBeingSavedIsNotLost() {
        add("1")
        val before = store.state.value.backupRuns
        var upload: Thread? = null
        // As when the staging thread saves a hash while the request thread confirms a file.
        files.whileWriting = {
            files.whileWriting = null
            upload = thread { store.remoteWrite() }.also { it.join(300) }
        }

        store.update { it.copy(notice = "Preparing selected media…") }
        upload!!.join()

        assertEquals(before + 1, store.state.value.backupRuns)
    }

    @Test
    fun anAlbumWaitingForReviewIsNotWorkForAnAutomaticRun() {
        add("1")
        store.updateRecords(store.state.value.generation, A, setOf("external:1")) {
            it.copy(key = "key-1", albumCreation = "Attempted", membership = "Remote album creation needs review")
        }
        val item = store.state.value.items.single()
        assertTrue(item.needsWork(A))
        assertFalse(item.actionable(A))
    }

    @Test
    fun onlyIncludedAccountsAreAskedOfAnAutomaticRun() {
        store.connect(auth(B))
        store.include(B, true)
        store.signInRefused(store.state.value.generation, A)

        assertEquals(listOf(B), store.state.value.automaticAccounts.map { it.id })
        store.include(B, false)
        assertTrue(store.state.value.automaticAccounts.isEmpty())
    }
}
