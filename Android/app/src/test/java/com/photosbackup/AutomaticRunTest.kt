package com.photosbackup

import androidx.work.WorkInfo
import com.photosbackup.data.*
import com.photosbackup.domain.AutomaticSettings
import com.photosbackup.domain.BackupSchedule
import com.photosbackup.domain.DeviceConditions
import com.photosbackup.domain.Every
import com.photosbackup.domain.Notice
import com.photosbackup.domain.RunNotices
import com.photosbackup.domain.RunStop
import java.io.File
import java.time.LocalDateTime
import java.time.ZoneOffset
import java.util.concurrent.atomic.AtomicBoolean
import org.junit.Assert.*
import org.junit.Test

private const val A = "a@example.com"
private const val B = "b@example.com"
private const val MINUTE = 60_000L

private class FakeDevice : AutomaticDevice {
    var network = DeviceConditions(online = true, metered = false, charging = false, batteryLow = false)
    var updating = false
    /** Null when Android gives no access to the library. */
    var camera: List<String>? = emptyList()
    var queries = 0
    var version = "v1"
    /** What a folder of its own holds, by folder id; null when it cannot be read. */
    val folders = HashMap<String, List<DeviceMedia>?>()

    override fun conditions() = network

    override fun updating() = updating

    override fun mediaVersion() = version

    override fun media(folder: WatchedFolder): List<DeviceMedia>? {
        queries++
        if (folder.id in folders) return folders[folder.id]
        return camera?.map { DeviceMedia("external:$it", "content://media/$it", "$it.jpg") }
    }
}

class AutomaticRunTest {
    private val files = MemoryFiles()
    private val store = softwareKey().let { key -> Store(files::get, { key }, files::names) }
    private val device = FakeDevice()
    private var now = 1_000_000_000L
    private val automatic = AutomaticRun(store, device, { now }, { ZoneOffset.UTC })

    init {
        store.connect(auth(A))
        store.update { it.copy(automatic = it.automatic.copy(enabled = true)) }
        store.replaceFolderFor(store.state.value.generation, DeviceFolder("7", "Camera", 0), emptyList())
    }

    private fun go(attempt: Int = 0) = automatic.start(attempt) as AutomaticRun.Start.Go

    private fun record(id: String, account: String = A, change: (ItemRecord) -> ItemRecord) =
        store.updateRecords(store.state.value.generation, account, setOf("external:$id"), change)

    /** Confirmed, and in the folder's album. */
    private fun upload(id: String, account: String = A) {
        store.remoteWrite()
        record(id, account) { it.copy(key = "key-$id", status = "Backed up", membership = "Added") }
    }

    private fun failUpload(id: String) =
        record(id) { it.copy(status = "Upload failed. Check connection or reconnect.") }

    /** As the worker leaves the store when it is done. */
    private fun end(
        begun: AutomaticRun.Start.Go,
        failed: Boolean = false,
        stop: RunStop = RunStop.NONE,
        attempt: Int = 0,
    ): AutomaticRun.Finish {
        store.update { it.copy(running = false) }
        store.working(false)
        return automatic.finish(begun, failed, stop, attempt)
    }

    @Test
    fun switchedOffItLooksAtNothing() {
        store.update { it.copy(automatic = it.automatic.copy(enabled = false)) }
        device.camera = listOf("1")

        assertEquals(AutomaticRun.Start.Skip(retry = false), automatic.start(0))
        assertEquals(0, device.queries)
    }

    @Test
    fun newPhotosInAWatchedFolderAreRunWithTheAccountsOfAManualBackup() {
        store.connect(auth(B))
        device.camera = listOf("1", "2")

        val begun = go()

        assertEquals("B was never switched on", listOf(A), begun.accounts.map { it.id })
        assertEquals(listOf("external:1", "external:2"), begun.state.selection)
        assertTrue(store.state.value.working)
    }

