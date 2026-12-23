package com.photosbackup.domain

import org.json.JSONArray
import org.json.JSONObject

// The Android half of the Replicate commands in docs/REPLICATE.md, ported from the Mac's
// ReplicateProtocol.swift. Decoding is tolerant: a missing or newer field never fails a line.

/** The requests. `auth_data` appears in the body handed to the bridge and nowhere else. */
object ReplicateRequest {
    private const val TIMEOUT = 60

    fun snapshot(auth: String, out: String): String =
        JSONObject()
            .put("command", "snapshot")
            .put("auth_data", auth)
            .put("out", out)
            .put("timeout", TIMEOUT)
            .toString()

    /** No credential and no `scopes`, which means every scope (the Mac sends them all). */
    fun plan(source: String, target: String, ledger: String, out: String): String =
        JSONObject()
            .put("command", "replicate-plan")
            .put("source", source)
            .put("target", target)
            .put("ledger", ledger)
            .put("out", out)
            .toString()

    fun apply(
        auth: String,
        sourceAuth: String,
        plan: String,
        source: String,
        target: String,
        ledger: String,
        workDir: String,
        threads: Int,
        confirmRemovals: Boolean,
        allowTitleFills: Boolean,
        maxTempBytes: Long,
    ): String =
        JSONObject()
            .put("command", "replicate-apply")
            .put("auth_data", auth)
            .put("source_auth_data", sourceAuth)
            .put("plan", plan)
            .put("source", source)
            .put("target", target)
            .put("ledger", ledger)
            .put("work_dir", workDir)
            .put("threads", threads)
            .put("confirm_removals", confirmRemovals)
            .put("allow_title_fills", allowTitleFills)
            .put("max_temp_bytes", maxTempBytes)
            .put("timeout", TIMEOUT)
            .toString()
}

/** What one complete read of an account found. */
data class SnapshotReport(
    val items: Int = 0,
    val albums: Int = 0,
    val untitled: Int = 0,
    val unhashed: Int = 0,
    val locked: Int = 0,
    val undecoded: Int = 0,
    val unreadable: Int = 0,
    val sharedAlbums: Int = 0,
    /** False when the read ended early. */
    val complete: Boolean = false,
)

data class PlanSummary(
    val copy: Int = 0,
    val copyBytes: Long = 0,
    val albumsCreate: Int = 0,
    val albumsFill: Int = 0,
    val albumAdds: Int = 0,
    val archive: Int = 0,
    val favourite: Int = 0,
    val trash: Int = 0,
    val albumRemovals: Int = 0,
    /** Of [albumsFill], albums matched by title alone, filled only on the owner's confirmation. */
    val titleFills: Int = 0,
    val albumsHeldShared: Int = 0,
    val albumsHeldUntitled: Int = 0,
) {
    /** Nothing for Replicate to do: held albums are work deliberately not done. */
    val isEmpty: Boolean
        get() = listOf(copy, albumsCreate, albumsFill, albumAdds, archive, favourite, trash, albumRemovals).all { it == 0 }
}

data class PlanSkipped(
    val targetTrashed: Int = 0,
    val untitledAlbums: Int = 0,
    val unhashed: Int = 0,
    val locked: Int = 0,
    val unreadable: Int = 0,
)

enum class RemovalsHold { SOURCE_INCOMPLETE, OTHER }

enum class AlbumCreateHold { TARGET_INCOMPLETE, TARGET_UNTITLED, OTHER }

data class PlanHeld(val removals: RemovalsHold? = null, val albumCreate: AlbumCreateHold? = null)

