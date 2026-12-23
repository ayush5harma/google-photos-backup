package com.photosbackup.data

import com.photosbackup.domain.ALBUM_ADD_LIMIT
import com.photosbackup.domain.Policy
import com.photosbackup.domain.RunStop
import com.photosbackup.domain.StagingWindow
import com.photosbackup.domain.ThroughputMeter
import com.photosbackup.domain.UploadFailure
import com.photosbackup.domain.UploadParallelism
import com.photosbackup.domain.UploadSample
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import org.json.JSONArray
import org.json.JSONObject

internal fun monotonicMillis() = System.nanoTime() / 1_000_000

/** One selected item copied into the app's cache and hashed, ready for the bridge. */
class StagedItem(val item: MediaItem, val file: File, val bytes: Long, val sha256: String)

/** The bridge as a run calls it: each account keeps a client and connections of its own. */
interface RunBridge {
    fun upload(account: String, payload: String, listener: EventListener, cancellation: AtomicBoolean)

    fun addToAlbum(account: String, payload: String, listener: AlbumListener, cancellation: AtomicBoolean)
}

/** One account's part of a run: Google limits each account by itself (the Mac's AccountLane). */
private class AccountLane(
    val account: Account,
    val auth: String,
    var parallelism: UploadParallelism,
) {
    var first = true
    /** Google answered 429: nothing more is sent to this account before this time. */
    var holdUntil = 0L
    /** Google took a request of this run, so the sign-in works. */
    @Volatile var accepted = false
    /** Google refused the sign-in: this account's part is over. */
    @Volatile var refused = false
}

/**
 * One backup to every included account. A staged batch is copied out of MediaStore once and
 * sent to each account that lacks it, one account after another: the upload caps are the
 * phone's (battery and heat), and one bridge request at a time keeps each file's failure
 * reason with its own account (gpmc_bridge's FailureLog hangs off the root logger). What one
 * account confirmed is recorded for it at once, whatever happens to the others.
 */