    @Test
    fun withNothingNewNoRunBeginsAndNoReplicatePlanGoesStale() {
        device.camera = listOf("1")
        go().also { upload("1") }.let { end(it) }
        val runs = store.state.value.backupRuns

        assertEquals(AutomaticRun.Start.Skip(retry = false), automatic.start(0))
        assertEquals(runs, store.state.value.backupRuns)
    }

    @Test
    fun itDoesNotStartOrLookWhileAnythingElseIsBusy() {
        device.camera = listOf("1")
        assertTrue(store.beginReplicate())
        assertEquals(AutomaticRun.Start.Skip(retry = true), automatic.start(0))
        store.endReplicate()

        device.updating = true
        assertEquals(AutomaticRun.Start.Skip(retry = true), automatic.start(0))
        assertEquals("after enough tries the next trigger takes over", AutomaticRun.Start.Skip(false), automatic.start(9))
        assertEquals(0, device.queries)
    }

    @Test
    fun itWaitsWhileACondtionHolds() {
        device.camera = listOf("1")
        device.network = device.network.copy(metered = true)

        assertEquals(AutomaticRun.Start.Skip(retry = true), automatic.start(0))
        assertFalse(store.state.value.running)
    }

    @Test
    fun withoutLibraryAccessWhatIsAlreadyListedStillGoes() {
        device.camera = listOf("1")
        go().let { end(it) }
        device.camera = null

        assertEquals(listOf("external:1"), go().state.selection)
    }

    @Test
    fun anAccountWaitingToSignInIsNotAsked() {
        device.camera = listOf("1")
        store.signInRefused(store.state.value.generation, A)

        assertEquals(AutomaticRun.Start.Skip(retry = false), automatic.start(0))
    }

    @Test
    fun theReportCountsItemsAndFailuresBackOffBeforeTheyAreLeft() {
        device.camera = listOf("1", "2")
        val first = go()
        upload("1")
        failUpload("2")

        val finish = end(first, failed = true)

        assertTrue(finish.retry)
        assertEquals(
            "1 couldn't be backed up. Open Activity to try again.",
            finish.notices.single().body,
        )
        assertFalse(end(go(), failed = true, attempt = 2).retry)
    }

    @Test
    fun failuresAloneAreAnnouncedOnceTheRetriesAreSpentAndOnceAnHour() {
        device.camera = listOf("1")
        fun failingRun(attempt: Int): List<String> {
            val begun = go()
            failUpload("1")
            return end(begun, failed = true, attempt = attempt).notices.map { it.title }
        }

        assertEquals(emptyList<String>(), failingRun(attempt = 0))
        assertEquals(listOf("1 item couldn't be backed up"), failingRun(attempt = 2))
        now += 10 * MINUTE
        assertEquals(emptyList<String>(), failingRun(attempt = 2))
        now += 60 * MINUTE
        assertEquals(listOf("1 item couldn't be backed up"), failingRun(attempt = 2))
    }

    @Test
    fun aRefusedSignInAsksForThePersonAndIsNotRetried() {
        device.camera = listOf("1")
        val begun = go()
        store.signInRefused(store.state.value.generation, A)

        val finish = end(begun, failed = true)

        assertEquals(listOf(RunNotices.SIGN_IN), finish.notices)
        assertFalse(finish.retry)
    }

    @Test
    fun anAlbumLeftForReviewAsksForThePersonOnce() {
        device.camera = listOf("1")
        val begun = go()
        record("1") {
            it.copy(key = "key-1", status = "Backed up", membership = "Remote album creation needs review")
        }

        assertTrue(RunNotices.ALBUM_REVIEW in end(begun, failed = true).notices)
        assertEquals("nothing left that a run can do", AutomaticRun.Start.Skip(false), automatic.start(0))
    }