data class ReplicateTotals(
    val copied: Int = 0,
    val existing: Int = 0,
    val failed: Int = 0,
    val albumsCreated: Int = 0,
    val albumsFilled: Int = 0,
    val albumsFailed: Int = 0,
    val albumsAdopted: Int = 0,
    val albumAdds: Int = 0,
    val archived: Int = 0,
    val unarchived: Int = 0,
    val favourited: Int = 0,
    val unfavourited: Int = 0,
    val trashed: Int = 0,
    val removalsUnconfirmed: Int = 0,
    val removalsStillInReference: Int = 0,
    val removalsUnchecked: Int = 0,
    val albumRemovalsUnsupported: Int = 0,
    val titleFillsUnconfirmed: Int = 0,
    val flagsFailed: Int = 0,
) {
    operator fun plus(o: ReplicateTotals) =
        ReplicateTotals(
            copied + o.copied,
            existing + o.existing,
            failed + o.failed,
            albumsCreated + o.albumsCreated,
            albumsFilled + o.albumsFilled,
            albumsFailed + o.albumsFailed,
            albumsAdopted + o.albumsAdopted,
            albumAdds + o.albumAdds,
            archived + o.archived,
            unarchived + o.unarchived,
            favourited + o.favourited,
            unfavourited + o.unfavourited,
            trashed + o.trashed,
            removalsUnconfirmed + o.removalsUnconfirmed,
            removalsStillInReference + o.removalsStillInReference,
            removalsUnchecked + o.removalsUnchecked,
            albumRemovalsUnsupported + o.albumRemovalsUnsupported,
            titleFillsUnconfirmed + o.titleFillsUnconfirmed,
            flagsFailed + o.flagsFailed,
        )
}

/** One line from the bridge. */
sealed interface ReplicateEvent {
    data class SnapshotProgress(val pages: Int, val items: Int) : ReplicateEvent

    data class Snapshot(val report: SnapshotReport) : ReplicateEvent

    data class Plan(val summary: PlanSummary, val skipped: PlanSkipped, val held: PlanHeld, val alarm: Boolean) :
        ReplicateEvent

    data class Progress(val phase: String, val done: Long, val total: Long, val bytesDown: Long, val bytesUp: Long) :
        ReplicateEvent

    data class Item(val dedup: String, val existing: Boolean) : ReplicateEvent

    data class ItemFailed(val name: String, val message: String) : ReplicateEvent

    data class Album(val created: Boolean, val added: Int, val adopted: Boolean) : ReplicateEvent

    data class AlbumFailed(val title: String, val message: String) : ReplicateEvent

    data class FlagFailed(val count: Int) : ReplicateEvent

    data class Done(val totals: ReplicateTotals) : ReplicateEvent

    /** The message is dropped: it is the provider's own text, which may hold a signed address. */
    data class Fatal(val kind: String) : ReplicateEvent

    data object Stopped : ReplicateEvent

    data object Other : ReplicateEvent

