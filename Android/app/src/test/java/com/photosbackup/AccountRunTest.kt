package com.photosbackup

import com.photosbackup.data.*
import androidx.work.WorkInfo
import com.photosbackup.domain.RunStop
import java.io.File
import java.net.URLDecoder
import java.util.concurrent.atomic.AtomicBoolean
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

private const val A = "a@example.com"
private const val B = "b@example.com"

/** Answers upload and album requests as gpmc_bridge words them, per account. */
private class FakeBridge(private val clock: () -> Long) : RunBridge {
    class Upload(val account: String, val ids: List<String>, val threads: Int, val at: Long, val forced: List<Boolean>)

    val uploads = mutableListOf<Upload>()
    val albums = mutableListOf<Pair<String, JSONObject>>()
    /** What an account's next upload does instead of confirming every item. */
    val next = HashMap<String, (List<String>, (JSONObject) -> Unit) -> Unit>()
    /** What the bridge says to an album call, in place of success. */
    var albumEvents: List<JSONObject>? = null
    /** The album call dies without an answer. */
    var albumThrows = false
    /** What the bridge says depends on the request. */
    var albumScript: ((JSONObject) -> List<JSONObject>)? = null
    /** The album call dies after [albumEvents] were heard. */
    var albumDiesAfter = false

    override fun upload(account: String, payload: String, listener: EventListener, cancellation: AtomicBoolean) {
        val request = JSONObject(payload)
        // The request carries this account's own credential and no other.
        val email = request.getString("auth_data").substringAfter("Email=").substringBefore('&')
        assertEquals(account, URLDecoder.decode(email, "UTF-8"))
        val items = request.getJSONArray("items")
        val ids = (0 until items.length()).map { items.getJSONObject(it).getString("id") }
        val forced = (0 until items.length()).map { items.getJSONObject(it).optBoolean("force") }
        uploads += Upload(account, ids, request.getInt("threads"), clock(), forced)
        val behaviour = next.remove(account)
        if (behaviour != null) behaviour(ids) { listener.event(it.toString()) }
        else ids.forEach { listener.event(confirmed(account, it).toString()) }
    }

    override fun addToAlbum(account: String, payload: String, listener: AlbumListener, cancellation: AtomicBoolean) {
        // android_bridge answers a cancelled request without calling Google or saying anything.
        if (cancellation.get()) return
        albums += account to JSONObject(payload)
        check(!albumThrows) { "synthetic" }
        val request = JSONObject(payload)
        val events = albumScript?.invoke(request) ?: albumEvents
            ?: listOf(
                JSONObject().put("type", "album")
                    .put("album_id", request.getJSONObject("album").optString("id").ifBlank { "album-of-$account" })
                    .put("media_keys", request.getJSONArray("media_keys")),
            )
        events.forEach { listener.event(it.toString()) }
        check(!albumDiesAfter) { "synthetic" }
    }
}

private fun confirmed(account: String, id: String) =
    JSONObject().put("type", "item").put("id", id).put("media_key", "key-$account-$id").put("status", "uploaded")

class AccountRunTest {
    private val files = MemoryFiles()
    private val store = softwareKey().let { key -> Store(files::get, { key }, files::names) }
    private val cancellation = AtomicBoolean(false)
    private var now = 1_000_000L
    private val bridge = FakeBridge { now }
    private var metered = false
    private var cancelDuringPause = false
    /** Items whose uri no longer opens. */
    private var unreadable = emptySet<String>()

    init {
        store.connect(auth(A))
        store.connect(auth(B))
        store.include(B, true)
    }

    /** As a queue from before folders had album records reads: each folder's from its rows. */
    private fun queue(vararg items: MediaItem) =
        store.update {
            val state = it.copy(items = items.toList(), albums = emptyList())
            val older = JSONObject(QueueCodec.encode(state)).apply { remove("albums") }
            state.copy(albums = QueueCodec.decode(older.toString()).albums)
        }

    private fun album(account: String = A, folder: String = "external:Camera") =
        store.state.value.album(account, folder)

    private fun asked() = bridge.albums.last().second.getJSONObject("album")

    private fun item(id: String, sha256: String = "hash-$id", album: String = "") =
        MediaItem(
            id, "content://media/$id", "$id.jpg", albumName = album, sha256 = sha256,
            folderId = if (album.isBlank()) "" else "external:$album",
        )

    private fun run(
        selection: Set<String> = store.state.value.items.map { it.id }.toSet(),
        accounts: List<Account> = store.state.value.included,
        automatic: Boolean = false,
    ) =
        AccountRun(
            store, store.state.value.generation, selection, bridge, cancellation,
            stopped = { false }, metered = { metered }, onProgress = { _, _ -> },
            clock = { now },
            pause = {
                now += it
                if (cancelDuringPause) cancellation.set(true)
            },
            accounts = accounts,
            automatic = automatic,
            readable = { it.id !in unreadable },
        )

    private fun staged(vararg ids: String) =
        ids.map { id ->
            val item = store.state.value.items.first { it.id == id }
            StagedItem(item, File("upload-$id.jpg"), 10, item.sha256)
        }

    private fun row(id: String) = store.state.value.items.first { it.id == id }

    @Test
    fun everyIncludedAccountGetsTheBatchAndConfirmsForItself() {
        store.connect(auth("left-out@example.com"))
        queue(item("one"), item("two"))
        val run = run()
        assertEquals(listOf("one", "two"), run.uploadQueue().map { it.id })

        run.send(staged("one", "two"))

        assertEquals(listOf(A, B), bridge.uploads.map { it.account })
        for (id in listOf("one", "two")) {
            assertEquals("key-$A-$id", row(id).record(A).key)
            assertEquals("key-$B-$id", row(id).record(B).key)
            assertEquals("", row(id).record("left-out@example.com").key)
        }
        assertFalse(run.failed)
        assertEquals("Selected media and albums are backed up.", run.notice(cancelled = false))
    }

    @Test
    fun aStartedBackupDoesNotCallWhatLeftThePhoneBackedUp() {
        queue(item("old").with(A) { it.copy(key = "key-old") }.copy(gone = true), item("new"))
        val run = run()

        run.send(staged("new"))

        assertEquals(
            "1 item is no longer on the phone and did not reach every account. Confirmed items are kept.",
            run.notice(cancelled = false),
        )
    }

    @Test
    fun anAccountThatHasAnItemIsNotSentItAgain() {
        queue(item("one").with(A) { it.copy(key = "old-key") })
        run().send(staged("one"))
        assertEquals(listOf(B), bridge.uploads.map { it.account })
        assertEquals("old-key", row("one").record(A).key)
    }

    @Test
    fun theSameBytesGoOnceToEachAccount() {
        queue(item("first", "same").with(A) { it.copy(key = "old-key") }, item("copy", "same"), item("third", "same"))
        run().send(staged("copy", "third"))

        assertEquals(listOf(B), bridge.uploads.map { it.account })
        assertEquals(listOf("copy"), bridge.uploads.single().ids)
        assertEquals("old-key", row("copy").record(A).key)
        assertEquals("Already backed up", row("third").record(A).status)
        assertEquals("key-$B-copy", row("third").record(B).key)
    }

    @Test
    fun aRefusedAccountEndsItsOwnPartOnly() {
        queue(item("one"), item("two"))
        val run = run()
        bridge.next[A] = { _, emit -> emit(JSONObject().put("type", "fatal").put("kind", "auth")) }

        run.send(staged("one"))
        run.send(staged("two"))
        run.finish(cancelled = false)

        assertEquals(listOf(A, B, B), bridge.uploads.map { it.account })
        assertEquals("key-$B-two", row("two").record(B).key)
        assertEquals("", row("two").record(A).key)
        assertEquals("Not sent. Sign in again in Settings.", row("two").record(A).status)
        assertTrue(run.failed)
        assertTrue(run.live)
        assertEquals("Sign in again in Settings for $A. Confirmed items are kept.", run.notice(cancelled = false))
    }