class AccountRun(
    private val store: Store,
    private val generation: String,
    private val selection: Set<String>,
    private val bridge: RunBridge,
    private val cancellation: AtomicBoolean,
    private val stopped: () -> Boolean,
    private val metered: () -> Boolean,
    /** From the bridge's upload threads: the latest fraction sent of each item in flight. */
    private val onProgress: (Account, ConcurrentHashMap<String, Float>) -> Unit,
    val meter: ThroughputMeter = ThroughputMeter(),
    private val clock: () -> Long = ::monotonicMillis,
    private val pause: (Long) -> Unit = Thread::sleep,
    /**
     * The accounts this run is for, as they stood when it started. An automatic run leaves out
     * those waiting to sign in again.
     */
    val accounts: List<Account> = store.state.value.included,
    /** Nobody is watching: a bulk add to an album that exists waits for them. */
    private val automatic: Boolean = false,
    /** Whether the file a row names still opens: asked before its upload is forgotten. */
    private val readable: (MediaItem) -> Boolean = { true },
) {
    @Volatile var failed = false
        private set

    /** Whether this run has said it writes to Google; once is enough. */
    private var wrote = false

    private fun writing() {
        if (wrote) return
        wrote = true
        store.remoteWrite()
    }

    /** What was uploading when a request ended with the run stopping. */
    private val inFlight = mutableSetOf<String>()

    /** The upload request that is out: its account and what it has heard. */
    @Volatile private var sending: Pair<String, EventListener>? = null

    /** Set back already by this run, whichever of the stop and the request's return came first. */
    private val deferred = mutableSetOf<String>()

    /** Accounts whose credential could not be read. */
    private val unreadable = mutableListOf<Account>()
    private val lanes =
        accounts.mapNotNull { account ->
            runCatching {
                    AccountLane(
                        account,
                        store.auth(generation, account.id),
                        UploadParallelism.forSetting(store.state.value.parallelUploads, metered()),
                    )
                }
                .onFailure { unreadable += account }
                .getOrNull()
        }

    init {
        unreadable.forEach {
            store.signInRefused(generation, it.id)
            notSent(it.id)
        }
    }

    /** Whether any account can still be sent to; staging ends when none can. */
    val live: Boolean
        get() = lanes.any { !it.refused }

    fun stopping() =
        stopped() || cancellation.get() || store.state.value.generation != generation

    private fun items() = store.state.value.items

    private fun row(id: String) = items().firstOrNull { it.id == id }

    private fun stillIn(folder: String, ids: Set<String>) = store.state.value.stillIn(folder, ids)

    private fun keyOf(account: String, id: String) = row(id)?.record(account)?.key.orEmpty()

    /**
     * The selected items some account lacks, each once: each is staged once. What Android cut a
     * run off on comes last. Ordered here, not in the queue: a folder's next listing puts its
     * rows back in MediaStore's order.
     */
    fun uploadQueue(): List<MediaItem> =
        items().filter { it.id in selection && wanting(it.id).isNotEmpty() }.sortedBy { it.interrupted }

    /** The accounts still being sent to that lack the item. */
    fun wanting(id: String): Set<String> {
        val item = row(id) ?: return emptySet()
        return lanes.filter { !it.refused && item.needsUpload(it.account.id) }.map { it.account.id }.toSet()
    }

    /** The item is being copied out for the accounts that lack it. */
    fun preparing(id: String) {
        val accounts = wanting(id)
        store.showFor(generation) { s ->
            accounts.fold(s) { state, account ->
                state.withRecords(account, setOf(id)) { it.copy(status = "Preparing", progress = 0f) }
            }
        }
    }

    /** The item could not be copied out, so none of them gets it this run. */
    fun unstaged(id: String, status: String) {
        failed = true
        wanting(id).forEach { setStatus(it, listOf(id), status) }
    }

    /** An account Google is holding goes last, so the others do not sit out its pause. */
    fun send(batch: List<StagedItem>) {
        val now = clock()
        for (lane in lanes.sortedBy { maxOf(it.holdUntil, now) }) {
            if (stopping()) return
            if (!lane.refused) send(lane, batch)
        }
    }

    private fun send(lane: AccountLane, batch: List<StagedItem>) {
        val account = lane.account.id
        val wanted = batch.filter { row(it.item.id)?.needsUpload(account) == true }
        if (wanted.isEmpty()) return
        awaitHold(lane)
        if (stopping()) return
        lane.parallelism = lane.parallelism.recapped(UploadParallelism.networkCap(metered()))
        // The same bytes as an item this account already confirmed are that item: never sent
        // to it twice. Within a batch the first copy goes up and the others take its key.
        val leads = mutableListOf<StagedItem>()
        val followers = mutableListOf<Pair<StagedItem, StagedItem>>()
        // Bytes whose earlier key an album would not take: they go up again, whoever else
        // still holds that key.
        val forced = wanted.filter { row(it.item.id)?.record(account)?.force == true }.map { it.sha256 }.toSet()
        for (staged in wanted) {
            val known = items().firstOrNull {
                staged.sha256 !in forced && it.id != staged.item.id && it.sha256 == staged.sha256 &&
                    it.record(account).key.isNotBlank()
            }
            if (known != null) {
                markKnown(account, staged.item.id, known.record(account).key)
                continue
            }
            val lead = leads.firstOrNull { it.sha256 == staged.sha256 }
            if (lead != null) followers += staged to lead else leads += staged
        }
        if (leads.isEmpty() || stopping()) return
        val ordered = StagingWindow.largestFirst(leads) { it.bytes }.sortedBy { it.item.interrupted }
        val request =
            JSONObject()
                .put("command", "upload")
                .put("auth_data", lane.auth)
                .put("quality", store.state.value.quality)
                .put("timeout", 60)
                .put("threads", lane.parallelism.current)
                .put(
                    "items",
                    JSONArray(ordered.map {
                        JSONObject()
                            .put("id", it.item.id)
                            .put("path", it.file.absolutePath)
                            .put("filename", it.item.name)
                            .put("force", it.sha256 in forced)
                    }),
                )
        val shown = ConcurrentHashMap<String, Float>()
        val listener =
            EventListener(
                store, account, ordered.associate { it.item.id to it.bytes }, generation, meter, shown,
                onProgress = { onProgress(lane.account, shown) },
                onWrite = ::writing,
            )
        val sentAt = System.nanoTime()
        sending = account to listener
        try {
            bridge.upload(account, request.toString(), listener, cancellation)
        } catch (e: Exception) {
            failed = true
            val status =
                if (stopped()) "Cancelled" else "Could not upload. Check connection and sign-in."
            setStatus(account, ordered.map { it.item.id }.filter { keyOf(account, it).isBlank() }, status)
        } finally {
            // Threads the bridge abandoned on a stop can still report; nothing may land later.
            listener.close()
            if (stopping()) inFlight += unconfirmed(account, listener)
            sending = null
        }
        for ((follower, lead) in followers) {
            val key = keyOf(account, lead.item.id)
            if (key.isNotBlank()) markKnown(account, follower.item.id, key)
            else setStatus(
                account,
                listOf(follower.item.id),
                if (stopped() || cancellation.get()) "Cancelled"
                else "Upload failed. Check connection or reconnect.",
            )
        }
        if (wanted.any { keyOf(account, it.item.id).isBlank() }) failed = true
        val sample = listener.sample(sentAt, includesStartUp = lane.first)
        lane.first = false
        lane.parallelism = lane.parallelism.measured(sample)
        if (sample.rateLimited) lane.holdUntil = clock() + RATE_LIMIT_HOLD_MILLIS
        if (listener.confirmed) lane.accepted = true
        if (listener.refused) refuse(lane)
    }

    private fun refuse(lane: AccountLane) {
        lane.refused = true
        failed = true
        store.signInRefused(generation, lane.account.id)
        notSent(lane.account.id)
    }

    /** Marks what [account] was still to be sent in this run. */
    private fun notSent(account: String) {
        failed = true
        setStatus(
            account,
            items().filter { it.id in selection && it.needsUpload(account) }.map { it.id },
            NOT_SENT,
        )
    }

    /**
     * Google answered 429: halving the uploads at once is not enough on its own, since the next
     * batch would go at once and its items fail the same way. The Mac holds the account's
     * uploads (its RateLimiter); this is the simple form of that, a fixed pause that a cancel
     * ends. 30 s is a chosen margin, not a measured window.
     */
    private fun awaitHold(lane: AccountLane) {
        if (clock() >= lane.holdUntil) return
        val whose = if (lanes.size > 1) "${lane.account.email}: uploads" else "Uploads"
        notice("$whose go ${lane.parallelism.summary}; they continue shortly…")
        while (clock() < lane.holdUntil && !stopping()) pause(250)
        notice("Preparing selected media…")
    }

    private fun notice(text: String) = store.updateFor(generation) { it.copy(notice = text) }

    private fun markKnown(account: String, id: String, key: String) =
        store.updateRecords(generation, account, setOf(id)) {
            it.copy(key = key, status = "Already backed up", progress = 1f, force = false)
        }

    private fun setStatus(account: String, ids: List<String>, status: String) {
        if (ids.isEmpty()) return
        store.updateRecords(generation, account, ids.toSet()) { it.copy(status = status) }
    }

    fun addMemberships() {
        for (lane in lanes) {
            if (stopping()) return
            if (!lane.refused) addMemberships(lane)
        }
    }

    private fun addMemberships(lane: AccountLane) {
        // Upload confirmation and album membership are independent. Once a media key is
        // persisted, never send the bytes again just because Google album membership failed.
        val account = lane.account.id
        val whose = if (lanes.size > 1) "${lane.account.email}: " else ""
        val memberships = items()
            .filter { it.id in selection && it.needsAlbum(account) && it.record(account).albumHold != ItemRecord.HELD }
            .groupBy { it.albumFolder }
        for ((folder, waiting) in memberships) {
            if (stopping() || lane.refused) break
            awaitHold(lane)
            // A cancel during the pause: nothing may be marked as asked for that is never sent.
            if (stopping()) break
            // An earlier folder's request may have found some of these gone from Google.
            val wanted = waiting.filter { row(it.id)?.needsAlbum(account) == true }
            if (wanted.isEmpty()) continue
            val albumName = wanted.first().albumName
            // The folder's album, if it has one: asking by name again would make a second album
            // of that title.
            val album = store.state.value.album(account, folder)
            if (album != null && album.needsReview) {
                // An id Google has refused is not tried again for each new photo, and a creation
                // it never answered is not repeated.
                val said = if (album.gone) ItemRecord.ALBUM_GONE else ItemRecord.CREATE_REVIEW
                store.updateRecords(generation, account, wanted.map { it.id }.toSet()) { it.copy(membership = said) }
                if (!album.gone)
                    notice("${whose}Google album creation for $albumName was interrupted. It will not be retried automatically.")
                failed = true
                continue
            }
            val grouped = if (automatic && album != null) holdBulk(account, wanted) else wanted
            if (grouped.isEmpty()) continue
            addToAlbum(lane, folder, albumName, album?.id, grouped)
        }
    }

    private fun addToAlbum(
        lane: AccountLane,
        folder: String,
        albumName: String,
        albumId: String?,
        rows: List<MediaItem>,
    ) {
        val account = lane.account.id
        val whose = if (lanes.size > 1) "${lane.account.email}: " else ""
        val ids = rows.map { it.id }.toSet()
        // With split_missing one dead key no longer fails the whole call, which the bridge
        // answers as it answers a deleted album: with a 404.
        val album = JSONObject().apply {
            if (albumId != null) put("id", albumId) else put("name", albumName)
            put("split_missing", true)
            // The bridge would send a create again after a 5xx, and Google may have made
            // the album before answering.
            put("retry_create", false)
        }
        // This must reach durable storage before a name-based Google call. If the
        // process dies before Google returns an ID, retrying could make a duplicate.
        if (albumId == null) store.albumAsked(generation, account, folder)
        store.updateRecords(generation, account, ids) {
            it.copy(membership = if (albumId == null) "Creating remote album" else "Adding to album")
        }
        val keys = rows.associate { it.id to it.record(account).key }
        val listener = AlbumListener(store, account, keys, generation, folder, albumId, readable)
        writing()
        var returned = false
        try {
            val request = JSONObject()
                .put("command", "add-to-album")
                .put("auth_data", lane.auth)
                .put("timeout", 60)
                .put("album", album)
                .put("media_keys", JSONArray(keys.values.distinct()))
            bridge.addToAlbum(account, request.toString(), listener, cancellation)
            returned = true
            // One set aside for the person is settled; one to upload again is not.
            if (ids.any { row(it)?.record(account)?.let { r -> r.membership == "Added" || r.notAccepted } != true })
                failed = true
        } catch (e: Exception) {
            failed = true
            // What was heard before it died stands: only the rest is marked, and a creation
            // needs review only if no id came back.
            val left = stillIn(folder, ids).filter { row(it)?.needsAlbum(account) == true }.toSet()
            val said =
                if (!listener.refusedCreate && store.state.value.album(account, folder)?.id?.isBlank() == true)
                    ItemRecord.CREATE_REVIEW
                else "Album retry needed"
            store.updateRecords(generation, account, left) { it.copy(membership = said) }
        }
        // Only an answer that says no album was made lets the next run ask by name again;
        // silence does not, since a create Google answered with a blank id says nothing
        // either. A stop is safe: the bridge sends a create once and acts on a stop only
        // between calls, and android_bridge answers a cancelled request with no event.
        val none = listener.refusedCreate || (returned && (listener.sawNoneMade || stopping()))
        if (albumId == null && !listener.mayHaveMade && none) {
            store.nothingCreated(generation, account, folder)
            val unsent = ids.filter { row(it)?.record(account)?.membership == "Creating remote album" }.toSet()
            store.updateRecords(generation, account, unsent) { it.copy(membership = "Pending album") }
        }
        // Too many refused for the bridge to search: ask again with few enough that it can.
        if (listener.unsettled && !stopping()) {
            val few = rows.filter { row(it.id)?.albumFolder == folder }.take(AlbumListener.SEARCHED)
            addToAlbum(lane, folder, albumName, albumId, few)
            if (store.state.value.album(account, folder)?.gone == true)
                store.updateRecords(generation, account, stillIn(folder, ids - few.map { it.id }.toSet())) {
                    it.copy(membership = ItemRecord.ALBUM_GONE)
                }
        }
        if (ids.any { row(it)?.record(account)?.membership == ItemRecord.ALBUM_GONE })
            notice("${whose}Google Photos refused to add to the album $albumName. Look for it there, then review it in Activity.")
        if (listener.rateLimited) lane.holdUntil = clock() + RATE_LIMIT_HOLD_MILLIS
        if (ids.any { row(it)?.record(account)?.membership == "Added" }) lane.accepted = true
        if (listener.refused) refuse(lane)
    }

    /**
     * The Mac's guard: more than [ALBUM_ADD_LIMIT] photos new to an album that exists are a bulk
     * add the person may not expect, and everyone a shared album has would see them. None are
     * sent; those they approved go in whatever the count.
     */
    private fun holdBulk(account: String, adds: List<MediaItem>): List<MediaItem> {
        val (approved, new) = adds.partition { it.record(account).albumHold == ItemRecord.APPROVED }
        if (new.size <= ALBUM_ADD_LIMIT) return adds
        store.updateRecords(generation, account, new.map { it.id }.toSet()) {
            it.copy(albumHold = ItemRecord.HELD, membership = "Waiting for Add Them or Skip")
        }
        return approved
    }

    /** Nothing may be left looking as if it were still on its way. */
    fun finish(cancelled: Boolean) {
        // A refusal that passed, or a Keystore hiccup, must not keep automatic runs off for good.
        lanes.filter { it.accepted && !it.refused }.forEach { store.signInAccepted(generation, it.account.id) }
        val refused = lanes.filter { it.refused }.map { it.account.id } + unreadable.map { it.id }
        store.updateFor(generation) { s ->
            s.copy(items = s.items.map { item ->
                item.copy(records = item.records.mapValues { (account, record) ->
                    if (record.key.isNotBlank() || record.status !in listOf("Preparing", "Uploading")) record
                    else record.copy(status = if (account in refused && !cancelled) NOT_SENT else "Cancelled")
                })
            })
        }
    }

    private fun unconfirmed(account: String, listener: EventListener) =
        listener.started.filter { keyOf(account, it).isBlank() }

    /**
     * Android is stopping the run while a request is out, and may end the process before the
     * request returns: what is uploading is set back now.
     */
    fun deferInFlight() {
        val (account, listener) = sending ?: return
        defer(unconfirmed(account, listener))
    }

    /**
     * Sends these to the end of the queue: a file too long for one background run would
     * otherwise be first again, start from nothing again, and keep everything behind it waiting.
     */
    @Synchronized
    private fun defer(ids: Collection<String>) {
        val late = ids.filter(deferred::add).toSet()
        if (late.isEmpty()) return
        store.updateFor(generation) { s ->
            s.copy(items = s.items.map { if (it.id in late) it.copy(interrupted = it.interrupted + 1) else it })
        }
    }

    /**
     * After [finish]. When Android, not the person, ended the run, nothing left over was
     * cancelled by anyone. A condition that lapsed says nothing about how long a file takes, so
     * it sets nothing back.
     */
    fun cutOff(ended: RunStop) {
        if (ended == RunStop.NONE || ended == RunStop.USER) return
        store.updateFor(generation) { s ->
            val items = s.items.map { item ->
                if (item.id !in selection) item
                else item.copy(records = item.records.mapValues { (_, record) ->
                    if (record.status != "Cancelled") record
                    else record.copy(status = "Not finished. It continues later.")
                })
            }
            s.copy(items = items)
        }
        if (ended != RunStop.CONDITIONS) defer(inFlight)
    }

    /** What the screen says once the run is over. */
    fun notice(cancelled: Boolean): String {
        val items = items()
        val targets = store.state.value.included
        val skipped = targets.filter { a -> accounts.none { it.id == a.id } }
        val signIn = unreadable + lanes.filter { it.refused }.map { it.account } + skipped
        val behind = targets.filter { a -> items.any { it.id in selection && it.needsWork(a.id) } }
        val waits = behind.isNotEmpty() && behind.none { a -> items.any { it.id in selection && it.actionable(a.id) } }
        val again = items.count { item ->
            item.id in selection && targets.any { item.record(it.id).status == ItemRecord.UPLOADS_AGAIN }
        }
        return when {
            targets.isNotEmpty() && items.none { item -> targets.any { item.needsWork(it.id) } } ->
                store.state.value.doneNotice(targets)
            cancelled -> "Backup cancelled. Confirmed items are kept."
            again > 0 && signIn.isEmpty() ->
                "Google Photos did not accept $again ${if (again == 1) "photo into an album. It uploads" else "photos into albums. They upload"} again with the next backup."
            waits && signIn.isEmpty() -> "Some photos wait for you. Confirmed items are kept."
            signIn.isNotEmpty() ->
                "Sign in again in Settings for ${signIn.joinToString { it.email }}. Confirmed items are kept."
            failed && targets.size > 1 && behind.isNotEmpty() ->
                "Some items need attention for ${behind.joinToString { it.email }}. Start again to retry."
            failed -> "Some items need attention. Start again to retry."
            else -> "Ready to back up your remaining selection."
        }
    }

    private companion object {
        const val RATE_LIMIT_HOLD_MILLIS = 30_000L
        const val NOT_SENT = "Not sent. Sign in again in Settings."
    }
}