    @Test
    fun aDeadAlbumIsAnnouncedOnceForItsFolderAndNothingIsPromisedForLater() {
        fun refused(id: String) {
            upload(id)
            record(id) { it.copy(membership = ItemRecord.ALBUM_GONE) }
        }
        device.camera = listOf("1")
        val first = go()
        refused("1")

        val notices = end(first, failed = true).notices

        assertEquals("The rest waits for you in Photos Backup.", notices.first().body)
        assertTrue(RunNotices.ALBUM_REVIEW in notices)

        device.camera = listOf("1", "2")
        val second = go()
        refused("2")
        assertFalse(RunNotices.ALBUM_REVIEW in end(second, failed = true).notices)
    }

    @Test
    fun aRunThatWroteNothingNeverSaysSomethingWasBackedUp() {
        device.camera = listOf("1")
        val begun = go()
        record("1") { it.copy(key = "key-1", status = "Backed up", membership = "Added") }

        assertEquals(emptyList<String>(), end(begun).notices.map { it.title })
    }

    @Test
    fun photosHeldBackFromAnAlbumAreAnnouncedOnce() {
        device.camera = listOf("1")
        val begun = go()
        upload("1")
        record("1") { it.copy(membership = "Waiting for Add Them or Skip", albumHold = ItemRecord.HELD) }

        assertTrue(RunNotices.ALBUM_HELD in end(begun).notices)
        assertEquals(AutomaticRun.Start.Skip(retry = false), automatic.start(0))
    }

    @Test
    fun theRunItStartsSendsOnlyToTheAccountsItTookAndHoldsBulkAdds() {
        store.connect(auth(B))
        store.include(B, true)
        store.signInRefused(store.state.value.generation, A)
        device.camera = (1..27).map { "$it" }
        store.replaceFolderFor(store.state.value.generation, DeviceFolder("7", "Camera", 27), device.media(WatchedFolder("7", "Camera"))!!)
        record("1", B) { it.copy(key = "key-1", status = "Backed up", albumId = "album-b", membership = "Added") }
        store.update { it.withAlbum(FolderAlbum(B, "7", "album-b")) }
        (2..27).forEach { n -> record("$n", B) { it.copy(key = "key-$n", status = "Backed up") } }
        val albums = mutableListOf<String>()
        val bridge =
            object : RunBridge {
                override fun upload(account: String, payload: String, listener: EventListener, cancellation: AtomicBoolean) =
                    error("nothing to upload")

                override fun addToAlbum(account: String, payload: String, listener: AlbumListener, cancellation: AtomicBoolean) {
                    albums += account
                }
            }
        val plan = go().plan

        val run =
            plan.accountRun(
                store, store.state.value.generation, bridge, AtomicBoolean(false),
                stopped = { false }, metered = { false }, onProgress = { _, _ -> }, readable = { true },
            )
        run.addMemberships()

        assertEquals(listOf(B), run.accounts.map { it.id })
        assertEquals("26 is one too many for nobody watching", emptyList<String>(), albums)
        assertEquals(26, store.state.value.heldAlbums().single().count)
    }

    @Test
    fun aPhotoThatLeftThePhoneBeforeEveryAccountHadItIsNotCalledBackedUp() {
        store.connect(auth(B))
        store.include(B, true)
        device.camera = listOf("1")
        val first = go()
        upload("1", A)
        end(first, failed = true)

        device.camera = listOf("2")
        val second = go()
        upload("2", A)
        upload("2", B)

        assertEquals(
            "1 item is no longer on the phone and did not reach every account.",
            end(second).notices.single().body,
        )
    }

    @Test
    fun aPhotoTheAlbumWouldNotTakeIsNotCalledBackedUp() {
        device.camera = listOf("1", "2")
        val begun = go()
        upload("1")
        upload("2")
        record("2") { it.copy(notAccepted = true) }

        assertEquals("1 photo is not in its album: Google Photos did not accept it.", end(begun).notices.single().body)
    }

