package com.photosbackup.data

import com.photosbackup.domain.AutomaticSettings
import com.photosbackup.domain.BackupSchedule
import com.photosbackup.domain.Every
import com.photosbackup.domain.Policy
import com.photosbackup.domain.RunNotices
import com.photosbackup.domain.UpdateSettings
import com.photosbackup.domain.UploadParallelism
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

/** One Google account backed up to. */
data class Account(
    /** [Policy.accountKey] of the address: the key of its records. */
    val id: String,
    /** As Google spelled it when first signed in. */
    val email: String,
    /** The file its encrypted credential is in. */
    val credential: String,
    /** "Include in backups". */
    val included: Boolean = true,
    /** Google refused the sign-in: automatic backups leave the account out until it signs in again. */
    val signInNeeded: Boolean = false,
)

/** A file the person took off a watched folder's list: a refresh does not bring it back. */
data class Dismissed(val id: String, val folder: String, val name: String, val size: Long) {
    fun hides(inFolder: String, media: DeviceMedia) =
        sameNumber(id, name, size, media) || (id.isEmpty() && folder == inFolder && sameContent(name, size, media))
}

/**
 * Whether what was listed as [id] is this file. MediaStore reuses its numbers, so one whose
 * name and size both differ is another file.
 */
private fun sameNumber(id: String, name: String, size: Long, media: DeviceMedia) =
    id == media.stableId && (name == media.name || (size > 0 && size == media.size))

private fun sameContent(name: String, size: Long, media: DeviceMedia) =
    name == media.name && size > 0 && size == media.size

/** A device folder the person added: automatic backups look in it for new items. */
data class WatchedFolder(val id: String, val name: String)

/** What automatic runs must remember between processes; times are epoch milliseconds, 0 for never. */
data class AutomaticMarks(
    /** A run began, or Android cut it off, and it has not ended in the ordinary way since. */
    val interruptedAt: Long = 0,
    /** Android refused or ended a run's foreground service, as when the day's time is spent. */
    val foregroundRefusedAt: Long = 0,
    /** When failures alone were last notified. */
    val failureNotifiedAt: Long = 0,
    /** When the person was told Android cuts runs off; 0 again once everything is through. */
    val cutOffNotifiedAt: Long = 0,
    /** When the last automatic run started: what [BackupSchedule] counts from. */
    val lastStartedAt: Long = 0,
    /** The time a timed schedule waits for ([BackupSchedule.slot]); 0 none. */
    val dueAt: Long = 0,
)

/** What one account has of one queued item. Never carried over to another account. */
data class ItemRecord(
    val status: String = "Ready",
    val key: String = "",
    val progress: Float = 0f,
    /** The Google album this item went into in this account. */
    val albumId: String = "",
    val membership: String = "",
    /** [HELD], [APPROVED] or [SKIPPED]: the person's say on an add an automatic run held back. */
    val albumHold: String = "",
    /** Uploads forgotten because an album add said Google did not have the key. */
    val lost: Int = 0,
    /** The next upload skips gpmc's hash check, which could hand a forgotten key back. */
    val force: Boolean = false,
    /** Refused again after [FORGETS] more uploads: it waits for the person. */
    val notAccepted: Boolean = false,
) {
    val albumNeedsReview get() = membership == CREATE_REVIEW || membership == ALBUM_GONE

    /** The album waits for the person: no run acts on it by itself. */
    val albumWaits get() = albumNeedsReview || albumHold == HELD

    /**
     * An album add said Google does not have [key]. As the Mac does, the upload is forgotten so
     * the photo goes up again without the hash check. Bounded, and never for a photo with no file
     * left to send: past that the key stays, since nothing says the photo itself is gone.
     */
    fun refusedByAlbum(canSend: Boolean) =
        if (canSend && lost < FORGETS)
            copy(status = UPLOADS_AGAIN, key = "", progress = 0f, membership = "", lost = lost + 1, force = true)
        else copy(membership = NOT_ACCEPTED, notAccepted = true)

    companion object {
        const val CREATE_REVIEW = "Remote album creation needs review"
        /** Google answered 404 to adding to the folder's album: most likely it was deleted. */
        const val ALBUM_GONE = "Google Photos refused the album, needs review"
        const val NOT_ACCEPTED = "Google Photos did not accept this photo into the album"
        const val UPLOADS_AGAIN = "Uploads again with the next backup"
        const val FORGETS = 2
        const val HELD = "held"
        const val APPROVED = "approved"
        const val SKIPPED = "skipped"
    }
}