/**
 * The bridge's events for one account's request: confirmations and failures persist per item,
 * and the request's outcome feeds the parallelism controller. Progress comes from all of the
 * bridge's upload threads, inside gpmc's upload stream, so it takes no lock that a
 * confirmation's disk write holds: it goes to the meter and to [shown], which the worker puts
 * on the screen once a second. Confirmations and failures come from the bridge's request
 * thread, one at a time.
 */
class EventListener(
    private val store: Store,
    private val account: String,
    /** Each item's id and staged size. */
    private val sizes: Map<String, Long>,
    private val generation: String,
    private val meter: ThroughputMeter? = null,
    /** Latest fraction sent per item; null shows progress at once (single-item use). */
    private val shown: ConcurrentHashMap<String, Float>? = null,
    private val onProgress: () -> Unit = {},
    /** Google confirmed a file it did not have before. */
    private val onWrite: () -> Unit = {},
) {
    /** One item of unknown size: the shape a single-item request and its tests use. */
    constructor(store: Store, account: String, id: String, generation: String) :
        this(store, account, mapOf(id to 0L), generation)

    /** Google answered for at least one item. */
    var confirmed = false
        private set

    /** Google refused the account's sign-in. */
    var refused = false
        private set

    @Volatile private var closed = false
    /** Ids an upload reported progress for. */
    val started: MutableSet<String> = ConcurrentHashMap.newKeySet()
    private val answered: MutableSet<String> = ConcurrentHashMap.newKeySet()
    private val lock = Any()
    private var uploadedItems = 0
    private var uploadedBytes = 0L
    private var serverFailures = 0
    private var rateLimited = false
    private var lastAnswerAt = 0L

    fun close() {
        synchronized(lock) { closed = true }
        // The same ids go to the next account, from nothing.
        sizes.keys.forEach { meter?.finished(it) }
    }

    @Suppress("unused")
    fun event(raw: String) {
        if (closed) return
        val e = JSONObject(raw)
        val type = e.optString("type")
        // An id names one of this request's items; an event without one belongs to the request,
        // or to its only item.
        val id = if (e.isNull("id")) sizes.keys.singleOrNull() else e.optString("id").takeIf { it in sizes }
        if (type == "progress") {
            if (id == null || id in answered) return
            if (e.optString("phase") == "uploading") started += id
            progress(id, e)
        } else synchronized(lock) {
            // Rechecked under the lock: close() after the request returns ends every answer.
            if (closed) return
            when {
                type == "fatal" -> {
                    if (e.optString("kind") == "rate_limit") rateLimited = true
                    if (e.optString("kind") == "auth") refused = true
                    (sizes.keys - answered).forEach { setStatus(it, "Upload failed. Check connection or reconnect.") }
                }
                id == null || id in answered -> return
                Policy.confirmed(type, e.optString("media_key")) -> confirm(id, e)
                type == "item_failed" -> fail(id, e)
                else -> return
            }
        }
        onProgress()
    }

    private fun confirm(id: String, e: JSONObject) {
        answer(id)
        confirmed = true
        val existing = e.optString("status") == "existing"
        if (!existing) {
            onWrite()
            uploadedItems += 1
            uploadedBytes += sizes[id] ?: 0L
        }
        store.updateRecords(generation, account, setOf(id)) {
            it.copy(
                status = if (existing) "Already backed up" else "Backed up",
                key = e.optString("media_key"),
                progress = 1f,
                force = false,
            )
        }
    }

    private fun progress(id: String, e: JSONObject) {
        val completed = e.optLong("bytes_completed")
        val total = e.optLong("bytes_total")
        if (e.optString("phase") == "uploading") meter?.sent(id, completed, monotonicMillis())
        val fraction = if (total > 0) (completed.toFloat() / total).coerceIn(0f, 1f) else 0f
        if (shown != null) {
            shown[id] = fraction
            return
        }
        store.showFor(generation) { s ->
            s.withRecords(account, setOf(id)) { it.copy(status = "Uploading", progress = fraction) }
        }
    }

    private fun fail(id: String, e: JSONObject) {
        answer(id)
        val retryable = if (e.has("retryable")) e.optBoolean("retryable") else null
        when (UploadFailure.classify(e.optString("message"), retryable)) {
            UploadFailure.Kind.RATE_LIMITED -> rateLimited = true
            UploadFailure.Kind.RETRYABLE -> serverFailures += 1
            UploadFailure.Kind.PERMANENT -> Unit
        }
        setStatus(id, "Upload failed. Check connection or reconnect.")
    }

    private fun answer(id: String) {
        answered += id
        shown?.remove(id)
        meter?.finished(id)
        lastAnswerAt = System.nanoTime()
    }

    private fun setStatus(id: String, status: String) =
        store.updateRecords(generation, account, setOf(id)) { it.copy(status = status) }

    /** The request as the controller reads it, timed to its last item's answer. */
    fun sample(sentAtNanos: Long, includesStartUp: Boolean): UploadSample = synchronized(lock) {
        val end = if (lastAnswerAt != 0L) lastAnswerAt else System.nanoTime()
        UploadSample(
            bytes = uploadedBytes,
            seconds = (end - sentAtNanos) / 1e9,
            items = uploadedItems,
            rateLimited = rateLimited,
            serverFailures = serverFailures,
            includesStartUp = includesStartUp,
        )
    }
}