    @Test
    fun aRunAndroidCutOffContinuesLaterAndNeverAtOnce() {
        device.camera = listOf("1", "2")
        val begun = go()
        upload("1")

        val finish = end(begun, failed = true, stop = RunStop.SYSTEM)

        assertFalse(finish.retry)
        assertEquals("The rest continues with the next backup.", finish.notices.first().body)
        assertEquals(AutomaticRun.Start.Skip(retry = false), automatic.start(1))
        now += 15 * MINUTE
        assertEquals(listOf("external:2"), go().state.selection)
    }

    @Test
    fun aCutOffRunThatUploadedNothingSaysSoOnceUntilEverythingIsThrough() {
        device.camera = listOf("1")
        fun cutOff(): List<Notice> {
            now += 60 * MINUTE
            return end(go(), stop = RunStop.SYSTEM).notices
        }

        assertEquals(listOf(RunNotices.CUT_OFF), cutOff())
        assertEquals(emptyList<Notice>(), cutOff())

        now += 60 * MINUTE
        val through = go()
        upload("1")
        end(through)
        device.camera = listOf("1", "2")
        assertEquals(listOf(RunNotices.CUT_OFF), cutOff())
    }

    @Test
    fun whatWasCutOffStaysBehindTheRestAfterTheFolderIsListedAgain() {
        device.camera = listOf("video", "1", "2")
        val begun = go()
        val cancellation = AtomicBoolean(false)
        val bridge =
            object : RunBridge {
                override fun upload(account: String, payload: String, listener: EventListener, cancellation: AtomicBoolean) {
                    listener.event(
                        """{"type":"progress","id":"external:video","phase":"uploading","bytes_completed":5,"bytes_total":900}""",
                    )
                    cancellation.set(true)
                }

                override fun addToAlbum(account: String, payload: String, listener: AlbumListener, cancellation: AtomicBoolean) =
                    error("nothing is confirmed")
            }
        fun accountRun(plan: RunPlan) =
            plan.accountRun(
                store, store.state.value.generation, bridge, cancellation,
                stopped = { false }, metered = { false }, onProgress = { _, _ -> }, readable = { true },
            )
        val run = accountRun(begun.plan)
        run.send(run.uploadQueue().map { StagedItem(it, File(it.name), 10, "hash-${it.id}") })
        run.finish(cancelled = true)
        run.cutOff(RunStop.SYSTEM)
        end(begun, failed = true, stop = RunStop.SYSTEM)

        now += 15 * MINUTE
        cancellation.set(false)
        val next = accountRun(go().plan)

        assertEquals(listOf("external:1", "external:2", "external:video"), next.uploadQueue().map { it.id })
    }

    @Test
    fun aBackupStartedAfterTheLibraryWasRenumberedListsItsFoldersFirst() {
        device.camera = listOf("1")
        go().let { upload("1"); end(it) }
        assertFalse(automatic.relist())
        val queries = device.queries

        device.version = "v2"
        device.camera = listOf("2")

        assertTrue(automatic.relist())
        assertEquals(queries + 1, device.queries)
        assertEquals("v2", store.state.value.mediaVersion)
        assertEquals("content://media/2", store.state.value.items.single { it.uri.isNotEmpty() }.uri)
    }

    private fun photo(number: Int, name: String) =
        DeviceMedia("external:$number", "content://media/$number", name, 100L + name.length)

    private fun watch(folder: String, vararg media: DeviceMedia) {
        device.folders[folder] = media.toList()
        store.replaceFolderFor(
            store.state.value.generation, DeviceFolder(folder, folder, media.size), media.toList(),
            version = device.version,
        )
    }

    /** MediaStore numbers its library anew: the same files under other numbers. */
    private fun renumber() {
        device.version = "v2"
        for ((folder, media) in device.folders.toMap()) {
            device.folders[folder] =
                media?.map { photo(it.stableId.substringAfter(':').toInt() + 100, it.name) }
        }
    }