data class MediaItem(
    val id: String,
    val uri: String,
    val name: String,
    /** The device folder's name, mirrored as a Google album; user-visible only. */
    val albumName: String = "",
    val sha256: String = "",
    /** Stable MediaStore volume + bucket id. Folder names are not unique. */
    val folderId: String = "",
    /** By account id. */
    val records: Map<String, ItemRecord> = emptyMap(),
    /** Kept for what Google confirmed of it, but its folder no longer lists it: nothing to read. */
    val gone: Boolean = false,
    /** Times Android cut a run off while this was uploading: it goes behind what has not been. */
    val interrupted: Int = 0,
    /** MediaStore's size when last listed; 0 where it was never read. */
    val size: Long = 0,
    /**
     * The number it had before MediaStore numbered its files anew. Set until its folder is
     * listed again: until then it has no uri, since the old number may name another file.
     */
    val was: String = "",
) {
    /** Google confirmed it for some account. */
    val confirmed get() = records.values.any { it.key.isNotBlank() }

    /**
     * Whether the row outlives its folder's listing of it: Google confirmed it, or an album's
     * refusal of it is on record, which a move to a folder listed later must not lose.
     */
    val remembered get() = confirmed || records.values.any { it.lost > 0 }

    /**
     * Kept for what Google confirmed, under an id no file has: MediaStore reuses its numbers,
     * so this row's may name another file by now.
     */
    fun retired() = copy(id = "retired:${UUID.randomUUID()}", uri = "", gone = true, was = "")

    fun record(account: String) = records[account] ?: ItemRecord()

    fun with(account: String, change: (ItemRecord) -> ItemRecord) =
        copy(records = records + (account to change(record(account))))

    /**
     * This row taking the place of [old], the same file as it was listed under another folder:
     * what Google confirmed follows the file, the album it was put in belongs to the old folder.
     */
    fun movedFrom(old: MediaItem): MediaItem =
        copy(
            sha256 = sha256.ifBlank { old.sha256 },
            records =
                records +
                    old.records
                        .filter { (account, record) ->
                            (record.key.isNotBlank() || record.lost > 0) && this.record(account).key.isBlank()
                        }
                        .mapValues { (_, record) ->
                            ItemRecord(
                                record.status,
                                record.key,
                                record.progress,
                                membership = if (record.notAccepted) ItemRecord.NOT_ACCEPTED else "",
                                lost = record.lost,
                                force = record.force,
                                notAccepted = record.notAccepted,
                            )
                        },
        )

    fun needsUpload(account: String) = !gone && was.isEmpty() && record(account).key.isBlank()

    /** It has to go up to [account] once its folder has been listed again. */
    fun waitsForListing(account: String) = !gone && was.isNotEmpty() && record(account).key.isBlank()

    /** What the screen says [account] has of this item. */
    fun status(account: String) =
        when {
            gone && record(account).key.isBlank() -> "No longer in its folder on this phone"
            waitsForListing(account) -> "Waiting for its folder to be read again"
            record(account).notAccepted -> ItemRecord.NOT_ACCEPTED
            else -> record(account).status
        }

    /**
     * An album id is only ever recorded with a successful add, so an item that has one is in its
     * album, whatever a later folder-wide mark says. Sending it again could put back a photo
     * the person took out.
     */
    fun needsAlbum(account: String) =
        record(account).let {
            it.key.isNotBlank() && albumName.isNotBlank() && it.albumId.isBlank() &&
                it.membership != "Added" && it.albumHold != ItemRecord.SKIPPED && !it.notAccepted
        }

    fun needsWork(account: String) = needsUpload(account) || needsAlbum(account)

    /** [needsWork] that a run can do by itself: an album waiting for the person's review is not. */
    fun actionable(account: String) =
        needsUpload(account) || (needsAlbum(account) && !record(account).albumWaits)
}

/** What a folder's album is filed under; a queue from before folders had ids has only names. */
val MediaItem.albumFolder get() = folderId.ifBlank { "legacy-name:$albumName" }