    @Test
    fun aRunWithEveryAccountRefusedWantsNothingMore() {
        queue(item("one"), item("two"))
        val run = run()
        listOf(A, B).forEach { account ->
            bridge.next[account] = { _, emit -> emit(JSONObject().put("type", "fatal").put("kind", "auth")) }
        }
        run.send(staged("one"))
        assertFalse(run.live)
        assertTrue(run.wanting("two").isEmpty())
    }

    @Test
    fun aRateLimitPausesAndSlowsOnlyTheAccountGoogleAnswered() {
        queue(item("one"), item("two"))
        val run = run()
        bridge.next[A] = { ids, emit ->
            ids.forEach {
                emit(JSONObject().put("type", "item_failed").put("id", it).put("message", "429 Client Error"))
            }
        }
        val started = now

        run.send(staged("one"))
        run.send(staged("two"))

        val (b, a) = bridge.uploads.drop(2)
        assertEquals(B, b.account)
        assertEquals("B does not wait for A's pause", started, b.at)
        assertEquals(4, b.threads)
        assertEquals(A, a.account)
        assertEquals(started + 30_000, a.at)
        assertEquals(2, a.threads)
        assertEquals("key-$A-two", row("two").record(A).key)
    }

    @Test
    fun oneAccountsBrokenRequestKeepsTheOthersConfirmations() {
        queue(item("one"))
        val run = run()
        bridge.next[B] = { _, _ -> throw IllegalStateException("synthetic") }
        run.send(staged("one"))
        assertEquals("key-$A-one", row("one").record(A).key)
        assertEquals("", row("one").record(B).key)
        assertEquals("Could not upload. Check connection and sign-in.", row("one").record(B).status)
        assertEquals("Some items need attention for $B. Start again to retry.", run.notice(cancelled = false))
    }

    @Test
    fun cancelEndsTheWholeRun() {
        queue(item("one", album = "Camera"), item("two"))
        val run = run()
        bridge.next[A] = { ids, emit ->
            emit(confirmed(A, ids.first()))
            cancellation.set(true)
        }
        run.send(staged("one", "two"))
        run.addMemberships()
        store.updateRecords(store.state.value.generation, B, setOf("two")) { it.copy(status = "Preparing") }
        run.finish(cancelled = true)

        assertEquals(listOf(A), bridge.uploads.map { it.account })
        assertTrue(bridge.albums.isEmpty())
        assertNull(album())
        assertEquals("key-$A-one", row("one").record(A).key)
        assertEquals("Cancelled", row("two").record(B).status)
        assertEquals("Backup cancelled. Confirmed items are kept.", run.notice(cancelled = true))
    }

    @Test
    fun cancelDuringARateLimitPauseLeavesNoAlbumHalfStarted() {
        queue(item("one", album = "Camera").with(A) { it.copy(key = "key-a") }, item("two"))
        val run = run()
        bridge.next[B] = { ids, emit ->
            ids.forEach {
                emit(JSONObject().put("type", "item").put("id", it).put("media_key", "key-b-$it"))
            }
            emit(JSONObject().put("type", "fatal").put("kind", "rate_limit"))
        }
        run.send(staged("one"))
        // B is now held, and its album step is the next thing to wait for that.
        store.updateRecords(store.state.value.generation, A, setOf("one")) { it.copy(membership = "Added") }
        cancelDuringPause = true

        run.addMemberships()

        assertTrue(bridge.albums.isEmpty())
        assertNull(album(B))
        assertEquals("", row("one").record(B).membership)
    }

    @Test
    fun anUnreadableCredentialDoesNotStopTheOtherAccount() {
        queue(item("one"))
        files.bytes.remove(store.state.value.account(A)!!.credential)
        val run = run()
        run.send(staged("one"))
        assertEquals(listOf(B), bridge.uploads.map { it.account })
        assertEquals("key-$B-one", row("one").record(B).key)
        assertEquals("Not sent. Sign in again in Settings.", row("one").record(A).status)
        assertTrue(run.failed)
        assertEquals("Sign in again in Settings for $A. Confirmed items are kept.", run.notice(cancelled = false))
    }

    @Test
    fun anItemThatCannotBeStagedFailsForEveryAccountThatLacksIt() {
        queue(item("one").with(A) { it.copy(key = "old-key", status = "Backed up") })
        val run = run()
        run.preparing("one")
        assertEquals("Preparing", row("one").record(B).status)
        assertEquals("Backed up", row("one").record(A).status)

        run.unstaged("one", "Could not upload. Check connection and sign-in.")

        assertEquals("Could not upload. Check connection and sign-in.", row("one").record(B).status)
        assertEquals("Backed up", row("one").record(A).status)
        assertTrue(run.failed)
    }

    @Test
    fun aMeteredNetworkCapsEveryAccount() {
        metered = true
        queue(item("one"))
        run().send(staged("one"))
        assertEquals(listOf(2, 2), bridge.uploads.map { it.threads })
    }

    @Test
    fun eachAccountGetsItsOwnAlbum() {
        queue(item("one", album = "Camera"))
        val run = run()
        run.send(staged("one"))
        run.addMemberships()

        assertEquals(listOf(A, B), bridge.albums.map { it.first })
        for ((account, request) in bridge.albums) {
            assertEquals("key-$account-one", request.getJSONArray("media_keys").getString(0))
            assertEquals("Camera", request.getJSONObject("album").getString("name"))
            assertEquals("album-of-$account", row("one").record(account).albumId)
            assertEquals("Added", row("one").record(account).membership)
        }
    }

    /** A folder's items that already have the account's key, in the album [albumId] or none. */
    private fun backedUp(id: String, albumId: String) =
        item(id, album = "Camera").with(A) {
            it.copy(key = "key-$id", albumId = albumId, membership = if (albumId.isBlank()) "" else "Added")
        }

    @Test
    fun aNewItemOfAMirroredFolderJoinsItsAlbumInsteadOfMakingAnother() {
        store.include(B, false)
        queue(backedUp("old", "album-a"), backedUp("new", ""))

        run().addMemberships()

        val album = bridge.albums.single().second.getJSONObject("album")
        assertEquals("album-a", album.getString("id"))
        assertFalse(album.has("name"))
        assertEquals("Added", row("new").record(A).membership)
    }

    @Test
    fun aPhotoThatLeftThePhoneIsNotReadForAnotherAccount() {
        queue(backedUp("old", "album-a").copy(gone = true), item("new", album = "Camera"))

        val run = run()

        assertEquals(listOf("new"), run.uploadQueue().map { it.id })
        assertEquals(emptySet<String>(), run.wanting("old"))
    }

    @Test
    fun aFolderAlreadySplitOverTwoAlbumsAddsToTheOneHoldingMost() {
        store.include(B, false)
        queue(
            backedUp("a", "album-old"), backedUp("b", "album-main"), backedUp("c", "album-main"),
            backedUp("new", ""),
        )

        run().addMemberships()

        assertEquals("album-main", bridge.albums.single().second.getJSONObject("album").getString("id"))
    }