    private fun prepared(): RunPlan? {
        val begun = store.beginRun()!!
        return RunPlan.prepare(store, automatic, begun.generation, chosen = null)
    }

    private fun names(ids: Set<String>) =
        store.state.value.items.filter { it.id in ids }.map { it.name }.sorted()

    private fun threePending() {
        store.update { it.copy(automatic = it.automatic.copy(enabled = false)) }
        watch("trip", photo(1, "a.jpg"), photo(2, "b.jpg"))
        watch("work", photo(3, "c.jpg"))
    }

    @Test
    fun aFolderAddedAfterARenumberDoesNotDropTheOthersPendingPhotos() {
        threePending()
        renumber()

        watch("scans", photo(4, "d.jpg"))

        assertEquals("nothing is deleted", 4, store.state.value.items.size)
        val plan = prepared()!!
        assertEquals(listOf("a.jpg", "b.jpg", "c.jpg", "d.jpg"), names(plan.selection))
        assertEquals(
            listOf("content://media/101", "content://media/102", "content://media/103", "content://media/4"),
            store.state.value.items.map { it.uri }.sorted(),
        )
    }

    @Test
    fun aFolderThatCannotBeReadKeepsItsPhotosUntilItCan() {
        threePending()
        renumber()
        val trip = device.folders["trip"]
        device.folders["trip"] = null

        val plan = prepared()!!

        assertEquals(listOf("c.jpg"), names(plan.selection))
        val waiting = store.state.value.items.filter { it.folderId == "trip" }
        assertEquals(2, waiting.size)
        assertTrue("an old number is not read", waiting.all { it.uri.isEmpty() && !it.needsUpload(A) })
        assertEquals("Waiting for its folder to be read again", waiting.first().status(A))
        assertTrue(
            store.state.value.doneNotice(store.state.value.included)
                .startsWith("2 items wait for their folder to be read again."),
        )
        assertTrue("the next start tries the folder", store.state.value.isPending(waiting.first()))
        assertEquals(
            listOf("a.jpg", "b.jpg"),
            QueueCodec.decode(QueueCodec.encode(store.state.value)).items
                .filter { it.waitsForListing(A) }.map { it.name }.sorted(),
        )

        store.working(false)
        store.update { it.copy(running = false) }
        device.folders["trip"] = trip

        assertEquals(listOf("a.jpg", "b.jpg", "c.jpg"), names(prepared()!!.selection))
    }

    @Test
    fun aBackupOfNothingButAnUnreadableFolderDoesNotSayItIsDone() {
        store.update { it.copy(automatic = it.automatic.copy(enabled = false)) }
        watch("trip", photo(1, "a.jpg"))
        renumber()
        device.folders["trip"] = null

        assertNull(prepared())
        assertTrue(store.state.value.doneNotice(store.state.value.included).startsWith("1 item waits"))
    }

    @Test
    fun aRenumberSeenWithAutomaticBackupsOffIsStillCaughtBeforeABackup() {
        threePending()
        renumber()

        assertEquals(listOf("a.jpg", "b.jpg", "c.jpg"), names(prepared()!!.selection))
        assertEquals("v2", store.state.value.mediaVersion)
        assertTrue(store.state.value.items.all { it.uri.startsWith("content://media/10") })
    }

    @Test
    fun aFolderNoLongerWatchedIsListedForWhatItHadAndGetsNothingNew() {
        threePending()
        store.stopWatching("trip")
        renumber()
        device.folders["trip"] = device.folders["trip"]!! + photo(200, "new.jpg")

        assertEquals(listOf("a.jpg", "b.jpg", "c.jpg"), names(prepared()!!.selection))
        assertTrue(store.state.value.items.none { it.name == "new.jpg" })
        assertEquals(listOf("work", "7"), store.state.value.folders.map { it.id }.sortedByDescending { it })
    }