class AlbumListener(
    private val store: Store,
    private val account: String,
    /** Each item asked for, by id, with its media key. */
    private val keys: Map<String, String>,
    private val generation: String,
    private val folder: String,
    /** The stored album the request names; null for a create by name. */
    private val albumId: String? = null,
    private val readable: (MediaItem) -> Boolean = { true },
) {
    var refused = false
        private set
    var rateLimited = false
        private set

    /** A bare 404 to more photos than the bridge looks up one by one: it says nothing yet. */
    var unsettled = false
        private set

    /** Google, or the bridge itself, said no in words that mean nothing was made. */
    var refusedCreate = false
        private set

    /** It ended in a way that leaves open whether a create by name made an album. */
    var mayHaveMade = false
        private set

    private var added = false
    private var missing = false
    private var stopped = false
    private val refusedKeys = mutableSetOf<String>()

    /** The request was stopped, or every photo in it was refused: there is no album. */
    val sawNoneMade get() = stopped || refusedKeys.containsAll(keys.values)

    @Suppress("unused")
    fun event(raw: String) {
        val event = JSONObject(raw)
        when (event.optString("type")) {
            "missing_media" -> {
                missing = true
                val named = mediaKeys(event).orEmpty()
                refusedKeys += named
                refuseKeys(named)
            }
            "stopped" -> stopped = true
            "album" -> confirmed(event)
            "album_failed" -> failed(event)
            "fatal" -> {
                if (event.optString("kind") == "auth") refused = true
                if (event.optString("kind") == "rate_limit") rateLimited = true
                failed(event)
            }
        }
    }

    private fun refuseKeys(refused: Set<String>) {
        // The row may not know yet that its file has gone. Asked outside the store's lock,
        // since it opens each file.
        val unopened =
            store.state.value.items
                .filter { it.needsAlbum(account) && it.record(account).key in refused }
                .filterNot { runCatching { readable(it) }.getOrDefault(false) }
                .map { it.id }
                .toSet()
        store.keysRefused(generation, account, refused, unopened)
    }

    private fun confirmed(event: JSONObject) {
        val remoteId = event.optString("album_id")
        // An empty acknowledgement is ambiguous: keep it retryable rather than
        // pretending we know which remote album Google chose.
        if (remoteId.isBlank()) {
            mayHaveMade = true
            return retryLater()
        }
        // Only the keys listed went in; an event without the list means every one did.
        val sent = mediaKeys(event)
        val ids = keys.filterValues { sent == null || it in sent }.keys
        added = added || ids.isNotEmpty()
        store.albumAdded(generation, account, folder, remoteId, ids)
    }

    /**
     * The album is gone only when a request by its id ends in a 404 with nothing added to it and
     * no photo found dead. A dead photo answers 404 too. The bridge reads back only
     * [SEARCHED] refused photos and stops searching after 128 refusals (probed: 100 dead photos
     * on a live album end in a bare 404), so a request that found any is tried again without
     * them, and a larger one first asks about that many.
     */
    private fun failed(event: JSONObject) {
        val notFound = Policy.albumNotFound(event.optString("kind"), event.optString("message"))
        if (notFound || event.optString("kind") in listOf("auth", "rate_limit", "request")) refusedCreate = true
        else mayHaveMade = true
        val bare = albumId != null && notFound && !added && !missing
        unsettled = bare && keys.values.distinct().size > SEARCHED
        if (albumId != null && bare && !unsettled) store.albumGone(generation, account, folder, albumId, waiting())
        else retryLater()
    }

    /** What was asked for and is neither in the album nor gone from Google. */
    private fun waiting(): Set<String> =
        store.state.value.items
            .filter { it.id in keys && it.albumFolder == folder && it.needsAlbum(account) }
            .map { it.id }
            .toSet()

    private fun retryLater() =
        store.updateRecords(generation, account, waiting()) { it.copy(membership = "Album retry needed") }

    private fun mediaKeys(event: JSONObject): Set<String>? =
        event.optJSONArray("media_keys")?.let { a -> (0 until a.length()).map(a::getString).toSet() }

    companion object {
        /** gpmc_bridge's ALBUM_READ_BUDGET. */
        const val SEARCHED = 16
    }
}
