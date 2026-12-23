package com.photosbackup.presentation

import com.photosbackup.domain.AlbumCreateHold
import com.photosbackup.domain.PlanSummary
import com.photosbackup.domain.ReplicateCharge
import com.photosbackup.domain.ReplicateTotals
import com.photosbackup.domain.SnapshotReport
import java.text.NumberFormat

/**
 * The words of the Replicate screen, the Mac's (ReplicateView.swift) with "this Mac" turned into
 * this phone. Apart from the composables so they can be tested without a device.
 */
object ReplicateText {
    const val INTRODUCTION =
        "Pick one account as the reference. Replicate brings every other account in line with it: the same photos, the same albums with the same contents, the same archive and favourites. It copies what was done in Google Photos itself, which a backup from this phone does not."
    const val READ_ONLY = "Nothing is changed on the reference account. It is only read."
    const val INCOMPLETE_READ =
        "The reference account was not read completely, so photos it did not return look as if they had been deleted, and may be listed for removal. Preview again before replicating, and check any removal list closely."
    const val ALARM = "A large share of this account would be moved to the trash. Check the list before confirming anything."
    const val DATA_USE = "Copies are downloaded to this device and uploaded again, which on mobile data counts against your plan."
    const val REMOVALS_HELD =
        "No removals are proposed, because the reference account could not be read completely. There is nothing to confirm."
    const val TITLE_FILLS_UNCONFIRMED =
        "These albums have the same title as one of the reference account's, but Replicate did not pair them. Until you confirm them, nothing is added to them in this run, and they are offered again at the next preview."
    const val TITLE_SHEET_INTRO =
        "Each of these albums on this account has the same title as one of the reference account's. Replicate did not make them. Google's record marks none of them as shared, and an album it marks as shared is never filled and is not listed here. If you know one of these is shared, do not confirm."
    const val SHARED_ALBUMS = "An album you have shared from this account shows whatever is added to it to the people it is shared with."
    const val PAIRED_ALBUMS =
        "Replicate keeps adding to these albums. If you share one from this account later, Replicate stops adding to it at the next preview that reads it as shared and lists it as left alone. What was added before you shared it is shared with the rest of the album."
    const val HELD_UNTITLED =
        "Not created: an album without a title on this account already holds some of these photos, so it may be the same album. Give that album a title in Google Photos, or remove it, and preview again."
    const val REMOVAL_BODY =
        "These were in the reference account when Replicate last ran and are gone from it now. They would be moved to this account's trash, where Google keeps them for 60 days. Nothing else is removed."
    const val REMOVAL_ALARM = "This is a large share of the account. Make sure these are items you meant to delete."
    const val MATCHED_BY_CONTENT =
        "Photos are matched by their content, never by name. Every copy is uploaded the way a backup's original-quality upload is, so it is not meant to be charged to storage; after a run each target is read again and any charge is shown."
    const val ONLY_ADDS =
        "Replicate only adds, unless you confirm a list of removals for an account. A removal moves an item to that account's trash, and only for items the reference account has dropped since the last Replicate. Taking an item out of an album, and restoring from a trash, are not available yet."
    const val ALBUMS_RULE =
        "An album of the same title that already exists on another account gets photos only when you confirm it for that account. An album that is shared, or that holds other people's photos, is never filled: for a title match a private album is made instead, and an album paired earlier is left alone and nothing is created."
    const val NEVER_TOGETHER =
        "Replicate does not start while a backup is running, and a backup does not start while it runs. Stop ends the run cleanly, and Preview then continues where it left off."

    fun number(value: Long): String = NumberFormat.getIntegerInstance().format(value)

    fun number(value: Int) = number(value.toLong())

    /** What was moved to the trash; a count only the unsent result would have held is not a zero. */
    fun trashed(value: Int, unknown: Boolean) =
        when {
            !unknown -> number(value)
            value == 0 -> "Unknown"
            else -> "At least ${number(value)}"
        }

    fun flagsChanged(archive: Int, favourite: Int, unknown: Boolean): String {
        val both = "${number(archive)}, ${number(favourite)}"
        return when {
            !unknown -> both
            archive == 0 && favourite == 0 -> "Unknown"
            else -> "At least $both"
        }
    }