    @Test
    fun aPhotoRemovedWhileItsFolderWaitedStaysRemoved() {
        threePending()
        renumber()
        store.replaceFolderFor(
            store.state.value.generation, DeviceFolder("work", "work", 1), device.folders["work"]!!,
            version = device.version,
        )
        store.removeItem(store.state.value.items.single { it.name == "a.jpg" }.id)

        assertEquals(listOf("b.jpg", "c.jpg"), names(prepared()!!.selection))
        assertTrue(store.state.value.items.none { it.name == "a.jpg" })
    }

    @Test
    fun anUnreadFoldersAlbumAddsStillGoOut() {
        threePending()
        store.updateRecords(store.state.value.generation, A, setOf("external:1")) { it.copy(key = "key-1") }
        renumber()
        device.folders["trip"] = null

        assertEquals(listOf("a.jpg", "c.jpg"), names(prepared()!!.selection))
    }

    private fun item(name: String) = store.state.value.items.single { it.name == name }

    private fun notice() = store.state.value.doneNotice(store.state.value.included)

    private fun addAgain(folder: String, media: List<DeviceMedia>) =
        store.replaceFolderFor(
            store.state.value.generation, DeviceFolder(folder, folder, media.size), media, version = device.version,
        )

    /** MediaStore is often refilling after a renumber: what a listing misses is not forgotten. */
    @Test
    fun aListingThatMissesAPendingPhotoAfterARenumberKeepsItsRow() {
        threePending()
        renumber()
        val whole = device.folders["trip"]!!
        device.folders["trip"] = whole.take(1)

        assertEquals(listOf("a.jpg", "c.jpg"), names(prepared()!!.selection))

        assertEquals("No longer in its folder on this phone", item("b.jpg").status(A))
        assertTrue(notice().contains("1 item is no longer on the phone"))
        addAgain("trip", whole)
        assertTrue("adding the folder again finds it", item("b.jpg").needsUpload(A))
    }

    @Test
    fun anEmptyListingOfAFolderWithWaitingPhotosIsNotAListing() {
        threePending()
        renumber()
        val whole = device.folders["trip"]!!
        device.folders["trip"] = emptyList()

        assertEquals(listOf("c.jpg"), names(prepared()!!.selection))

        assertTrue(item("a.jpg").waitsForListing(A) && item("b.jpg").waitsForListing(A))
        assertTrue(notice().startsWith("2 items wait for their folder to be read again."))
        store.update { it.copy(running = false) }
        device.folders["trip"] = whole
        assertEquals(listOf("a.jpg", "b.jpg", "c.jpg"), names(prepared()!!.selection))
    }

    @Test
    fun anEmptyListingOfAnAddedFolderStillWatchesIt() {
        threePending()
        store.stopWatching("trip")
        renumber()

        addAgain("trip", emptyList())

        assertTrue(store.state.value.folders.any { it.id == "trip" })
        assertTrue(item("a.jpg").waitsForListing(A))
    }

    @Test
    fun aFileRenamedDuringARenumberInAFolderNoLongerWatchedDoesNotJustVanish() {
        threePending()
        store.stopWatching("trip")
        renumber()
        device.folders["trip"] = listOf(device.folders["trip"]!!.first(), photo(202, "beach.jpg"))

        prepared()

        assertEquals("No longer in its folder on this phone", item("b.jpg").status(A))
        assertTrue(store.state.value.items.none { it.name == "beach.jpg" })
    }

    @Test
    fun anAutomaticRunAlsoListsAFolderNoLongerWatchedThatHasPhotosWaiting() {
        threePending()
        store.update { it.copy(automatic = it.automatic.copy(enabled = true)) }
        store.stopWatching("trip")
        renumber()

        assertEquals(listOf("a.jpg", "b.jpg", "c.jpg"), names(go().state.selection.toSet()))
    }

    @Test
    fun aRunAConditionStoppedContinuesAsSoonAsItClears() {
        device.camera = listOf("1")
        end(go(), stop = RunStop.CONDITIONS)

        go()
    }