    /**
     * What 0.6.4 leaves after four backups that each added a photo: each new one made an album,
     * first marking the whole folder "Creating remote album", and only its own row was put right.
     * [fifth] was then refused for having two ids pending, and [sixth] was waiting to upload when
     * an album was made, so it carries the folder's mark without an id.
     */
    private fun leftByTheOldBuild() {
        oldQueue(
            oldRow("first", "album-1", "Creating remote album", "Attempted"),
            oldRow("second", "album-2", "Creating remote album", "Attempted"),
            oldRow("third", "album-1", "Creating remote album", "Attempted"),
            oldRow("fourth", "album-3", "Added", "Acknowledged"),
            oldRow("fifth", "", "", ""),
            oldRow("sixth", "", "Creating remote album", "Attempted"),
        )
    }

    private fun oldRow(id: String, albumId: String, membership: String, creation: String, folder: String = "Camera") =
        JSONObject()
            .put("id", id).put("uri", "content://media/$id").put("name", "$id.jpg")
            .put("albumName", folder).put("folderId", "external:$folder")
            .put(
                "records",
                JSONObject().put(
                    A,
                    JSONObject().put("status", "Backed up").put("key", "key-$id").put("albumId", albumId)
                        .put("membership", membership).put("albumCreation", creation),
                ),
            )

    /** A queue file with no folder albums in it, read as the app reads it at start. */
    private fun oldQueue(vararg rows: JSONObject) {
        store.include(B, false)
        val older = JSONObject(QueueCodec.encode(store.state.value)).apply { remove("albums") }
        older.put("items", JSONArray(rows.toList()))
        store.update { QueueCodec.decode(older.toString()) }
    }

    @Test
    fun aFolderTheOldBuildSplitTakesNewItemsAgain() {
        leftByTheOldBuild()
        val run = run()

        run.addMemberships()

        val request = bridge.albums.single().second
        assertEquals("album-1", request.getJSONObject("album").getString("id"))
        assertEquals(
            "what is in an album already is not sent again: it may have been taken out by hand",
            "[\"key-fifth\",\"key-sixth\"]",
            request.getJSONArray("media_keys").toString(),
        )
        assertFalse(run.failed)
        assertTrue(store.state.value.items.none { it.needsAlbum(A) })
    }

    @Test
    fun eachFolderAddsToItsOwnAlbumNeverAnothers() {
        store.include(B, false)
        fun inFolder(folder: String, id: String, albumId: String) =
            backedUp(id, albumId).copy(albumName = folder, folderId = "external:$folder")
        queue(
            inFolder("Camera", "c1", "album-camera"),
            inFolder("Camera", "c2", "album-camera"),
            inFolder("Holiday", "h1", "album-holiday"),
            inFolder("Holiday", "h-new", ""),
            inFolder("Scans", "s-new", ""),
        )

        run().addMemberships()

        val albums = bridge.albums.map { it.second.getJSONObject("album") }
        assertEquals("album-holiday", albums[0].getString("id"))
        assertFalse("a folder with no album yet gets its own", albums[1].has("id"))
        assertEquals("Scans", albums[1].getString("name"))
    }

    private fun camera(vararg ids: String) =
        store.replaceFolderFor(
            store.state.value.generation, DeviceFolder("Camera", "Camera", ids.size),
            ids.map { DeviceMedia("external:$it", "content://media/$it", "$it.jpg") }, byPerson = false,
        )

    private fun trip(vararg ids: String) =
        store.replaceFolderFor(
            store.state.value.generation, DeviceFolder("Trip", "Trip", ids.size),
            ids.map { DeviceMedia("external:$it", "content://media/$it", "$it.jpg") }, byPerson = false,
        )

    private fun confirmAll() =
        store.updateRecords(store.state.value.generation, A, store.state.value.items.map { it.id }.toSet()) {
            if (it.key.isNotBlank()) it else it.copy(key = "key-new-${System.nanoTime()}")
        }

    private fun backUpAlbums() {
        confirmAll()
        run().addMemberships()
    }

    @Test
    fun aFolderKeepsItsAlbumWhenEveryPhotoInItMovesAway() {
        store.include(B, false)
        camera("1")
        backUpAlbums()

        camera()
        trip("1")
        camera("2")
        backUpAlbums()

        val albums = bridge.albums.map { it.second.getJSONObject("album") }
        assertEquals("one Camera album, ever", 1, albums.count { it.optString("name") == "Camera" })
        assertEquals("album-of-$A", albums.single { it.has("id") }.getString("id"))
    }

    @Test
    fun aFolderKeepsItsAlbumWhenItsPhotosAreTakenOffTheList() {
        store.include(B, false)
        camera("1")
        backUpAlbums()

        store.removeItem("external:1")
        camera("1", "2")
        backUpAlbums()

        assertEquals("album-of-$A", asked().getString("id"))
    }

    /** The photo moves from Camera to Trip while Camera's album request is out. */
    private fun movedMidRequest(vararg events: JSONObject) {
        store.include(B, false)
        camera("1")
        confirmAll()
        run().addMemberships()
        camera("1", "2")
        confirmAll()
        bridge.albumScript = {
            camera("1")
            trip("2")
            events.toList()
        }
        run(selection = setOf("external:2")).addMemberships()
    }

    private fun assertLeftForTrip() {
        val moved = row("external:2")
        assertEquals("Trip", moved.folderId)
        assertEquals("" to "", moved.record(A).let { it.albumId to it.membership })
        assertTrue(moved.actionable(A))
    }

    @Test
    fun anAlbumsAnswerDoesNotFollowAPhotoIntoAnotherFolder() {
        movedMidRequest(JSONObject().put("type", "album").put("album_id", "album-of-$A"))

        assertLeftForTrip()
        assertEquals("album-of-$A", album(folder = "Camera")!!.id)
        assertNull(album(folder = "Trip"))
    }

    @Test
    fun aRefusedAlbumDoesNotMarkAPhotoThatMovedOn() {
        movedMidRequest(notFound)

        assertLeftForTrip()
    }

    @Test
    fun aFailedAlbumCallDoesNotMarkAPhotoThatMovedOn() {
        movedMidRequest(refusal("503 Server Error: unavailable"))

        assertLeftForTrip()
    }

    @Test
    fun aDyingAlbumCallDoesNotMarkAPhotoThatMovedOn() {
        bridge.albumDiesAfter = false
        store.include(B, false)
        camera("1")
        confirmAll()
        bridge.albumScript = {
            camera()
            trip("1")
            error("synthetic")
        }
        run().addMemberships()

        assertEquals("", row("external:1").record(A).membership)
    }

    @Test
    fun aCreationTheOldBuildNeverHeardBackAboutIsNotRepeated() {
        oldQueue(
            oldRow("asked", "", "Creating remote album", "Attempted"),
            oldRow("later", "", "", ""),
        )
        assertEquals(FolderAlbum(A, "external:Camera"), album())

        run().addMemberships()

        assertTrue("no second album by that name", bridge.albums.isEmpty())
        assertEquals(ItemRecord.CREATE_REVIEW, row("later").record(A).membership)
    }

    /** A photo an album refused once, or for good, then moved to another watched folder. */
    private fun movedAfterRefusal(change: (ItemRecord) -> ItemRecord): ItemRecord {
        store.include(B, false)
        camera("1")
        store.updateRecords(store.state.value.generation, A, setOf("external:1"), change)
        camera()
        trip("1")
        return row("external:1").also { assertEquals("Trip", it.folderId) }.record(A)
    }

    @Test
    fun aPhotoWaitingToUploadAgainStillSkipsTheHashCheckAfterItMoves() {
        val record = movedAfterRefusal { it.copy(lost = 1, force = true) }

        assertEquals(1 to true, record.lost to record.force)
    }