/**
 * The Google album a folder's new items go into, in one account. A record of its own, because
 * rows come and go: a photo moved, deleted or taken off the list must not make the next one
 * create a second album. A blank [id] is a creation by name that never answered.
 */
data class FolderAlbum(
    val account: String,
    val folder: String,
    val id: String = "",
    /** Google answered 404 to adding to [id]: it waits for the person. */
    val gone: Boolean = false,
) {
    val needsReview get() = gone || id.isBlank()
}

/** The album most of these rows are in; on a tie, that of the row listed first. */
private fun mostHeld(ids: List<String>): String? =
    ids.filter { it.isNotBlank() }.groupingBy { it }.eachCount().maxByOrNull { it.value }?.key

/** Photos of one folder held back from an album that already exists in one account. */
data class HeldAlbum(val account: String, val folderId: String, val albumName: String, val count: Int)

/** The accounts and the one queue they share. */
data class BackupState(
    val accounts: List<Account> = emptyList(),
    val items: List<MediaItem> = emptyList(),
    val running: Boolean = false,
    /** A worker has not exited yet, though a cancel may already have cleared [running]. */
    val working: Boolean = false,
    /**
     * The ids the run started with. Kept in the queue file because WorkManager's input holds
     * 10 KB (under 300 picked items' ids), and switching an account on makes every item
     * pending for it at once.
     */
    val selection: List<String> = emptyList(),
    val connecting: Boolean = false,
    /** A Replicate run holds [working] too, so neither a backup nor an account change starts. */
    val replicating: Boolean = false,
    /** Backup runs that have written to Google since the process started: a Replicate plan read before is stale. */
    val backupRuns: Int = 0,
    /** The account Replicate follows; empty means the first. */
    val replicateReference: String = "",
    /** Accounts whose "Replicate to this account" switch is off. */
    val replicateOff: Set<String> = emptySet(),
    val notice: String = "",
    val quality: String = "original",
    /** UploadParallelism.AUTOMATIC, or exactly this many uploads at once (issue #59). */
    val parallelUploads: Int = UploadParallelism.AUTOMATIC,
    val automatic: AutomaticSettings = AutomaticSettings(),
    val updates: UpdateSettings = UpdateSettings(),
    val folders: List<WatchedFolder> = emptyList(),
    /** Items of a watched folder the person took off the list: a refresh does not bring them back. */
    val dismissed: Set<Dismissed> = emptySet(),
    /** MediaStore's version string when the folders were last listed; see [withMediaVersion]. */
    val mediaVersion: String = "",
    val marks: AutomaticMarks = AutomaticMarks(),
    val albums: List<FolderAlbum> = emptyList(),
    /** Changes with every account change, so work started before it is ignored. */
    val generation: String = UUID.randomUUID().toString(),
) {
    /** The accounts a backup goes to. */
    val included get() = accounts.filter { it.included }

    /** The accounts an automatic backup goes to. */
    val automaticAccounts get() = included.filterNot { it.signInNeeded }

    fun account(id: String) = accounts.firstOrNull { it.id == id }

    fun album(account: String, folder: String) =
        albums.firstOrNull { it.account == account && it.folder == folder }

    fun withoutAlbum(account: String, folder: String) =
        copy(albums = albums.filterNot { it.account == account && it.folder == folder })

    /** Those of [ids] whose row is still under [folder]. */
    fun stillIn(folder: String, ids: Set<String>) =
        items.filter { it.id in ids && it.albumFolder == folder }.map { it.id }.toSet()

    fun withAlbum(album: FolderAlbum) =
        withoutAlbum(album.account, album.folder).let { it.copy(albums = it.albums + album) }

    /**
     * "Review & retry album", after the person looked in Google Photos; null when nothing of
     * the folder waits for that. Only the id Google refused is forgotten, and another album the
     * folder's rows are in takes its place before a new one is made. Rows stay "Added": what
     * was in an album that is gone is not sent again.
     */
    fun retryingAlbum(account: String, folder: String): BackupState? {
        val album = album(account, folder)
        val asked =
            items.filter { it.albumFolder == folder && it.record(account).albumNeedsReview }.map { it.id }.toSet()
        val stuck = album?.needsReview == true
        if (!stuck && asked.isEmpty()) return null
        var next = withRecords(account, asked) { it.copy(membership = "Pending album") }
        if (album == null || !stuck) return next
        if (album.gone)
            next = next.copy(items = next.items.map { item ->
                if (item.albumFolder != folder || item.record(account).albumId != album.id) item
                else item.with(account) { it.copy(albumId = "") }
            })
        val other = mostHeld(next.items.filter { it.albumFolder == folder }.map { it.record(account).albumId })
        next = next.withoutAlbum(account, folder)
        return if (other == null) next else next.withAlbum(FolderAlbum(account, folder, other))
    }

    /**
     * "Try the same album again": a refusal can be passing, or about a photo and not the album,
     * and a new one would then be a second of the same name. Null when nothing was refused.
     */
    fun retryingSameAlbum(account: String, folder: String): BackupState? {
        val album = album(account, folder)?.takeIf { it.gone } ?: return null
        val asked =
            items.filter { it.albumFolder == folder && it.record(account).albumNeedsReview }.map { it.id }.toSet()
        return withAlbum(album.copy(gone = false)).withRecords(account, asked) { it.copy(membership = "Pending album") }
    }

    /** [RunNotices.shortfall] for [targets]. */
    fun shortfall(targets: List<Account>): String? =
        RunNotices.shortfall(
            offPhone = items.count { item -> item.gone && targets.any { item.record(it.id).key.isBlank() } },
            notAccepted = items.count { item -> targets.any { item.record(it.id).notAccepted } },
            unread = items.count { item -> targets.any { item.waitsForListing(it.id) } },
        )

    /** What the screen says when a started backup has nothing left to do. */
    fun doneNotice(targets: List<Account>): String =
        shortfall(targets)?.let { "$it Confirmed items are kept." } ?: "Selected media and albums are backed up."

    fun heldAlbums(): List<HeldAlbum> =
        included.flatMap { account ->
            items
                .filter { it.needsAlbum(account.id) && it.record(account.id).albumHold == ItemRecord.HELD }
                .groupBy { it.folderId }
                .map { (folder, held) -> HeldAlbum(account.id, folder, held.first().albumName, held.size) }
        }

    /** Whether a backup still has something to do for [item]. With no account to ask, it does. */
    fun isPending(item: MediaItem): Boolean {
        val targets = included.ifEmpty { accounts }
        return targets.isEmpty() || targets.any { item.needsWork(it.id) || item.waitsForListing(it.id) }
    }

    /**
     * The account [email] is signed in to with [credential]. A known account keeps its records,
     * its place, its spelling and its choice. A new one is included only as the first: one added
     * next to another waits for its switch, because a free account fills up fast when uploads
     * count against its storage (the Mac's storage check).
     */
    fun signedIn(email: String, credential: String): BackupState {
        val id = Policy.accountKey(email)
        if (account(id) != null)
            return copy(accounts = accounts.map {
                if (it.id == id) it.copy(credential = credential, signInNeeded = false) else it
            })
        return copy(accounts = accounts + Account(id, email, credential, included = accounts.isEmpty()))
    }

    /** Without the account and everything recorded for it; the queue and other accounts stay. */
    fun removing(id: String) =
        copy(
            accounts = accounts.filterNot { it.id == id },
            replicateReference = if (replicateReference == id) "" else replicateReference,
            replicateOff = replicateOff - id,
            albums = albums.filterNot { it.account == id },
            items = items.map { it.copy(records = it.records - id) },
        )

    /**
     * A new version string means MediaStore may have numbered its files anew. Nothing is
     * deleted: each row with a number waits, unread, until its own folder is listed again.
     */
    fun withMediaVersion(version: String): BackupState {
        if (version.isEmpty() || version == mediaVersion) return this
        if (mediaVersion.isEmpty()) return copy(mediaVersion = version)
        return copy(
            mediaVersion = version,
            items = items.map {
                when {
                    it.folderId.isBlank() || it.uri.isEmpty() -> it
                    // Nothing is left to list it in; only its number has to go.
                    it.gone -> it.retired()
                    else -> it.copy(id = "renumbered:${UUID.randomUUID()}", uri = "", was = it.id)
                }
            },
            dismissed = dismissed.map { it.copy(id = "") }.toSet(),
        )
    }

    /**
     * The folder's currently accessible media takes the place of what was listed of it. Records
     * stay with their files, so nothing confirmed is uploaded again, and an item Google confirmed
     * stays listed after it leaves the phone. [byPerson] is the folder being added by hand, which
     * watches it and brings back what had been taken off the list. [knownOnly] takes no new file:
     * the folder is listed for what it already had.
     */
    fun withFolder(
        folder: DeviceFolder,
        media: List<DeviceMedia>,
        byPerson: Boolean,
        knownOnly: Boolean = false,
    ): BackupState {
        val watched =
            if (!byPerson || folders.any { it.id == folder.id }) folders
            else folders + WatchedFolder(folder.id, folder.name)
        // Nothing at all from a folder with rows still waiting is a library not yet refilled
        // after its renumbering, not an emptied folder: it stays unread.
        if (media.isEmpty() && items.any { it.folderId == folder.id && it.was.isNotEmpty() })
            return copy(folders = watched)
        val stillDismissed =
            if (!byPerson) dismissed
            else dismissed.filterNot { gone -> media.any { gone.hides(folder.id, it) } }.toSet()
        val shown = media.filterNot { candidate -> stillDismissed.any { it.hides(folder.id, candidate) } }
        val byId = items.associateBy { it.id }
        fun known(candidate: DeviceMedia) =
            byId[candidate.stableId]?.takeIf { sameNumber(it.id, it.name, it.size, candidate) }
        val claimed = claims(folder.id, shown.filter { known(it) == null })
        /** Rows this listing took over, by the id they had. */
        val used = mutableSetOf<String>()
        val listed =
            shown.mapNotNull { candidate ->
                val fresh =
                    MediaItem(
                        id = candidate.stableId,
                        uri = candidate.uri,
                        name = candidate.name,
                        albumName = folder.name,
                        folderId = folder.id,
                        size = candidate.size,
                    )
                val known = known(candidate)
                val old = claimed[candidate.stableId]
                when {
                    known != null -> {
                        used += known.id
                        // A photo moved between folders keeps its number: it has one row, under where it is now.
                        if (known.folderId != folder.id) fresh.movedFrom(known)
                        else known.copy(uri = candidate.uri, name = candidate.name, size = candidate.size, gone = false)
                    }
                    old != null -> {
                        used += old.id
                        old.copy(
                            id = candidate.stableId, uri = candidate.uri, name = candidate.name,
                            size = candidate.size, gone = false, was = "",
                        )
                    }
                    knownOnly -> null
                    else -> fresh
                }
            }
        val taken = listed.map { it.id }.toSet()
        val rest =
            items.filterNot { it.id in used }.mapNotNull {
                when {
                    // Its number now names another file.
                    it.id in taken -> if (it.remembered) it.retired() else null
                    it.folderId != folder.id -> it
                    // A row still waiting is kept too: the listing may be a partial one.
                    it.remembered || it.was.isNotEmpty() -> it.copy(gone = true, was = "")
                    else -> null
                }
            }
        val (here, elsewhere) = rest.partition { it.folderId == folder.id }
        return copy(
            items = elsewhere + listed + here,
            dismissed = stillDismissed,
            folders = watched,
        )
    }

    /**
     * Rows of [folder] that no number names any more (retired, or waiting since MediaStore
     * numbered its files anew), by the file in [media] each one is. Name and size must both
     * agree: a number that may have been given to another file proves nothing with only one of
     * them, and a file wrongly taken for a confirmed one is never uploaded. A renamed or edited
     * one is listed as new, where its bytes' hash still finds the earlier upload.
     */
    private fun claims(folder: String, media: List<DeviceMedia>): Map<String, MediaItem> {
        // Indexed, not searched: a folder can hold tens of thousands, and this runs under the
        // store's lock. A size never read (0) matches nothing.
        val free =
            items.filter { it.folderId == folder && it.uri.isEmpty() && it.size > 0 }
                .groupByTo(HashMap()) { it.name to it.size }
        val claimed = HashMap<String, MediaItem>()
        fun same(candidate: DeviceMedia) = free[candidate.name to candidate.size]
        // Among equals, the one that had this number.
        for (candidate in media) {
            val rows = same(candidate) ?: continue
            val index = rows.indexOfFirst { it.was == candidate.stableId }
            if (index >= 0) claimed[candidate.stableId] = rows.removeAt(index)
        }
        for (candidate in media) {
            if (candidate.stableId in claimed) continue
            val rows = same(candidate)
            if (!rows.isNullOrEmpty()) claimed[candidate.stableId] = rows.removeAt(0)
        }
        return claimed
    }

    /** Takes an item off the list, for good if its folder is watched. */
    /**
     * Adds what the person picked, leaving out what is already listed. The line under the count
     * says how many of them were new, which is all it ever meant.
     */
    fun withPicked(picked: List<MediaItem>): BackupState {
        val fresh = picked.filter { new -> items.none { it.uri == new.uri } }.distinctBy { it.uri }
        return copy(
            items = items + fresh,
            notice =
                if (fresh.isEmpty()) "Already in the list."
                else "${fresh.size} selected. Start when you're ready.",
        )
    }

    fun withoutItem(id: String): BackupState {
        val item = items.firstOrNull { it.id == id } ?: return this
        return copy(
            items = items - item,
            // Whatever the line said was about the list before this removal.
            notice = "",
            dismissed =
                if (folders.none { it.id == item.folderId }) dismissed
                // A row with no uri has no number of its own: the file is told by name and size.
                else dismissed + Dismissed(if (item.uri.isEmpty()) "" else id, item.folderId, item.name, item.size),
        )
    }

    fun including(id: String, included: Boolean) =
        copy(accounts = accounts.map { if (it.id == id) it.copy(included = included) else it })

    fun withRecords(account: String, ids: Set<String>, change: (ItemRecord) -> ItemRecord) =
        if (account(account) == null) this
        else copy(items = items.map { if (it.id in ids) it.with(account, change) else it })
}