    companion object {
        fun decode(raw: String): ReplicateEvent? {
            val j = runCatching { JSONObject(raw) }.getOrNull() ?: return null
            return when (j.optString("type")) {
                "snapshot_progress" -> SnapshotProgress(j.optInt("pages"), j.optInt("items"))
                "snapshot" ->
                    Snapshot(
                        SnapshotReport(
                            items = j.optInt("items"),
                            albums = j.optInt("albums"),
                            untitled = j.optInt("untitled"),
                            unhashed = j.optInt("unhashed"),
                            locked = j.optInt("locked"),
                            undecoded = j.optInt("undecoded"),
                            unreadable = j.optInt("unreadable"),
                            sharedAlbums = j.optInt("shared_albums"),
                            complete = j.optBoolean("complete"),
                        )
                    )
                "plan" -> plan(j)
                "replicate_progress" ->
                    Progress(
                        j.optString("phase"),
                        j.optLong("done"),
                        j.optLong("total"),
                        j.optLong("bytes_down"),
                        j.optLong("bytes_up"),
                    )
                "replicate_item" -> Item(j.optString("dedup"), j.optString("status") == "existing")
                "replicate_item_failed" -> ItemFailed(j.text("name") ?: "A file", j.text("message") ?: "copy failed")
                "replicate_album" -> Album(j.optBoolean("created"), j.optInt("added"), j.optBoolean("adopted"))
                "replicate_album_failed" ->
                    AlbumFailed(j.text("title") ?: "An album", j.text("message") ?: "adding to the album failed")
                "replicate_flag_failed" -> FlagFailed(j.optInt("count", 1))
                "replicate_done" -> Done(totals(j))
                "fatal" -> Fatal(j.optString("kind"))
                "stopped" -> Stopped
                else -> Other
            }
        }

        private fun plan(j: JSONObject): Plan {
            val s = j.optJSONObject("summary") ?: JSONObject()
            val k = j.optJSONObject("skipped") ?: JSONObject()
            val h = j.optJSONObject("held") ?: JSONObject()
            return Plan(
                PlanSummary(
                    copy = s.optInt("copy"),
                    copyBytes = s.optLong("copy_bytes"),
                    albumsCreate = s.optInt("albums_create"),
                    albumsFill = s.optInt("albums_fill"),
                    albumAdds = s.optInt("album_adds"),
                    archive = s.optInt("archive"),
                    favourite = s.optInt("favourite"),
                    trash = s.optInt("trash"),
                    albumRemovals = s.optInt("album_removals"),
                    titleFills = s.optInt("title_fills"),
                    albumsHeldShared = s.optInt("albums_held_shared"),
                    albumsHeldUntitled = s.optInt("albums_held_untitled"),
                ),
                PlanSkipped(
                    targetTrashed = k.optInt("target_trashed"),
                    untitledAlbums = k.optInt("untitled_albums"),
                    unhashed = k.optInt("unhashed"),
                    locked = k.optInt("locked"),
                    unreadable = k.optInt("unreadable"),
                ),
                PlanHeld(
                    removals =
                        h.text("removals")?.let {
                            if (it == "source_incomplete") RemovalsHold.SOURCE_INCOMPLETE else RemovalsHold.OTHER
                        },
                    albumCreate =
                        h.text("album_create")?.let {
                            when (it) {
                                "target_incomplete" -> AlbumCreateHold.TARGET_INCOMPLETE
                                "target_untitled" -> AlbumCreateHold.TARGET_UNTITLED
                                else -> AlbumCreateHold.OTHER
                            }
                        },
                ),
                j.optBoolean("alarm"),
            )
        }

        private fun totals(j: JSONObject) =
            ReplicateTotals(
                copied = j.optInt("copied"),
                existing = j.optInt("existing"),
                failed = j.optInt("failed"),
                albumsCreated = j.optInt("albums_created"),
                albumsFilled = j.optInt("albums_filled"),
                albumsFailed = j.optInt("albums_failed"),
                albumsAdopted = j.optInt("albums_adopted"),
                albumAdds = j.optInt("album_adds"),
                archived = j.optInt("archived"),
                unarchived = j.optInt("unarchived"),
                favourited = j.optInt("favourited"),
                unfavourited = j.optInt("unfavourited"),
                trashed = j.optInt("trashed"),
                removalsUnconfirmed = j.optInt("removals_unconfirmed"),
                removalsStillInReference = j.optInt("removals_still_in_reference"),
                removalsUnchecked = j.optInt("removals_unchecked"),
                albumRemovalsUnsupported = j.optInt("album_removals_unsupported"),
                titleFillsUnconfirmed = j.optInt("title_fills_unconfirmed"),
                flagsFailed = j.optInt("flags_failed"),
            )
    }
}

/** A JSON null or an absent key is null; org.json's optString would make it "null" or "". */
private fun JSONObject.text(key: String): String? = if (isNull(key)) null else optString(key)

enum class AlbumMatch { LEDGER, TITLE, NEW }

enum class AlbumHold { TARGET_SHARED, TARGET_UNTITLED, OTHER }

/** One album entry of the plan: an album to create, or one that gets [adds] items. */
data class PlanAlbum(
    val title: String,
    val creates: Boolean,
    val adds: Int,
    /** The target album's id; confirmations compare these, never titles. */
    val target: String?,
    val matched: AlbumMatch,
    val held: AlbumHold?,
    /** What a held album would have received. */
    val wouldAdd: Int = 0,
)