    @Test
    fun aPhotoSetAsideStaysSetAsideAfterItMoves() {
        val record = movedAfterRefusal { it.copy(key = "key-1", lost = 2, notAccepted = true) }

        assertTrue(record.notAccepted)
        assertEquals(2, record.lost)
        assertEquals(ItemRecord.NOT_ACCEPTED, record.membership)
    }

    @Test
    fun aRemovedAccountsFolderAlbumsGoWithIt() {
        camera("1")
        backUpAlbums()

        store.remove(A)

        assertTrue(store.state.value.albums.none { it.account == A })
    }

    @Test
    fun aSplitFoldersAlbumIsTheOneHoldingMostAndOnATieTheNewestListed() {
        oldQueue(
            oldRow("a", "album-2", "Added", "Acknowledged"),
            oldRow("b", "album-1", "Added", "Acknowledged"),
            oldRow("c", "album-9", "Added", "Acknowledged", folder = "Trip"),
            oldRow("d", "album-8", "Added", "Acknowledged", folder = "Trip"),
            oldRow("e", "album-8", "Added", "Acknowledged", folder = "Trip"),
        )

        assertEquals("album-2", album()!!.id)
        assertEquals("album-8", album(folder = "external:Trip")!!.id)
    }

    @Test
    fun aFolderAlbumIsReadBeforeRowsListedTwiceAreMerged() {
        // 0.6.4 left a moved photo listed under both folders; reading merges them into one row.
        oldQueue(
            oldRow("moved", "album-camera", "Added", "Acknowledged"),
            oldRow("moved", "", "", "", folder = "Trip"),
        )

        assertEquals(1, store.state.value.items.size)
        assertEquals("album-camera", album()!!.id)
    }

    @Test
    fun aCreationThatNeverAnsweredStillNeedsReviewWhenItsPhotosAreGone() {
        store.include(B, false)
        camera("1")
        confirmAll()
        bridge.albumThrows = true
        run().addMemberships()
        bridge.albumThrows = false

        camera()
        trip("1")
        camera("2")
        confirmAll()
        val before = bridge.albums.size
        run(selection = setOf("external:2")).addMemberships()

        assertEquals("no second album by that name", before, bridge.albums.size)
        assertEquals(ItemRecord.CREATE_REVIEW, row("external:2").record(A).membership)
    }

    private fun refusal(message: String) =
        JSONObject().put("type", "fatal").put("kind", "internal").put("message", message)

    private val notFound = refusal("404 Client Error: Not Found for url: https://photosdata-pa.googleapis.com/x")

    @Test
    fun aStoredAlbumGoogleNoLongerHasWaitsForThePersonInsteadOfFailingForEver() {
        store.include(B, false)
        queue(backedUp("old", "album-a"), backedUp("new", ""))
        bridge.albumEvents = listOf(notFound)

        run().addMemberships()

        assertEquals(ItemRecord.ALBUM_GONE, row("new").record(A).membership)
        assertFalse(row("new").actionable(A))
        assertEquals("the old one stays as it was", "Added", row("old").record(A).membership)

        store.update { it.copy(items = it.items + backedUp("later", "")) }
        run().addMemberships()

        assertEquals("the dead id is not asked again", 1, bridge.albums.size)
        assertEquals(ItemRecord.ALBUM_GONE, row("later").record(A).membership)
    }

    private fun assertRetried(events: List<JSONObject>) {
        store.include(B, false)
        queue(backedUp("old", "album-a"), backedUp("new", ""))
        bridge.albumEvents = events
        run().addMemberships()
        assertEquals("Album retry needed", row("new").record(A).membership)
        assertEquals(FolderAlbum(A, "external:Camera", "album-a"), album())
    }

    @Test
    fun aServerErrorIsRetried() = assertRetried(listOf(refusal("503 Server Error: unavailable")))

    @Test
    fun aRefusalThatIsNotA404DoesNotMeanTheAlbumIsGone() =
        assertRetried(listOf(refusal("403 Client Error: Forbidden for url: https://photosdata-pa.googleapis.com/x")))

    @Test
    fun a404UnderASignInNetworkOrRateLimitFailureDoesNotMeanTheAlbumIsGone() {
        store.include(B, false)
        for (kind in listOf("auth", "network", "rate_limit")) {
            queue(backedUp("old", "album-a"), backedUp("new", ""))
            bridge.albumEvents = listOf(JSONObject(notFound.toString()).put("kind", kind))
            run().addMemberships()
            assertEquals(kind, "Album retry needed", row("new").record(A).membership)
            assertFalse(kind, album()!!.gone)
        }
    }

    @Test
    fun a404ToACreateByNameDoesNotMeanAnAlbumIsGone() {
        store.include(B, false)
        queue(backedUp("new", ""))
        bridge.albumEvents = listOf(notFound)

        run().addMemberships()

        assertEquals("Album retry needed", row("new").record(A).membership)
        // Google refused the create, so there is no album to ask the person about.
        assertNull(album())
    }

    private fun creating(vararg events: JSONObject) {
        store.include(B, false)
        queue(backedUp("new", ""))
        bridge.albumEvents = events.toList()
        run().addMemberships()
    }

    private val stoppedEvent = JSONObject().put("type", "stopped")

    private fun assertCreatedNextRun() {
        assertNull(album())
        bridge.albumEvents = null
        val before = bridge.albums.size
        run().addMemberships()
        assertEquals(before + 1, bridge.albums.size)
        assertEquals("Camera", asked().getString("name"))
        assertEquals("Added", row("new").record(A).membership)
    }

    @Test
    fun aStopBeforeTheCreateWasSentLeavesNothingToReview() {
        // As the bridge answers a stop during sign-in, or between the halves of a refused create.
        creating(stoppedEvent)

        assertEquals("Pending album", row("new").record(A).membership)
        assertCreatedNextRun()
    }

    @Test
    fun aStopWhileDeadPhotosAreBeingSearchedOutLeavesNothingToReview() {
        store.include(B, false)
        queue(backedUp("dead", ""), backedUp("new", ""))
        bridge.albumEvents = listOf(missing("key-dead"), stoppedEvent)
        run().addMemberships()

        assertCreatedNextRun()
    }

    @Test
    fun aCancelTheAdapterAnswersWithoutAWordLeavesNothingToReview() {
        store.include(B, false)
        queue(backedUp("new", ""))
        // android_bridge returns at once for a cancelled request, without an event.
        bridge.albumScript = {
            cancellation.set(true)
            emptyList()
        }

        run().addMemberships()

        cancellation.set(false)
        bridge.albumScript = null
        assertCreatedNextRun()
    }

    @Test
    fun aCreateAnsweredWithoutAWordStaysWithThePerson() {
        // gpmc_bridge says nothing when create_album answers with a blank id: the album
        // may well exist.
        creating()

        assertEquals(FolderAlbum(A, "external:Camera"), album())
        bridge.albumEvents = null
        run().addMemberships()
        assertEquals("not asked by name again", 1, bridge.albums.size)
    }

    @Test
    fun aCreateThatRefusedOnlySomePhotosAndNamedNoAlbumStaysWithThePerson() {
        store.include(B, false)
        queue(backedUp("dead", ""), backedUp("new", ""))
        bridge.albumEvents = listOf(missing("key-dead"))

        run().addMemberships()

        assertEquals(FolderAlbum(A, "external:Camera"), album())
    }

    @Test
    fun aRefusedSignInOrARateLimitMeansNoAlbumWasMade() {
        for (kind in listOf("auth", "rate_limit", "request")) {
            creating(refusal("$kind refused").put("kind", kind))
            assertNull(kind, album())
        }
    }