    @Test
    fun aProcessThatDiedMidRunIsNotRestartedAtOnce() {
        device.camera = listOf("1")
        go()
        // The process ends without finish(): the queue keeps the mark, not the locks.
        store.update { it.copy(running = false) }
        store.working(false)

        assertEquals(AutomaticRun.Start.Skip(retry = false), automatic.start(1))
    }

    @Test
    fun spentForegroundTimeIsRemembered() {
        device.camera = listOf("1")
        end(go(), stop = RunStop.FOREGROUND_TIME)

        assertEquals(now, store.state.value.marks.foregroundRefusedAt)
    }

    @Test
    fun whatStoppedAWorkerIsReadFromWorkManager() {
        fun stop(reason: Int, stopped: Boolean = true, cancelled: Boolean = false) =
            runStop(stopped, cancelled, reason)
        assertEquals(RunStop.NONE, stop(WorkInfo.STOP_REASON_NOT_STOPPED, stopped = false))
        assertEquals(RunStop.USER, stop(WorkInfo.STOP_REASON_CANCELLED_BY_APP, cancelled = true))
        assertEquals(RunStop.CONDITIONS, stop(WorkInfo.STOP_REASON_CONSTRAINT_CONNECTIVITY))
        assertEquals(RunStop.CONDITIONS, stop(WorkInfo.STOP_REASON_CONSTRAINT_CHARGING))
        assertEquals(RunStop.FOREGROUND_TIME, stop(WorkInfo.STOP_REASON_FOREGROUND_SERVICE_TIMEOUT))
        assertEquals(RunStop.SYSTEM, stop(WorkInfo.STOP_REASON_QUOTA))
        assertEquals(RunStop.SYSTEM, stop(WorkInfo.STOP_REASON_TIMEOUT))
        // Before Android 12 there is no reason to read.
        assertEquals(RunStop.SYSTEM, stop(WorkInfo.STOP_REASON_UNKNOWN))
    }

    private fun at(text: String) = LocalDateTime.parse(text).toInstant(ZoneOffset.UTC).toEpochMilli()

    private fun choose(every: Every, minuteOfDay: Int = 22 * 60) =
        store.chooseAutomatic(AutomaticSettings(enabled = true, schedule = BackupSchedule(every, minuteOfDay)))

    /** The camera has something to send, and runs come every three hours. */
    private fun everyThreeHours() {
        choose(Every.THREE_HOURS)
        device.camera = listOf("1")
    }

    @Test
    fun aWakeBeforeTheRunIsDueDoesNothing() {
        everyThreeHours()
        store.mark { it.copy(lastStartedAt = now - 60 * MINUTE) }

        assertEquals(AutomaticRun.Start.Skip(false), automatic.start(0))

        assertEquals(0, device.queries)
        assertEquals(now - 60 * MINUTE, store.state.value.marks.lastStartedAt)
    }

    @Test
    fun aRunRecordsItsStartForTheSchedule() {
        everyThreeHours()
        store.mark { it.copy(dueAt = now - MINUTE) }

        go()

        assertEquals(now, store.state.value.marks.lastStartedAt)
        assertEquals(now + 180 * MINUTE, store.state.value.marks.dueAt)
    }

    @Test
    fun aRunReplacedWhileItWasStartingLeavesTheRunForTheNextOne() {
        everyThreeHours()
        store.mark { it.copy(dueAt = now - MINUTE) }

        assertEquals(AutomaticRun.Start.Skip(false), automatic.start(0) { true })

        assertEquals(now - MINUTE, store.state.value.marks.dueAt)
        assertEquals(0, store.state.value.marks.lastStartedAt)
        assertFalse(store.state.value.running)
    }