data class TrashEntry(val dedup: String, val name: String)

/** Out of an album: gpmc 0.9.0 cannot, so these are for the owner to do by hand. */
data class AlbumRemoval(val title: String, val name: String)

data class PlanRemovals(
    val trash: List<TrashEntry> = emptyList(),
    val album: List<AlbumRemoval> = emptyList(),
    val alarm: Boolean = false,
)

/** The parts of a plan file the app reads. The copy list stays in the file for the bridge. */
data class PlanFile(
    val removals: PlanRemovals = PlanRemovals(),
    val albums: List<PlanAlbum> = emptyList(),
    /** The largest file to be copied, for the free-space check. */
    val largestCopy: Long = 0,
) {
    companion object {
        fun parse(text: String): PlanFile {
            val j = JSONObject(text)
            val removals = j.optJSONObject("removals") ?: JSONObject()
            val copies = j.optJSONArray("copy") ?: JSONArray()
            var largest = 0L
            for (i in 0 until copies.length()) largest = maxOf(largest, copies.optJSONObject(i)?.optLong("size") ?: 0L)
            return PlanFile(
                removals =
                    PlanRemovals(
                        trash = removals.list("trash") { TrashEntry(it.getString("dedup"), it.getString("name")) },
                        album = removals.list("album") { AlbumRemoval(it.getString("title"), it.getString("name")) },
                        alarm = removals.optBoolean("alarm"),
                    ),
                albums = j.list("albums", ::album).filter { it.adds > 0 || it.held != null },
                largestCopy = largest,
            )
        }

        /**
         * One entry that cannot be read empties the whole list: the caller compares its size
         * with the plan's count, so the owner never confirms a list that is shorter than the plan.
         */
        private fun <T> JSONObject.list(key: String, item: (JSONObject) -> T): List<T> =
            runCatching {
                    val array = optJSONArray(key) ?: JSONArray()
                    (0 until array.length()).map { item(array.getJSONObject(it)) }
                }
                .getOrDefault(emptyList())

        private fun album(j: JSONObject): PlanAlbum {
            val target = j.text("target")
            val wire =
                j.text("matched")?.let {
                    when (it) {
                        "ledger" -> AlbumMatch.LEDGER
                        "new" -> AlbumMatch.NEW
                        else -> AlbumMatch.TITLE
                    }
                }
            val creates = wire?.let { it == AlbumMatch.NEW } ?: (target == null)
            return PlanAlbum(
                title = j.text("title").orEmpty(),
                creates = creates,
                adds = j.optJSONArray("add")?.length() ?: 0,
                target = target,
                // As the bridge: an entry that does not say how it was found was matched by title.
                matched = wire ?: if (creates) AlbumMatch.NEW else AlbumMatch.TITLE,
                held =
                    j.text("held")?.let {
                        when (it) {
                            "target_shared" -> AlbumHold.TARGET_SHARED
                            "target_untitled" -> AlbumHold.TARGET_UNTITLED
                            else -> AlbumHold.OTHER
                        }
                    },
                wouldAdd = j.optInt("would_add"),
            )
        }
    }
}