    @Test
    fun aRefusalThrownOutOfTheBridgeStillMeansNoAlbumWasMade() {
        store.include(B, false)
        queue(backedUp("new", ""))
        bridge.albumEvents = listOf(refusal("refused").put("kind", "auth"))
        bridge.albumDiesAfter = true

        run().addMemberships()

        assertNull(album())
    }

    @Test
    fun aCreateCutShortByAnythingElseStaysWithThePerson() {
        for (cut in listOf(refusal("503 Server Error: unavailable"), refusal("connection lost").put("kind", "network"))) {
            store.update { it.copy(albums = emptyList()) }
            creating(cut)
            assertEquals(cut.getString("message"), FolderAlbum(A, "external:Camera"), album())
        }
    }

    private fun albumEvent(id: String, vararg keys: String) =
        JSONObject().put("type", "album").put("album_id", id).put("media_keys", JSONArray(keys.toList()))

    private fun missing(vararg keys: String) =
        JSONObject().put("type", "missing_media").put("media_keys", JSONArray(keys.toList()))

    @Test
    fun everyAlbumRequestAsksTheBridgeToFindPhotosGoogleNoLongerHas() {
        store.include(B, false)
        queue(backedUp("new", ""))
        run().addMemberships()
        assertTrue(asked().getBoolean("split_missing"))
        assertFalse("a create Google never answered is not sent again", asked().getBoolean("retry_create"))

        queue(backedUp("old", "album-a"), backedUp("next", ""))
        run().addMemberships()
        assertTrue(asked().getBoolean("split_missing"))
        assertEquals("album-a", asked().getString("id"))
    }

    private val notAccepted = "Google Photos did not accept this photo into the album"

    /** The album takes every key except these. */
    private fun albumRefuses(vararg dead: String) {
        bridge.albumScript = { request ->
            val keys = requested(request)
            val missed = keys.filter { it in dead }
            listOfNotNull(
                if (missed.isEmpty()) null else missing(*missed.toTypedArray()),
                albumEvent("album-a", *(keys - missed.toSet()).toTypedArray()),
            )
        }
    }

    @Test
    fun aPhotoTheAlbumWouldNotTakeGoesUpAgainWithoutTheHashCheck() {
        store.include(B, false)
        queue(backedUp("old", "album-a"), backedUp("dead", ""), backedUp("live", ""))
        albumRefuses("key-dead")
        val run = run()

        run.addMemberships()

        assertEquals("Added", row("live").record(A).membership)
        assertEquals("the upload is forgotten", "", row("dead").record(A).key)
        assertTrue(row("dead").needsUpload(A))
        assertEquals("Uploads again with the next backup", row("dead").status(A))
        assertTrue("an automatic run tries again", run.failed)
        assertEquals(
            "Google Photos did not accept 1 photo into an album. It uploads again with the next backup.",
            run.notice(cancelled = false),
        )
        assertEquals(FolderAlbum(A, "external:Camera", "album-a"), album())

        val next = run()
        next.send(staged("dead"))
        next.addMemberships()

        assertEquals(listOf("dead"), bridge.uploads.last().ids)
        assertEquals("only that photo skips the hash check", listOf(true), bridge.uploads.last().forced)
        assertEquals("album-a" to "Added", row("dead").record(A).let { it.albumId to it.membership })
        assertFalse(row("dead").record(A).force)
        assertFalse(next.failed)
    }

    @Test
    fun anUploadAgainThatFailsIsReportedAsAFailureNotAsARefusal() {
        store.include(B, false)
        queue(backedUp("old", "album-a"), backedUp("dead", ""))
        albumRefuses("key-dead")
        run().addMemberships()
        bridge.next[A] = { ids, emit ->
            ids.forEach { emit(JSONObject().put("type", "item_failed").put("id", it).put("message", "503")) }
        }
        val next = run()

        next.send(staged("dead"))

        assertEquals("Some items need attention. Start again to retry.", next.notice(cancelled = false))
    }

    @Test
    fun aPhotoRefusedAfterTwoMoreUploadsWaitsForThePerson() {
        store.include(B, false)
        queue(backedUp("old", "album-a"), backedUp("odd", ""))
        // Google hands the same key back each time, and the album refuses it each time.
        bridge.albumScript = { listOf(missing(*requested(it).toTypedArray()), albumEvent("album-a")) }
        fun round() {
            val run = run()
            if (row("odd").needsUpload(A)) run.send(staged("odd"))
            run.addMemberships()
        }

        repeat(2) {
            round()
            assertTrue("round $it uploads it again", row("odd").needsUpload(A))
        }
        round()

        assertEquals(notAccepted, row("odd").status(A))
        assertFalse(row("odd").needsWork(A))
        assertFalse(row("odd").actionable(A))
        assertEquals("the key stays: nothing says the photo is gone", "key-$A-odd", row("odd").record(A).key)
        val sent = bridge.albums.size
        round()
        assertEquals("it is in no later request", sent, bridge.albums.size)
        assertEquals(2, bridge.uploads.size)
        assertEquals(
            "1 photo is not in its album: Google Photos did not accept it. Confirmed items are kept.",
            store.state.value.doneNotice(store.state.value.included),
        )
        val kept = QueueCodec.decode(QueueCodec.encode(store.state.value)).items.first { it.id == "odd" }.record(A)
        assertEquals(row("odd").record(A), kept)

        store.retryRefused(A, "odd")

        assertTrue(row("odd").actionable(A))
        round()
        assertTrue("it has its two uploads again", row("odd").needsUpload(A))
    }

    @Test
    fun aRefusedPhotoThatLeftThePhoneCannotGoUpAgainAndWaits() {
        store.include(B, false)
        queue(backedUp("old", "album-a"), backedUp("left", "").copy(gone = true))
        albumRefuses("key-left")

        run().addMemberships()

        assertEquals("key-left", row("left").record(A).key)
        assertEquals(notAccepted, row("left").status(A))
    }

    @Test
    fun aRefusedPhotoWhoseFileNoLongerOpensKeepsItsKey() {
        store.include(B, false)
        // Deleted from the phone since its folder was last listed: the row does not know.
        queue(backedUp("old", "album-a"), backedUp("deleted", ""))
        unreadable = setOf("deleted")
        albumRefuses("key-deleted")

        run().addMemberships()

        assertEquals("key-deleted", row("deleted").record(A).key)
        assertEquals(notAccepted, row("deleted").status(A))
    }

    @Test
    fun aRefusedPhotoWaitingForItsFolderKeepsItsKey() {
        store.include(B, false)
        queue(backedUp("old", "album-a"), backedUp("unread", "").copy(uri = "", was = "external:9"))
        albumRefuses("key-unread")

        run().addMemberships()

        assertEquals("key-unread", row("unread").record(A).key)
        assertEquals(notAccepted, row("unread").status(A))
    }

    @Test
    fun theUploadCountAndTheForcedFlagAreSaved() {
        store.include(B, false)
        queue(backedUp("old", "album-a"), backedUp("dead", ""))
        albumRefuses("key-dead")
        run().addMemberships()

        val kept = QueueCodec.decode(QueueCodec.encode(store.state.value)).items.first { it.id == "dead" }.record(A)

        assertEquals(1, kept.lost)
        assertTrue(kept.force)
    }

    @Test
    fun onlyTheKeysTheBridgeListsCountAsAdded() {
        store.include(B, false)
        queue(backedUp("old", "album-a"), backedUp("in", ""), backedUp("out", ""))
        bridge.albumEvents = listOf(albumEvent("album-a", "key-in"), refusal("503 Server Error: unavailable"))

        run().addMemberships()

        assertEquals("album-a" to "Added", row("in").record(A).let { it.albumId to it.membership })
        assertEquals("" to "Album retry needed", row("out").record(A).let { it.albumId to it.membership })
    }