/** queue.json. */
object QueueCodec {
    /** The one credential file of the builds that held one account (0.6.4 and earlier). */
    const val SINGLE_ACCOUNT_CREDENTIAL = "account.enc"

    fun encode(state: BackupState): String =
        JSONObject()
            .put("generation", state.generation)
            .put("quality", state.quality)
            .put("parallelUploads", state.parallelUploads)
            .put("selection", JSONArray(state.selection))
            .put("replicateReference", state.replicateReference)
            .put("replicateOff", JSONArray(state.replicateOff.toList()))
            .put(
                "automatic",
                JSONObject()
                    .put("enabled", state.automatic.enabled)
                    .put("wifiOnly", state.automatic.wifiOnly)
                    .put("onlyWhileCharging", state.automatic.onlyWhileCharging)
                    .put("notWhenBatteryLow", state.automatic.notWhenBatteryLow)
                    .put("every", state.automatic.schedule.every.name)
                    .put("minuteOfDay", state.automatic.schedule.minuteOfDay),
            )
            .put(
                "updates",
                JSONObject()
                    .put("automatic", state.updates.automatic)
                    .put("checkedAt", state.updates.checkedAt)
                    .put("failedAt", state.updates.failedAt)
                    .put("skipped", state.updates.skipped)
                    .put("found", state.updates.found),
            )
            .put(
                "folders",
                JSONArray(state.folders.map { JSONObject().put("id", it.id).put("name", it.name) }),
            )
            .put(
                "dismissed",
                JSONArray(state.dismissed.map {
                    JSONObject().put("id", it.id).put("folder", it.folder).put("name", it.name).put("size", it.size)
                }),
            )
            .put("mediaVersion", state.mediaVersion)
            .put(
                "marks",
                JSONObject()
                    .put("interruptedAt", state.marks.interruptedAt)
                    .put("foregroundRefusedAt", state.marks.foregroundRefusedAt)
                    .put("failureNotifiedAt", state.marks.failureNotifiedAt)
                    .put("cutOffNotifiedAt", state.marks.cutOffNotifiedAt)
                    .put("lastStartedAt", state.marks.lastStartedAt)
                    .put("dueAt", state.marks.dueAt),
            )
            .put(
                "accounts",
                JSONArray(state.accounts.map {
                    JSONObject()
                        .put("id", it.id)
                        .put("email", it.email)
                        .put("credential", it.credential)
                        .put("included", it.included)
                        .put("signInNeeded", it.signInNeeded)
                }),
            )
            .put(
                "albums",
                JSONArray(state.albums.map {
                    JSONObject().put("account", it.account).put("folder", it.folder).put("id", it.id).put("gone", it.gone)
                }),
            )
            .put("items", JSONArray(state.items.map(::encode)))
            .toString()

