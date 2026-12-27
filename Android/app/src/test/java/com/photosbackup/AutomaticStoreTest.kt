package com.photosbackup

import com.photosbackup.data.*
import com.photosbackup.domain.AutomaticSettings
import com.photosbackup.domain.BackupSchedule
import com.photosbackup.domain.Every
import kotlin.concurrent.thread
import org.json.JSONArray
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
    fun theScheduleAndWhatItRemembersAreKept() {
        val schedule = BackupSchedule(Every.DAILY, 6 * 60 + 15)
        store.chooseAutomatic(AutomaticSettings(enabled = true, schedule = schedule))
        store.mark { it.copy(lastStartedAt = 1_000, dueAt = 2_000) }

        val state = open().state.value

        assertEquals(schedule, state.automatic.schedule)
        assertEquals(1_000, state.marks.lastStartedAt)
        assertEquals(2_000, state.marks.dueAt)
    }

    @Test
    fun settingsFromBeforeTheChoiceRunThroughTheDay() {
        store.chooseAutomatic(AutomaticSettings(enabled = true, schedule = BackupSchedule(Every.DAILY, 60)))
        val old = JSONObject(QueueCodec.encode(store.state.value))
        old.getJSONObject("automatic").apply {
            remove("every")
            remove("minuteOfDay")
        }

        val automatic = QueueCodec.decode(old.toString()).automatic

        assertTrue(automatic.enabled)
        assertEquals(BackupSchedule(), automatic.schedule)
    }

    @Test
    fun aScheduleThisVersionDoesNotKnowCostsOnlyItself() {
        store.chooseAutomatic(AutomaticSettings(enabled = true))
        val newer = JSONObject(QueueCodec.encode(store.state.value))
        newer.getJSONObject("automatic").put("every", "WEEKLY").put("minuteOfDay", 5_000)

        val state = QueueCodec.decode(newer.toString())

        assertEquals(BackupSchedule(), state.automatic.schedule)
        assertEquals(1, state.accounts.size)
    }

    @Test
    fun aQueueThatCouldNotBeReadIsNotReplacedByAChoiceOfSchedule() {
        val broken = "not a queue".toByteArray()
        files.get("queue.json").write(broken)
        val reopened = open()

        assertThrows(IllegalStateException::class.java) {
            reopened.chooseAutomatic(AutomaticSettings(enabled = true))
        }

        assertArrayEquals(broken, files.get("queue.json").read())
        assertEquals("Could not read backup state, so the change was not saved.", reopened.state.value.notice)
    }

    @Test
    fun aRunOwedUnderOneScheduleIsForgottenUnderAnother() {
        val three = AutomaticSettings(enabled = true, schedule = BackupSchedule(Every.THREE_HOURS))
        store.chooseAutomatic(three)
        store.mark { it.copy(lastStartedAt = 1_000, dueAt = 2_000) }
        store.chooseAutomatic(three.copy(wifiOnly = false))
        assertEquals(2_000, store.state.value.marks.dueAt)

        store.chooseAutomatic(three.copy(schedule = BackupSchedule(Every.DAILY, 60)))

        assertEquals(0, store.state.value.marks.dueAt)
        assertEquals(1_000, store.state.value.marks.lastStartedAt)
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
            it.copy(key = "key-1", albumId = "album-a", membership = "Creating remote album")
        }

        val record = open().state.value.items.single().record(A)

        assertEquals("Added", record.membership)
    }

    private fun file(id: String, name: String, size: Long) =
        DeviceMedia("external:$id", "content://media/$id", name, size)

    private fun list(folder: DeviceFolder, vararg media: DeviceMedia, version: String = "v1") =
        store.replaceFolderFor(store.state.value.generation, folder, media.toList(), byPerson = false, version = version)

    private fun row(name: String) = store.state.value.items.single { it.name == name && it.uri.isNotEmpty() }

    private fun assertIdsDistinct() =
        store.state.value.items.map { it.id }.let { assertEquals(it.distinct(), it) }

    @Test
    fun anotherFileUnderAReusedNumberInAnotherFolderStartsFromNothing() {
        list(camera, file("5", "IMG_1.jpg", 100))
        confirm(A, "5", "album-camera")
        list(camera)

        list(holiday, file("5", "scan.jpg", 7))

        assertTrue("it was never uploaded", row("scan.jpg").needsUpload(A))
        assertEquals(ItemRecord(), row("scan.jpg").record(A))
        val before = store.state.value.items.single { it.name == "IMG_1.jpg" }
        assertEquals("what Google confirmed of the old one is kept", "key-5", before.record(A).key)
        assertFalse(before.needsUpload(A))
        assertIdsDistinct()
    }

    @Test
    fun anotherFileUnderAReusedNumberInTheSameFolderStartsFromNothing() {
        list(camera, file("5", "IMG_1.jpg", 100))
        confirm(A, "5")

        list(camera, file("5", "IMG_2.jpg", 101))

        assertTrue(row("IMG_2.jpg").needsUpload(A))
        assertIdsDistinct()
    }

    @Test
    fun aRenamedOrEditedFileKeepsWhatGoogleHasOfIt() {
        list(camera, file("5", "IMG_1.jpg", 100), file("6", "IMG_2.jpg", 200))
        confirm(A, "5")
        confirm(A, "6")

        list(camera, file("5", "beach.jpg", 100), file("6", "IMG_2.jpg", 250))

        assertEquals("key-5", row("beach.jpg").record(A).key)
        assertEquals("key-6", row("IMG_2.jpg").record(A).key)
    }

    @Test
    fun whenAndroidNumbersItsLibraryAnewNothingIsCarriedByNumber() {
        list(camera, file("5", "IMG_1.jpg", 100), file("6", "IMG_2.jpg", 200))
        confirm(A, "5", "album-camera")
        confirm(A, "6", "album-camera")

        // IMG_1 is now 9; number 6 is another file of the same size.
        list(camera, file("9", "IMG_1.jpg", 100), file("6", "IMG_3.jpg", 200), version = "v2")

        assertEquals("the same file is found by name and size", "key-5", row("IMG_1.jpg").record(A).key)
        assertEquals("external:9", row("IMG_1.jpg").id)
        assertEquals("album-camera", row("IMG_1.jpg").record(A).albumId)
        assertTrue(row("IMG_3.jpg").needsUpload(A))
        assertEquals("content://media/6", row("IMG_3.jpg").uri)
        assertIdsDistinct()
    }

    @Test
    fun rowsOfAFolderNotListedSinceTheNumbersChangedAreNotRead() {
        list(camera, file("5", "IMG_1.jpg", 100))
        confirm(A, "5")
        list(holiday, file("7", "h.jpg", 70))
        confirm(A, "7")
        store.connect(auth(B))
        store.include(B, true)

        list(camera, file("5", "IMG_1.jpg", 100), version = "v2")

        val holidayRow = store.state.value.items.single { it.name == "h.jpg" }
        assertEquals("", holidayRow.uri)
        assertFalse("its number may name another file now", holidayRow.needsUpload(B))
        assertTrue(row("IMG_1.jpg").needsUpload(B))

        list(holiday, file("8", "h.jpg", 70), version = "v2")
        assertEquals("content://media/8", row("h.jpg").uri)
        assertTrue(row("h.jpg").needsUpload(B))
    }

    /** Under the store's lock, where a scan of every row for every file held it for seconds. */
    @Test(timeout = 10_000)
    fun aVeryLargeFolderIsMatchedAfterARenumberWithoutScanningItForEachFile() {
        val count = 60_000
        val rows =
            List(count) {
                MediaItem(
                    "renumbered:$it", "", "$it.jpg", albumName = "Camera", folderId = "7",
                    size = 100, was = "external:$it",
                )
            }
        // Listed in the other order, so that a search from the front finds each file last.
        val media = List(count) { file("${count + it}", "$it.jpg", 100) }.asReversed()

        val listed = BackupState(items = rows).withFolder(DeviceFolder("7", "Camera", count), media, byPerson = false)

        assertEquals(count, listed.items.count { it.uri.isNotEmpty() })
    }

    @Test
    fun afterARenumberAFileOfTheSameNameButAnotherSizeStartsFromNothing() {
        list(camera, file("5", "IMG_1.jpg", 100))
        confirm(A, "5")

        list(camera, file("9", "IMG_1.jpg", 300), version = "v2")

        assertTrue(row("IMG_1.jpg").needsUpload(A))
        assertEquals("key-5", store.state.value.items.single { it.gone }.record(A).key)
    }

    @Test
    fun ofTwoCopiesEachKeepsWhatItHadWhereItKeptItsNumber() {
        list(camera, file("1", "copy.jpg", 100), file("2", "copy.jpg", 100))
        confirm(A, "1")
        confirm(A, "2")

        list(camera, file("2", "copy.jpg", 100), file("1", "copy.jpg", 100), version = "v2")

        assertEquals(
            listOf("external:2" to "key-2", "external:1" to "key-1"),
            store.state.value.items.map { it.id to it.record(A).key },
        )
    }

    @Test
    fun theFirstVersionSeenChangesNothingAndIsKept() {
        add("1")
        confirm(A, "1")

        list(camera, file("1", "1.jpg", 10))

        assertEquals("key-1", row("1.jpg").record(A).key)
        assertEquals("v1", open().state.value.mediaVersion)
        assertEquals(10, open().state.value.items.single().size)
    }

    @Test
    fun whatWasRemovedStaysRemovedByTheFileNotTheNumber() {
        store.replaceFolderFor(
            store.state.value.generation, camera,
            listOf(file("5", "IMG_1.jpg", 100), file("6", "IMG_2.jpg", 200)), version = "v1",
        )
        store.removeItem("external:5")

        list(camera, file("9", "IMG_1.jpg", 100), file("6", "IMG_2.jpg", 200), version = "v2")
        assertEquals(listOf("IMG_2.jpg"), store.state.value.items.map { it.name })

        store.removeItem("external:6")
        list(camera, file("6", "other.jpg", 5), version = "v2")
        assertEquals(listOf("other.jpg"), open().state.value.items.map { it.name })
    }

    @Test
    fun aDismissedEntryInAnUnknownShapeDoesNotLoseTheQueue() {
        add("1")
        val older = JSONObject(QueueCodec.encode(store.state.value)).put("dismissed", JSONArray(listOf("external:9")))

        assertEquals(1, QueueCodec.decode(older.toString()).items.size)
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
            it.copy(key = "key-1", membership = "Remote album creation needs review")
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