    @Test
    fun aRequestThatDiesAfterMakingTheAlbumKeepsWhatItHeard() {
        store.include(B, false)
        queue(backedUp("in", ""), backedUp("out", ""))
        bridge.albumEvents = listOf(albumEvent("album-new", "key-in"))
        bridge.albumDiesAfter = true

        run().addMemberships()

        assertEquals("Added", row("in").record(A).membership)
        assertEquals("the album is known, so it is simply added to again", "Album retry needed", row("out").record(A).membership)
        assertEquals("album-new", album()!!.id)
    }

    @Test
    fun a404AfterPartOfTheRequestWentInDoesNotMeanTheAlbumIsGone() {
        store.include(B, false)
        queue(backedUp("old", "album-a"), backedUp("in", ""), backedUp("out", ""))
        bridge.albumEvents = listOf(albumEvent("album-a", "key-in"), notFound)

        run().addMemberships()

        assertEquals("Album retry needed", row("out").record(A).membership)
        assertFalse(album()!!.gone)
    }

    @Test
    fun a404WithDeadPhotosFoundIsTriedAgainWithoutThemBeforeTheAlbumIsCalledGone() {
        store.include(B, false)
        queue(backedUp("old", "album-a"), backedUp("dead", ""), backedUp("other", ""))
        // As the bridge words a request whose read-backs ran out, or an album that is gone too.
        bridge.albumEvents = listOf(missing("key-dead"), albumEvent("album-a"), notFound)
        run().addMemberships()

        assertTrue(row("dead").needsUpload(A))
        assertEquals("Album retry needed", row("other").record(A).membership)
        assertFalse(album()!!.gone)

        bridge.albumEvents = listOf(notFound)
        run().addMemberships()

        assertTrue(album()!!.gone)
        assertEquals(ItemRecord.ALBUM_GONE, row("other").record(A).membership)
        assertTrue(store.confirmAlbumCreateRetry(A, "external:Camera"))
        assertFalse("retrying the album does not send the refused key", row("dead").needsAlbum(A))
    }

    private fun requested(request: JSONObject) =
        request.getJSONArray("media_keys").let { a -> (0 until a.length()).map(a::getString) }

    @Test
    fun aLargeRequestsBare404IsAskedAgainSmallBeforeTheAlbumIsCalledGone() {
        waiting(100)
        // As the bridge answers when very many photos were deleted from Google Photos: it gives
        // up searching and passes the 404 on. A small request is searched to the end.
        bridge.albumScript = { request ->
            val keys = requested(request)
            if (keys.size > 16) listOf(notFound)
            else listOf(missing(*keys.toTypedArray()), albumEvent("album-a"))
        }

        run().addMemberships()

        assertEquals(listOf(100, 16), bridge.albums.map { requested(it.second).size })
        assertFalse(album()!!.gone)
        assertEquals(16, store.state.value.items.count { it.record(A).force })
        assertEquals("Album retry needed", row("n99").record(A).membership)
    }

    @Test
    fun aPhotoThatMovedOnIsNeitherAskedForAgainNorMarkedWithTheOldFoldersAlbum() {
        waiting(100)
        var asked = 0
        bridge.albumScript = {
            // The first of the small request's photos, and one past it, move while the large one is out.
            if (asked++ == 0) store.update { state ->
                state.copy(items = state.items.map { row ->
                    if (row.id !in listOf("n0", "n99")) row
                    else row.copy(folderId = "external:Trip", albumName = "Trip")
                        .with(A) { it.copy(membership = "") }
                })
            }
            listOf(notFound)
        }

        run().addMemberships()

        val small = requested(bridge.albums.last().second)
        assertEquals(16, small.size)
        assertFalse("key-n0" in small)
        assertEquals("" to "", row("n0").record(A).membership to row("n99").record(A).membership)
        assertEquals(ItemRecord.ALBUM_GONE, row("n98").record(A).membership)
    }

    @Test
    fun aDeletedAlbumStays404ToTheSmallRequestAndEveryWaitingPhotoSaysSo() {
        waiting(100)
        bridge.albumEvents = listOf(notFound)

        run().addMemberships()

        assertEquals(listOf(100, 16), bridge.albums.map { requested(it.second).size })
        assertTrue(album()!!.gone)
        assertEquals(100, store.state.value.items.count { it.record(A).membership == ItemRecord.ALBUM_GONE })
    }

    @Test
    fun aCreationThatFoundEveryPhotoGoneLeavesNothingToReview() {
        store.include(B, false)
        queue(backedUp("dead", ""))
        bridge.albumEvents = listOf(missing("key-dead"))

        run().addMemberships()

        assertTrue(row("dead").needsUpload(A))
        assertNull("nothing was created", album())
        assertFalse(row("dead").record(A).albumNeedsReview)
    }

    @Test
    fun aRefusedKeyIsForgottenInEveryFolderThatHoldsIt() {
        store.include(B, false)
        queue(
            backedUp("one", ""),
            item("copy", album = "Trip").with(A) { it.copy(key = "key-one") },
        )
        bridge.albumEvents = listOf(missing("key-one"))

        run().addMemberships()

        assertEquals(1, bridge.albums.size)
        assertTrue(row("copy").needsUpload(A))
    }

    @Test
    fun aForgottenKeyIsNotHandedBackByTheSameBytes() {
        store.include(B, false)
        // Another row still holds the dead key: its folder has not asked yet.
        queue(
            item("kept", "same").with(A) { it.copy(key = "dead-key") },
            item("again", "same").with(A) { it.copy(lost = 1, force = true) },
        )

        run().send(staged("again"))

        assertEquals(listOf("again"), bridge.uploads.single().ids)
        assertEquals("key-$A-again", row("again").record(A).key)
    }

    @Test
    fun theSameBytesUploadOnceAndSkipTheHashCheckIfEitherMust() {
        store.include(B, false)
        queue(item("first", "same"), item("second", "same").with(A) { it.copy(lost = 1, force = true) })

        run().send(staged("first", "second"))

        assertEquals(listOf("first"), bridge.uploads.single().ids)
        assertEquals(listOf(true), bridge.uploads.single().forced)
        assertFalse(row("second").record(A).force)
    }

    @Test
    fun reviewAndRetryForgetsTheDeadAlbumAndMakesANewOne() {
        store.include(B, false)
        queue(backedUp("old", "album-a"), backedUp("new", ""))
        bridge.albumEvents = listOf(notFound)
        run().addMemberships()

        assertTrue(store.confirmAlbumCreateRetry(A, "external:Camera"))
        bridge.albumEvents = null
        run().addMemberships()

        val request = bridge.albums.last().second
        assertEquals("Camera", request.getJSONObject("album").getString("name"))
        assertEquals("[\"key-new\"]", request.getJSONArray("media_keys").toString())
        assertEquals("" to "Added", row("old").record(A).let { it.albumId to it.membership })
        assertEquals("album-of-$A", row("new").record(A).albumId)
    }

    @Test
    fun aRefusedAlbumCanBeTriedAgainAsItIs() {
        store.include(B, false)
        queue(backedUp("old", "album-a"), backedUp("new", ""))
        // As the bridge ends a request whose check of the refused photo was not answered.
        bridge.albumEvents = listOf(notFound)
        run().addMemberships()

        assertTrue(store.tryAlbumAgain(A, "external:Camera"))
        assertTrue(row("new").actionable(A))
        bridge.albumEvents = null
        run().addMemberships()

        assertEquals("album-a", asked().getString("id"))
        assertFalse(asked().has("name"))
        assertEquals("album-a" to "Added", row("new").record(A).let { it.albumId to it.membership })
        assertEquals("the old one is untouched", "album-a", row("old").record(A).albumId)
        assertFalse(album()!!.gone)
    }