    private fun encode(item: MediaItem): JSONObject {
        val records = JSONObject()
        item.records.forEach { (account, record) ->
            records.put(
                account,
                JSONObject()
                    .put("status", record.status)
                    .put("key", record.key)
                    .put("progress", record.progress)
                    .put("albumId", record.albumId)
                    .put("membership", record.membership)
                    .put("albumHold", record.albumHold)
                    .put("lost", record.lost)
                    .put("force", record.force)
                    .put("notAccepted", record.notAccepted),
            )
        }
        return JSONObject()
            .put("id", item.id)
            .put("uri", item.uri)
            .put("name", item.name)
            .put("albumName", item.albumName)
            .put("sha256", item.sha256)
            .put("folderId", item.folderId)
            .put("gone", item.gone)
            .put("interrupted", item.interrupted)
            .put("size", item.size)
            .put("was", item.was)
            .put("records", records)
    }

    /**
     * Also reads the single-account queue, which has an "email" and each item's record flat in
     * the item: they become that account's records, so nothing confirmed is uploaded again. Its
     * credential stays in [SINGLE_ACCOUNT_CREDENTIAL], so the upgrade moves no secret.
     */
    fun decode(text: String): BackupState {
        val j = JSONObject(text)
        val single = !j.has("accounts")
        val accounts =
            if (single) {
                val email = j.optString("email")
                if (email.isBlank()) emptyList()
                else listOf(Account(Policy.accountKey(email), email, SINGLE_ACCOUNT_CREDENTIAL))
            } else {
                j.getJSONArray("accounts").objects().map {
                    Account(
                        it.getString("id"),
                        it.getString("email"),
                        it.getString("credential"),
                        it.getBoolean("included"),
                        it.optBoolean("signInNeeded"),
                    )
                }
            }
        // Creations by name an older build left unanswered, by account and folder.
        val unanswered = mutableSetOf<Pair<String, String>>()
        val items =
            j.getJSONArray("items").objects().map { item ->
                val stored =
                    if (single) accounts.associate { it.id to item }
                    else {
                        val all = item.getJSONObject("records")
                        all.keys().asSequence().associateWith { all.getJSONObject(it) }
                    }
                val records = stored.mapValues { (_, it) -> record(it) }.filterValues { it != ItemRecord() }
                val folder =
                    item.optString("folderId").ifBlank { "legacy-name:${item.optString("albumName")}" }
                stored.forEach { (account, it) ->
                    if (it.optString("albumCreation") == "Attempted" && it.optString("albumId").isBlank())
                        unanswered += account to folder
                }
                MediaItem(
                    item.getString("id"),
                    item.getString("uri"),
                    item.getString("name"),
                    item.optString("albumName"),
                    item.optString("sha256"),
                    item.optString("folderId"),
                    records,
                    item.optBoolean("gone"),
                    item.optInt("interrupted"),
                    item.optLong("size"),
                    item.optString("was"),
                )
            }
        // An older queue holds folders only as its items: each was added by hand.
        val folders =
            j.optJSONArray("folders")?.objects()?.map { WatchedFolder(it.getString("id"), it.getString("name")) }
                ?: items.filter { it.folderId.isNotBlank() }
                    .distinctBy { it.folderId }
                    .map { WatchedFolder(it.folderId, it.albumName) }
        val automatic = j.optJSONObject("automatic") ?: JSONObject()
        val marks = j.optJSONObject("marks") ?: JSONObject()
        val updates = j.optJSONObject("updates") ?: JSONObject()
        val defaults = AutomaticSettings()
        // Read from the rows as they were stored, before any two are merged.
        val albums =
            j.optJSONArray("albums")?.objects()?.map {
                FolderAlbum(it.getString("account"), it.getString("folder"), it.optString("id"), it.optBoolean("gone"))
            } ?: albumsOf(items, unanswered)
        return BackupState(
            accounts,
            items.oneRowEach(),
            albums = albums,
            automatic =
                AutomaticSettings(
                    automatic.optBoolean("enabled", defaults.enabled),
                    automatic.optBoolean("wifiOnly", defaults.wifiOnly),
                    automatic.optBoolean("onlyWhileCharging", defaults.onlyWhileCharging),
                    automatic.optBoolean("notWhenBatteryLow", defaults.notWhenBatteryLow),
                    // A value this version does not know costs that value alone.
                    BackupSchedule(
                        Every.entries.firstOrNull { it.name == automatic.optString("every") }
                            ?: defaults.schedule.every,
                        automatic.optInt("minuteOfDay", defaults.schedule.minuteOfDay)
                            .takeIf { it in 0 until 24 * 60 } ?: defaults.schedule.minuteOfDay,
                    ),
                ),
            updates =
                UpdateSettings(
                    updates.optBoolean("automatic", true),
                    updates.optLong("checkedAt"),
                    updates.optLong("failedAt"),
                    updates.optString("skipped"),
                    updates.optString("found"),
                ),
            folders = folders,
            // An entry in another shape is dropped: it must not make the whole queue unreadable.
            dismissed =
                j.optJSONArray("dismissed")?.let { a -> (0 until a.length()).mapNotNull(a::optJSONObject) }
                    ?.map {
                        Dismissed(it.optString("id"), it.optString("folder"), it.optString("name"), it.optLong("size"))
                    }
                    ?.toSet()
                    .orEmpty(),
            mediaVersion = j.optString("mediaVersion"),
            marks =
                AutomaticMarks(
                    marks.optLong("interruptedAt"),
                    marks.optLong("foregroundRefusedAt"),
                    marks.optLong("failureNotifiedAt"),
                    marks.optLong("cutOffNotifiedAt"),
                    marks.optLong("lastStartedAt"),
                    marks.optLong("dueAt"),
                ),
            quality = j.optString("quality", "original"),
            parallelUploads =
                j.optInt("parallelUploads", UploadParallelism.AUTOMATIC)
                    .coerceIn(UploadParallelism.AUTOMATIC, UploadParallelism.UNMETERED_CAP),
            generation = j.optString("generation", UUID.randomUUID().toString()),
            selection = j.strings("selection"),
            replicateReference = j.optString("replicateReference"),
            replicateOff = j.strings("replicateOff").toSet(),
        )
    }