    /** "1 album", "2 albums". */
    fun count(value: Int, noun: String) = "${number(value)} $noun${if (value == 1) "" else "s"}"

    private fun one(value: Int, single: String, several: String) = if (value == 1) single else several

    fun sharedAlbums(n: Int) =
        "${count(n, "shared album")}; ${one(n, "it is", "they are")} replicated as private albums"

    fun unreadable(n: Int) = "${number(n)} could not be read and ${one(n, "is", "are")} left alone"

    /** What a read could not use; nothing when it could use everything. */
    fun readFacts(read: SnapshotReport, isReference: Boolean): List<String> = buildList {
        // The reference's incomplete read has a warning of its own.
        if (!isReference && !read.complete) add("This account was not read completely.")
        if (read.undecoded > 0)
            add("${count(read.undecoded, "row")} Google sent could not be read, so the read counts as incomplete")
        if (read.locked > 0) add("${number(read.locked)} in the Locked Folder, left alone")
        if (read.unreadable > 0) add(unreadable(read.unreadable))
        if (read.untitled > 0) add("${count(read.untitled, "album")} without a title, which Replicate skips")
        if (read.unhashed > 0)
            add("${count(read.unhashed, "item")} with no content hash, which Replicate cannot match and skips")
    }

    fun titleFillsUnlisted(n: Int) =
        "${count(n, "album")} matched by title could not be listed, so nothing is added to ${one(n, "it", "them")}."

    fun heldShared(n: Int) =
        "${number(n)} album${one(n, " is", "s are")} left alone on this account because ${one(n, "it is shared or holds", "they are shared or hold")} other people's photos."

    fun heldUnknown(n: Int) =
        "${number(n)} album${one(n, " is", "s are")} held back on this account for a reason this version of Photos Backup does not know, so nothing is created or added."

    fun albumCreateHeld(hold: AlbumCreateHold): String {
        val why =
            when (hold) {
                AlbumCreateHold.TARGET_INCOMPLETE -> "because its own albums could not all be read"
                AlbumCreateHold.TARGET_UNTITLED ->
                    "because it has albums without a title, so one of the same name cannot be ruled out"
                AlbumCreateHold.OTHER -> "because Replicate could not rule out that an album of that name exists"
            }
        return "No albums will be created on this account in this run, $why."
    }

    fun removalsPlanned(n: Int) =
        "${number(n)} to move to the trash. Without your confirmation, nothing is removed, and the removals stay listed here until you confirm them."

    fun removalsUnlisted(n: Int) =
        "${count(n, "removal")} planned, but the list could not be read, so none will be applied."

    fun albumRemovals(n: Int) =
        "${count(n, "item")} to take out of albums: do by hand in Google Photos. Replicate cannot do this yet."

    fun removalTitle(n: Int) = "Move ${count(n, "item")} to the trash?"

    fun confirmRemovals(n: Int, account: String) = "Move ${count(n, "item")} to the trash on $account"

    fun titleFillsTitle(n: Int) = "Add photos to ${count(n, "existing album")}?"

    fun confirmTitleFills(n: Int, account: String) =
        "Add to ${if (n == 1) "this" else "these ${number(n)}"} album${one(n, "", "s")} on $account"

    fun status(left: PlanSummary?) =
        when {
            left == null -> "Done"
            left.isEmpty -> "In line"
            else -> "Some work left"
        }

    /** Held albums are work deliberately not done; only the one the owner can resolve is said. */
    fun leftReading(left: PlanSummary): String {
        val base = if (left.isEmpty) "Checked again: nothing is left to do." else leftLine(left)
        val n = left.albumsHeldUntitled
        if (n == 0) return base
        return "$base ${number(n)} album${one(n, " was", "s were")} not created on purpose: an album without a title on this account already holds some of the same photos. Give the untitled album a title in Google Photos, or remove it, and preview again."
    }