    @Test
    fun onlyARefusedAlbumCanBeTriedAgainAsItIs() {
        store.include(B, false)
        queue(backedUp("new", ""))
        bridge.albumThrows = true
        run().addMemberships()

        assertFalse("there is no album id to try", store.tryAlbumAgain(A, "external:Camera"))
        assertEquals(ItemRecord.CREATE_REVIEW, row("new").record(A).membership)
    }

    @Test
    fun retryingAGoneAlbumOfASplitFolderTakesTheOtherOneNotAThird() {
        store.include(B, false)
        queue(backedUp("a", "album-main"), backedUp("b", "album-main"), backedUp("c", "album-other"), backedUp("new", ""))
        bridge.albumEvents = listOf(notFound)
        run().addMemberships()
        assertEquals(FolderAlbum(A, "external:Camera", "album-main", gone = true), album())

        assertTrue(store.confirmAlbumCreateRetry(A, "external:Camera"))
        bridge.albumEvents = null
        run().addMemberships()

        assertEquals("album-other", asked().getString("id"))
        assertEquals("only the refused id is forgotten", "album-other", row("c").record(A).albumId)
        assertEquals("" to "Added", row("a").record(A).let { it.albumId to it.membership })
        assertEquals("[\"key-new\"]", bridge.albums.last().second.getJSONArray("media_keys").toString())
    }

    @Test
    fun retryingOneFoldersAlbumLeavesEveryOtherRecordAlone() {
        queue(
            backedUp("new", ""),
            backedUp("t", "album-trip").copy(albumName = "Trip", folderId = "external:Trip"),
        )
        val camera = FolderAlbum(A, "external:Camera", "album-a", gone = true)
        val forB = FolderAlbum(B, "external:Camera", "album-b", gone = true)
        store.update { it.copy(albums = it.albums + camera + forB) }

        assertTrue(store.confirmAlbumCreateRetry(A, "external:Camera"))

        assertEquals(setOf(FolderAlbum(A, "external:Trip", "album-trip"), forB), store.state.value.albums.toSet())
    }

    /** A mirrored folder with [count] uploaded photos that are not in its album yet. */
    private fun waiting(count: Int) {
        store.include(B, false)
        queue(backedUp("old", "album-a"), *Array(count) { backedUp("n$it", "") })
    }

    private fun sent() = bridge.albums.sumOf { it.second.getJSONArray("media_keys").length() }

    private fun held() = store.state.value.items.count { it.record(A).albumHold == ItemRecord.HELD }

    @Test
    fun anAutomaticRunAddsUpTo25PhotosToAnAlbumThatExists() {
        waiting(25)

        run(automatic = true).addMemberships()

        assertEquals(25, sent())
        assertEquals(0, held())
    }

    @Test
    fun moreThan25AtOnceWaitForThePersonAndNoneAreSent() {
        waiting(26)
        val run = run(automatic = true)

        run.addMemberships()

        assertEquals(0, sent())
        assertEquals(26, held())
        assertFalse(run.failed)
        assertTrue(store.state.value.items.none { it.actionable(A) })
        assertEquals("Some photos wait for you. Confirmed items are kept.", run.notice(cancelled = false))
        assertEquals(
            listOf(HeldAlbum(A, "external:Camera", "Camera", 26)),
            store.state.value.heldAlbums(),
        )
    }

    @Test
    fun whatIsHeldStaysHeldWhileNewPhotosGoIn() {
        waiting(26)
        run(automatic = true).addMemberships()
        store.update { it.copy(items = it.items + backedUp("later", "")) }

        run(automatic = true).addMemberships()
        run().addMemberships()

        assertEquals("Start backup does not send them either", 1, sent())
        assertEquals(26, held())
    }

    @Test
    fun addThemSendsWhatWasHeld() {
        waiting(26)
        run(automatic = true).addMemberships()

        store.addHeld(A, "external:Camera")
        run(automatic = true).addMemberships()

        assertEquals(26, sent())
        assertEquals(0, held())
        assertTrue(store.state.value.items.none { it.needsAlbum(A) })
    }

    @Test
    fun skipKeepsThemOutOfTheAlbumForGood() {
        waiting(26)
        run(automatic = true).addMemberships()

        store.skipHeld(A, "external:Camera")
        run().addMemberships()

        assertEquals(0, sent())
        assertTrue(store.state.value.items.none { it.needsWork(A) })
        assertEquals("Skipped", row("n0").record(A).membership)
    }

    @Test
    fun aBackupThePersonStartedIsNotAnAutomaticOne() {
        waiting(30)
        val state = store.state.value

        val plan = RunPlan.manual(state, state.items.map { it.id }.toSet())!!
        plan.accountRun(
            store, state.generation, bridge, cancellation,
            stopped = { false }, metered = { false }, onProgress = { _, _ -> }, readable = { true },
        ).addMemberships()

        assertEquals(30, sent())
        assertEquals(0, held())
        assertNull("nothing of it is left", RunPlan.manual(store.state.value, setOf("old")))
    }

    @Test
    fun makingAnotherAlbumLeavesSkippedAndHeldPhotosAsTheyWere() {
        store.include(B, false)
        fun decided(id: String, hold: String, said: String) =
            backedUp(id, "").with(A) { it.copy(albumHold = hold, membership = said) }
        queue(
            decided("skipped", ItemRecord.SKIPPED, "Skipped"),
            decided("held", ItemRecord.HELD, "Waiting for Add Them or Skip"),
            backedUp("new", ""),
        )

        run().addMemberships()

        assertEquals("Skipped", row("skipped").record(A).membership)
        assertEquals("Waiting for Add Them or Skip", row("held").record(A).membership)
    }

    @Test
    fun aDeadAlbumIsSaidBeforeAnyQuestionAboutHowManyToAdd() {
        waiting(26)
        store.update { it.copy(albums = listOf(FolderAlbum(A, "external:Camera", "album-a", gone = true))) }

        run(automatic = true).addMemberships()

        assertEquals(0, held())
        assertEquals(ItemRecord.ALBUM_GONE, row("n25").record(A).membership)
    }

    @Test
    fun aNewAlbumAndAStartedBackupHaveNoLimit() {
        store.include(B, false)
        queue(*Array(30) { backedUp("n$it", "") })
        run(automatic = true).addMemberships()
        assertEquals(30, sent())

        waiting(30)
        bridge.albums.clear()
        run().addMemberships()
        assertEquals(30, sent())
    }

    @Test
    fun anInterruptedAlbumCreationHoldsOnlyItsOwnAccount() {
        queue(
            item("one", album = "Camera")
                .with(A) { it.copy(key = "key-a") }
                .with(B) { it.copy(key = "key-b") },
        )
        store.update { it.copy(albums = listOf(FolderAlbum(A, "external:Camera"))) }
        val run = run()
        assertTrue(run.uploadQueue().isEmpty())
        run.addMemberships()
        assertEquals(listOf(B), bridge.albums.map { it.first })
        assertEquals("Remote album creation needs review", row("one").record(A).membership)
        assertEquals("Added", row("one").record(B).membership)

        assertTrue(store.confirmAlbumCreateRetry(A, "external:Camera"))
        assertEquals("Pending album", row("one").record(A).membership)
        assertNull(album(A))
        assertEquals("album-of-$B", album(B)!!.id)
    }