/** What the preview found for one target. */
data class TargetPlan(
    val summary: PlanSummary = PlanSummary(),
    val skipped: PlanSkipped = PlanSkipped(),
    val held: PlanHeld = PlanHeld(),
    /** Raised by the bridge: the reference read looks incomplete, or the removals are a large share. */
    val alarm: Boolean = false,
    val removals: PlanRemovals = PlanRemovals(),
    /** The removals cannot be listed by name; none is ever applied that was not listed. */
    val removalsUnlisted: Boolean = false,
    val albums: List<PlanAlbum> = emptyList(),
    val albumsUnlisted: Boolean = false,
    val largestCopy: Long = 0,
) {
    val albumsToCreate
        get() = albums.filter { it.creates && it.held == null }
    /** Albums an earlier Replicate paired: filled without asking. */
    val albumsPaired
        get() = albums.filter { !it.creates && it.held == null && it.matched != AlbumMatch.TITLE }
    /** Matched by title alone: filled only when the owner confirms this list for this run. */
    val albumsTitleMatched
        get() = albums.filter { !it.creates && it.held == null && it.matched == AlbumMatch.TITLE }

    fun albumsHeld(reason: AlbumHold) = albums.filter { it.held == reason }

    /** With the list unread, the plan's own counts still say what is held: a hold is never hidden. */
    val heldSharedCount
        get() = maxOf(albumsHeld(AlbumHold.TARGET_SHARED).size, summary.albumsHeldShared)

    val holdsUntitled
        get() = albumsHeld(AlbumHold.TARGET_UNTITLED).isNotEmpty() || summary.albumsHeldUntitled > 0

    /** The list is unread and the plan has albums it should have named. */
    val titlesUnread
        get() =
            albumsUnlisted &&
                summary.albumsCreate + summary.albumsFill + summary.albumsHeldShared + summary.albumsHeldUntitled > 0

    /** What a confirmation covers: ids, never titles, since two albums may share one. */
    val titleMatchedIds
        get() = albumsTitleMatched.mapNotNull { it.target }.toSet()

    /** The items the warning lists, and the number a confirmation covers. */
    val removalCount
        get() = if (removalsUnlisted) 0 else removals.trash.size

    val hasWork
        get() = !summary.isEmpty

    companion object {
        /**
         * @param file null when the plan file could not be read. A list whose length differs
         * from the plan's count is treated the same way, so it is never confirmable.
         */
        fun of(plan: ReplicateEvent.Plan, file: PlanFile?): TargetPlan {
            val made =
                TargetPlan(
                    summary = plan.summary,
                    skipped = plan.skipped,
                    held = plan.held,
                    alarm = plan.alarm || file?.removals?.alarm == true,
                    removals = file?.removals ?: PlanRemovals(),
                    albums = file?.albums.orEmpty(),
                    largestCopy = file?.largestCopy ?: 0,
                )
            return made.copy(
                removalsUnlisted = file == null || plan.summary.trash != made.removals.trash.size,
                // Every count the plan states about albums, so that one unreadable entry, which
                // empties the list, is noticed whatever the plan holds. Counted as the bridge
                // counts them: a shared hold only when it would have added something.
                albumsUnlisted =
                    file == null ||
                        plan.summary.titleFills != made.albumsTitleMatched.size ||
                        plan.summary.albumsCreate != made.albumsToCreate.size ||
                        plan.summary.albumsFill != made.albums.count { it.target != null && it.adds > 0 } ||
                        plan.summary.albumsHeldShared !=
                            made.albumsHeld(AlbumHold.TARGET_SHARED).count { it.wouldAdd > 0 } ||
                        plan.summary.albumsHeldUntitled != made.albumsHeld(AlbumHold.TARGET_UNTITLED).size,
            )
        }
    }
}

/** The storage a target charges for what Replicate copied to it: rule 1 says none. */
data class ReplicateCharge(
    /** Copied items found in the fresh read of the target. */
    val found: Int = 0,
    /** Of those, items with charged bytes. */
    val items: Int = 0,
    val bytes: Long = 0,
    /** The items the run copied: what [found] is out of. */
    val copied: Int = 0,
) {
    companion object {
        fun of(snapshot: String, copied: Set<String>): ReplicateCharge {
            val items = JSONObject(snapshot).getJSONObject("items")
            var found = 0
            var charged = 0
            var bytes = 0L
            for (key in copied) {
                val item = items.optJSONObject(key) ?: continue
                found += 1
                val q = item.optLong("q")
                if (q > 0) {
                    charged += 1
                    bytes += q
                }
            }
            return ReplicateCharge(found, charged, bytes, copied.size)
        }
    }
}