    @Test
    fun aRunThatFindsNothingToSendWasStillThatRun() {
        choose(Every.THREE_HOURS)
        store.mark { it.copy(dueAt = now - MINUTE) }

        assertEquals(AutomaticRun.Start.Skip(false), automatic.start(0))

        assertEquals(now, store.state.value.marks.lastStartedAt)
        assertEquals(now + 180 * MINUTE, store.state.value.marks.dueAt)
    }

    @Test
    fun aRunStillGoingAtTheNextTimeLeavesItOwed() {
        choose(Every.DAILY, 23 * 60 + 30)
        device.camera = listOf("1")
        now = at("2026-12-27T23:00")
        store.mark { it.copy(dueAt = now) }
        val begun = go()
        now = at("2026-12-28T00:20")
        upload("1")
        end(begun)
        device.camera = listOf("1", "2")

        go()
    }

    @Test
    fun throughTheDayALookThatFindsNothingWritesNoMark() {
        assertEquals(AutomaticRun.Start.Skip(false), automatic.start(0))

        assertEquals(0, store.state.value.marks.lastStartedAt)
    }

    @Test
    fun aRunAskedForWhileDueStartsThoughItsConditionsCameAfterMidnight() {
        choose(Every.DAILY, 23 * 60)
        device.camera = listOf("1")
        now = at("2026-12-28T00:30")
        store.mark { it.copy(lastStartedAt = at("2026-12-26T23:00"), dueAt = at("2026-12-27T23:00")) }

        go()
    }

    @Test
    fun aRunStoppedForItsConditionsGoesOnWhenTheyReturn() {
        everyThreeHours()
        end(go(), stop = RunStop.CONDITIONS)
        now += 20 * MINUTE

        go(1)
    }

    /** Before Android 12 a stop names no reason, so it reads as the system's. */
    @Test
    fun aRunStoppedWhileAConditionNoLongerHoldsIsOwedOnOlderAndroidToo() {
        everyThreeHours()
        store.update { it.copy(automatic = it.automatic.copy(onlyWhileCharging = true)) }
        device.network = device.network.copy(charging = true)
        val begun = go()
        device.network = device.network.copy(charging = false)

        end(begun, stop = RunStop.SYSTEM)

        assertEquals(now, store.state.value.marks.dueAt)
    }

    @Test
    fun aFailedRunIsTriedAgainThoughTheNextOneIsNotDue() {
        everyThreeHours()
        val begun = go()
        failUpload("1")

        assertTrue(end(begun, failed = true).retry)
        now += MINUTE

        go(1)
    }

    @Test
    fun aRunAndroidWouldNotKeepInTheForegroundIsTriedAgain() {
        everyThreeHours()
        val begun = go()
        store.update { it.copy(running = false) }
        store.working(false)

        assertTrue(automatic.finish(begun, true, RunStop.NONE, 2, noForeground = true).retry)
        now += MINUTE

        go(3)
    }

    @Test
    fun aCutOffRunsRemainderWaitsForTheNextOne() {
        everyThreeHours()
        end(go(), stop = RunStop.SYSTEM)
        now += 20 * MINUTE
        assertEquals(AutomaticRun.Start.Skip(false), automatic.start(1))

        now += 160 * MINUTE

        go()
    }

    /** Guard: the button's run does not pass through the schedule, and does not move it. */
    @Test
    fun aBackupThePersonStartsIsNeverHeldBack() {
        choose(Every.DAILY, 0)
        store.mark { it.copy(lastStartedAt = now - MINUTE) }
        store.replaceFolderFor(
            store.state.value.generation,
            DeviceFolder("7", "Camera", 1),
            listOf(DeviceMedia("external:1", "content://media/1", "1.jpg")),
        )
        assertEquals(AutomaticRun.Start.Skip(false), automatic.start(0))
        val generation = store.beginRun()!!.generation

        val plan = RunPlan.prepare(store, automatic, generation, chosen = null)

        assertNotNull(plan)
        assertFalse(plan!!.automatic)
        assertEquals(now - MINUTE, store.state.value.marks.lastStartedAt)
    }
}