    /**
     * Each folder's album, for a queue written before folders had records. 0.6.4 made another
     * album for a folder on every run that added to it, so one can be split across several: the
     * one most rows are in is kept, on a tie that of the row listed first. A creation it never
     * heard back about counts only where the folder has no album at all.
     */
    private fun albumsOf(items: List<MediaItem>, unanswered: Set<Pair<String, String>>): List<FolderAlbum> {
        val known =
            items
                .flatMap { item -> item.records.map { (account, record) -> (account to item.albumFolder) to record.albumId } }
                .groupBy({ it.first }, { it.second })
                .mapNotNull { (key, ids) -> mostHeld(ids)?.let { FolderAlbum(key.first, key.second, it) } }
        val named = known.map { it.account to it.folder }.toSet()
        return known + (unanswered - named).map { (account, folder) -> FolderAlbum(account, folder) }
    }

    /**
     * 0.6.4 could list a moved photo under both folders; the screen keys rows by id. The later
     * row is the later listing.
     */
    private fun List<MediaItem>.oneRowEach(): List<MediaItem> {
        val rows = LinkedHashMap<String, MediaItem>()
        forEach { item -> rows[item.id] = rows.remove(item.id)?.let(item::movedFrom) ?: item }
        return rows.values.toList()
    }

    private fun JSONObject.strings(key: String) =
        optJSONArray(key)?.let { a -> (0 until a.length()).map(a::getString) }.orEmpty()

    private fun record(j: JSONObject): ItemRecord {
        val record =
            ItemRecord(
                j.optString("status", "Ready"),
                j.optString("key"),
                j.optDouble("progress", 0.0).toFloat(),
                j.optString("albumId"),
                j.optString("membership"),
                j.optString("albumHold"),
                j.optInt("lost"),
                j.optBoolean("force"),
                j.optBoolean("notAccepted"),
            )
        // 0.6.4 left "Creating remote album" on rows that were already in one.
        return if (record.albumId.isBlank()) record else record.copy(membership = "Added")
    }

    private fun JSONArray.objects() = (0 until length()).map(::getJSONObject)
}