    private fun leftLine(left: PlanSummary): String {
        val parts = buildList {
            if (left.copy > 0) add("${count(left.copy, "photo")} to copy")
            val albums = left.albumsCreate + left.albumsFill
            if (albums > 0) add("${count(albums, "album")} to create or fill")
            val flags = left.archive + left.favourite
            if (flags > 0) add(count(flags, "archive or favourite change"))
            if (left.trash > 0) add(count(left.trash, "removal"))
            if (left.albumRemovals > 0) add("${count(left.albumRemovals, "album removal")} to do by hand")
        }
        return "Checked again: left to do, ${parts.joinToString(", ")}. Preview again to continue."
    }

    fun storage(charge: ReplicateCharge?, size: (Long) -> String) =
        when {
            charge == null -> "Storage charged for the copies could not be read."
            // A copy the fresh read lacks has no charge to report, and no charge is not zero.
            charge.found < charge.copied -> partlyRead(charge, size)
            charge.bytes == 0L -> "Nothing the copies added counts against this account's storage."
            else ->
                "${count(charge.items, "copied item")} ${one(charge.items, "counts", "count")} against this account's storage: ${size(charge.bytes)}."
        }

    private fun partlyRead(charge: ReplicateCharge, size: (Long) -> String): String {
        if (charge.found == 0)
            return "None of the ${count(charge.copied, "copied item")} was found when the account was read again, so what they are charged is not known."
        val found =
            "${number(charge.found)} of ${count(charge.copied, "copied item")} ${one(charge.found, "was", "were")} found when the account was read again. "
        return found +
            if (charge.bytes == 0L) "Those add nothing to this account's storage; the rest are not known."
            else
                "${number(charge.items)} of those ${one(charge.items, "counts", "count")} against this account's storage: ${size(charge.bytes)}. The rest are not known."
    }

    data class Note(val text: String, val warning: Boolean)

    /** Every reason a count in a result is not work done, in the Mac's order. */
    fun resultNotes(
        totals: ReplicateTotals,
        confirmationLapsed: Boolean,
        titleFillsLapsed: Boolean,
        countsAreLowerBound: Boolean,
    ): List<Note> = buildList {
        fun plain(text: String) = add(Note(text, false))
        fun warn(text: String) = add(Note(text, true))
        if (totals.removalsUnconfirmed > 0)
            plain("${number(totals.removalsUnconfirmed)} planned removals were left alone, as you did not confirm them. They stay listed, and the next preview proposes them again until you confirm them.")
        if (countsAreLowerBound)
            warn("Google asked the app to slow down or a step ended early, so these counts may be short. The check below, made by reading the account again, is what is true.")
        if (confirmationLapsed)
            warn("Google asked the app to slow down and the plan was made again. It listed removals you had not seen, so this account went on without removals. Preview again to review them.")
        totals.removalsStillInReference.let { n ->
            if (n > 0)
                plain("${count(n, "item")} planned for the trash turned out to be in the reference account still, so ${one(n, "it was", "they were")} left alone and stay${one(n, "s", "")} pending.")
        }
        totals.removalsUnchecked.let { n ->
            if (n > 0)
                plain("${count(n, "item")} planned for the trash could not be checked against the reference account, so ${one(n, "it was", "they were")} left alone and stay${one(n, "s", "")} pending.")
        }
        totals.titleFillsUnconfirmed.let { n ->
            if (n > 0) {
                val them = one(n, "it", "them")
                plain("${count(n, "album")} matched by title ${one(n, "was", "were")} not filled, because you did not confirm $them. Nothing was added to $them, and the next preview offers $them again.")
            }
        }
        if (titleFillsLapsed)
            warn("Google asked the app to slow down and the plan was made again. It matched albums by title that you had not seen, so this account went on without adding to them. Preview again to review them.")
        totals.flagsFailed.let { n ->
            if (n > 0)
                plain("Google refused ${count(n, "archive or favourite change")}. The run went on; a new preview shows whether ${one(n, "it", "they")} still need doing.")
        }
        totals.albumsAdopted.let { n ->
            if (n > 0)
                plain("Google made ${count(n, "album")} although it answered with an error. Replicate kept ${one(n, "it", "them")} instead of creating another.")
        }
        if (totals.albumRemovalsUnsupported > 0)
            plain("${number(totals.albumRemovalsUnsupported)} items still to take out of albums by hand.")
    }
}