    @Test
    fun aRefusedOrUnreadableSignInIsRememberedForAutomaticRuns() {
        queue(item("one"))
        files.bytes.remove(store.state.value.account(A)!!.credential)
        val run = run()
        bridge.next[B] = { _, emit -> emit(JSONObject().put("type", "fatal").put("kind", "auth")) }

        run.send(staged("one"))

        assertEquals(listOf(true, true), store.state.value.accounts.map { it.signInNeeded })
    }

    @Test
    fun aRunThatLeavesAnAccountOutStillSaysItNeedsSigningIn() {
        queue(item("one"))
        store.signInRefused(store.state.value.generation, A)
        val run = run(accounts = store.state.value.automaticAccounts)

        run.send(staged("one"))

        assertEquals(listOf(B), bridge.uploads.map { it.account })
        assertEquals("Ready", row("one").record(A).status)
        assertEquals("Sign in again in Settings for $A. Confirmed items are kept.", run.notice(cancelled = false))
    }

    @Test
    fun aRunAndroidCutOffSaysNotFinishedRatherThanCancelled() {
        queue(item("one"), item("two"))
        val run = run()
        listOf("one", "two").forEach(run::preparing)
        bridge.next[A] = { ids, emit ->
            emit(confirmed(A, ids.first()))
            cancellation.set(true)
        }
        run.send(staged("one", "two"))
        run.finish(cancelled = true)

        run.cutOff(RunStop.SYSTEM)

        assertEquals("key-$A-one", row("one").record(A).key)
        assertEquals("Not finished. It continues later.", row("two").record(A).status)
    }

    @Test
    fun onlyAWriteToGoogleCountsAsARunThatMakesAPlanStale() {
        store.include(B, false)
        queue(item("unreadable"), item("known"), item("sent"))
        val before = store.state.value.backupRuns
        val run = run()
        run.unstaged("unreadable", "Could not upload. Select the item again or check storage.")
        bridge.next[A] = { ids, emit -> emit(confirmed(A, ids.single()).put("status", "existing")) }
        run.send(staged("known"))
        assertEquals(before, store.state.value.backupRuns)

        run.send(staged("sent"))
        run.addMemberships()

        assertEquals("once a run", before + 1, store.state.value.backupRuns)
    }

    @Test
    fun anAlbumCallIsAWriteEvenWhenItFails() {
        store.include(B, false)
        queue(backedUp("old", "album-a"), backedUp("new", ""))
        bridge.albumEvents = listOf(refusal("503 Server Error: unavailable"))
        val before = store.state.value.backupRuns

        run().addMemberships()

        assertEquals(before + 1, store.state.value.backupRuns)
    }

    @Test
    fun whatWasUploadingWhenAndroidCutTheRunOffGoesLastFromThenOn() {
        store.include(B, false)
        queue(item("video"), item("small"), item("other"))
        fun sized(vararg ids: String) =
            staged(*ids).map { StagedItem(it.item, it.file, if (it.item.id == "video") 900 else 10, it.sha256) }
        val run = run()
        ids().forEach(run::preparing)
        bridge.next[A] = { _, emit ->
            emit(
                JSONObject().put("type", "progress").put("id", "video").put("phase", "uploading")
                    .put("bytes_completed", 5).put("bytes_total", 900),
            )
            emit(confirmed(A, "small"))
            cancellation.set(true)
        }
        run.send(sized("video", "small", "other"))
        run.finish(cancelled = true)

        run.cutOff(RunStop.SYSTEM)

        assertEquals(listOf("other", "video"), run().uploadQueue().map { it.id })
        assertEquals(1, row("video").interrupted)
        cancellation.set(false)
        run().send(sized("other", "video"))
        assertEquals("behind the rest, though it is the largest", listOf("other", "video"), bridge.uploads.last().ids)
        assertEquals(1, saved("video").interrupted)
    }

    private fun saved(id: String) =
        QueueCodec.decode(String(files.bytes.getValue("queue.json"))).items.first { it.id == id }

    private fun uploading(id: String) =
        JSONObject().put("type", "progress").put("id", id).put("phase", "uploading")
            .put("bytes_completed", 5).put("bytes_total", 900)

    /** The stop reaches the worker while a video is going up: what was saved by then. */
    private fun stoppedByAndroid(reason: Int): Int {
        store.include(B, false)
        queue(item("video"), item("small"))
        val run = run()
        ids().forEach(run::preparing)
        var savedMidRequest = -1
        bridge.next[A] = { _, emit ->
            emit(uploading("video"))
            onRunStopped(run, cancellation, reason)
            savedMidRequest = saved("video").interrupted
        }
        run.send(staged("video", "small"))
        return savedMidRequest
    }

    @Test
    fun androidStoppingARunCancelsItAndSetsBackWhatWasUploading() {
        assertEquals(1, stoppedByAndroid(WorkInfo.STOP_REASON_FOREGROUND_SERVICE_TIMEOUT))
        assertTrue(cancellation.get())
    }

    @Test
    fun aStopThePersonAskedForSetsNothingBack() {
        assertEquals(0, stoppedByAndroid(WorkInfo.STOP_REASON_CANCELLED_BY_APP))
        assertTrue(cancellation.get())
    }

    @Test
    fun whatIsUploadingIsSetBackAsSoonAsAndroidSaysStopBeforeTheRequestReturns() {
        store.include(B, false)
        queue(item("video"), item("small"))
        val run = run()
        ids().forEach(run::preparing)
        var savedMidRequest = 0
        bridge.next[A] = { _, emit ->
            emit(uploading("video"))
            run.deferInFlight()
            savedMidRequest = saved("video").interrupted
            cancellation.set(true)
        }
        run.send(staged("video", "small"))
        run.finish(cancelled = true)

        run.cutOff(RunStop.SYSTEM)

        assertEquals("the process may not live to see the request return", 1, savedMidRequest)
        assertEquals("set back once, not once more", listOf(1, 0), listOf("video", "small").map { row(it).interrupted })
    }

    @Test
    fun aConditionThatLapsedSetsNothingBack() {
        store.include(B, false)
        queue(item("video"), item("small"))
        val run = run()
        ids().forEach(run::preparing)
        bridge.next[A] = { _, emit ->
            emit(uploading("video"))
            cancellation.set(true)
        }
        run.send(staged("video", "small"))
        run.finish(cancelled = true)

        run.cutOff(RunStop.CONDITIONS)

        assertEquals(0, row("video").interrupted)
        assertEquals("Not finished. It continues later.", row("video").record(A).status)
    }

    @Test
    fun aRunThePersonStoppedStaysCancelled() {
        store.include(B, false)
        queue(item("one"))
        val run = run()
        run.preparing("one")
        run.finish(cancelled = true)

        run.cutOff(RunStop.USER)

        assertEquals("Cancelled", row("one").record(A).status)
    }

    private fun ids() = store.state.value.items.map { it.id }

    @Test
    fun aBackupThatGetsThroughClearsAnEarlierSignInRefusal() {
        val generation = store.state.value.generation
        store.signInRefused(generation, A)
        store.signInRefused(generation, B)
        queue(item("one"))
        bridge.next[B] = { _, emit -> emit(JSONObject().put("type", "fatal").put("kind", "auth")) }
        val run = run()

        run.send(staged("one"))
        run.finish(cancelled = false)

        assertEquals(listOf(false, true), store.state.value.accounts.map { it.signInNeeded })
    }

    @Test
    fun nothingIsRecordedForARemovedAccount() {
        queue(item("one"))
        val generation = store.state.value.generation
        val late = EventListener(store, A, "one", generation)
        store.remove(A)
        late.event(confirmed(A, "one").toString())
        store.updateRecords(store.state.value.generation, A, setOf("one")) { it.copy(key = "late") }
        assertTrue(row("one").records.isEmpty())
    }
}
