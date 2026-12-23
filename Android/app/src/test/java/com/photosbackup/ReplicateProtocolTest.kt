package com.photosbackup

import com.photosbackup.domain.*
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ReplicateProtocolTest {
    @Test
    fun aSnapshotCarriesTheCredentialAndWhereToWrite() {
        val request = JSONObject(ReplicateRequest.snapshot("AUTH", "/x/snapshot.json"))
        assertEquals("snapshot", request.getString("command"))
        assertEquals("AUTH", request.getString("auth_data"))
        assertEquals("/x/snapshot.json", request.getString("out"))
        assertEquals(60, request.getInt("timeout"))
    }

    @Test
    fun aPlanNeedsNoCredential() {
        val request = JSONObject(ReplicateRequest.plan("/s", "/t", "/l", "/p"))
        assertEquals("replicate-plan", request.getString("command"))
        assertEquals(setOf("command", "source", "target", "ledger", "out"), request.keys().asSequence().toSet())
    }

    @Test
    fun anApplyCarriesBothCredentialsAndOnlyWhatWasConfirmed() {
        val request =
            JSONObject(
                ReplicateRequest.apply(
                    "TARGET", "REFERENCE", "/p", "/s", "/t", "/l", "/w",
                    threads = 4, confirmRemovals = false, allowTitleFills = false, maxTempBytes = 7,
                )
            )
        assertEquals("replicate-apply", request.getString("command"))
        assertEquals("TARGET", request.getString("auth_data"))
        assertEquals("REFERENCE", request.getString("source_auth_data"))
        assertEquals("/w", request.getString("work_dir"))
        assertEquals(4, request.getInt("threads"))
        assertFalse(request.getBoolean("confirm_removals"))
        assertFalse(request.getBoolean("allow_title_fills"))
        assertEquals(7L, request.getLong("max_temp_bytes"))
    }

    @Test
    fun theReadOfAnAccountIsDecodedAndMissingCountsAreZero() {
        val event =
            ReplicateEvent.decode(
                """{"type":"snapshot","v":1,"items":3,"albums":2,"locked":1,"shared_albums":4,"complete":true}"""
            ) as ReplicateEvent.Snapshot
        assertEquals(SnapshotReport(items = 3, albums = 2, locked = 1, sharedAlbums = 4, complete = true), event.report)
        val bare = ReplicateEvent.decode("""{"type":"snapshot"}""") as ReplicateEvent.Snapshot
        assertFalse("a read that does not say it is whole is not", bare.report.complete)
    }

    @Test
    fun aPlanEventCarriesItsSummaryHoldsAndAlarm() {
        val event =
            ReplicateEvent.decode(
                """{"type":"plan","summary":{"copy":2,"copy_bytes":5000000000,"albums_create":1,"albums_fill":1,
                "album_adds":3,"title_fills":1,"archive":1,"favourite":1,"trash":1,"album_removals":1,
                "albums_held_shared":1,"albums_held_untitled":1},"skipped":{"target_trashed":2,"locked":1},
                "held":{"removals":"source_incomplete","album_create":"a_later_reason"},"alarm":true}"""
            ) as ReplicateEvent.Plan
        assertEquals(2, event.summary.copy)
        assertEquals(5_000_000_000L, event.summary.copyBytes)
        assertEquals(1, event.summary.titleFills)
        assertEquals(2, event.skipped.targetTrashed)
        assertEquals(RemovalsHold.SOURCE_INCOMPLETE, event.held.removals)
        assertEquals("a reason from a newer bridge is still a hold", AlbumCreateHold.OTHER, event.held.albumCreate)
        assertTrue(event.alarm)
    }

    @Test
    fun aPlanWithNothingHeldSaysSo() {
        val event =
            ReplicateEvent.decode("""{"type":"plan","summary":{},"held":{"removals":null,"album_create":null}}""")
                as ReplicateEvent.Plan
        assertNull(event.held.removals)
        assertNull(event.held.albumCreate)
        assertTrue(event.summary.isEmpty)
    }

    @Test
    fun heldAlbumsAreNotWorkToDo() {
        assertTrue(PlanSummary(albumsHeldShared = 3, albumsHeldUntitled = 1).isEmpty)
        assertFalse(PlanSummary(albumRemovals = 1).isEmpty)
    }

    @Test
    fun theOtherEventsDecode() {
        assertEquals(
            ReplicateEvent.Progress("copy", 1, 2, 3, 4),
            ReplicateEvent.decode("""{"type":"replicate_progress","phase":"copy","done":1,"total":2,"bytes_down":3,"bytes_up":4}"""),
        )
        assertEquals(
            ReplicateEvent.Item("d", existing = true),
            ReplicateEvent.decode("""{"type":"replicate_item","dedup":"d","media_key":"k","status":"existing"}"""),
        )
        assertEquals(
            ReplicateEvent.ItemFailed("a.jpg", "the upload failed"),
            ReplicateEvent.decode("""{"type":"replicate_item_failed","dedup":"d","name":"a.jpg","message":"the upload failed"}"""),
        )
        assertEquals(
            ReplicateEvent.Album(created = false, added = 2, adopted = true),
            ReplicateEvent.decode("""{"type":"replicate_album","created":false,"added":2,"adopted":true}"""),
        )
        assertEquals(
            ReplicateEvent.AlbumFailed("Trip", "the call failed"),
            ReplicateEvent.decode("""{"type":"replicate_album_failed","title":"Trip","message":"the call failed"}"""),
        )
        assertEquals(
            ReplicateEvent.FlagFailed(3),
            ReplicateEvent.decode("""{"type":"replicate_flag_failed","dedup":null,"count":3}"""),
        )
        assertEquals(ReplicateEvent.Fatal("rate_limit"), ReplicateEvent.decode("""{"type":"fatal","kind":"rate_limit","message":"secret"}"""))
        assertEquals(ReplicateEvent.Stopped, ReplicateEvent.decode("""{"type":"stopped"}"""))
        assertEquals(ReplicateEvent.Other, ReplicateEvent.decode("""{"type":"something_new"}"""))
        assertNull(ReplicateEvent.decode("not json"))
    }

    @Test
    fun theTotalsOfTwoTriesAdd() {
        val done =
            ReplicateEvent.decode(
                """{"type":"replicate_done","copied":1,"existing":2,"failed":3,"albums_created":4,"albums_filled":5,
                "albums_failed":6,"albums_adopted":7,"album_adds":8,"archived":9,"unarchived":10,"favourited":11,
                "unfavourited":12,"trashed":13,"removals_unconfirmed":14,"removals_still_in_reference":15,
                "removals_unchecked":16,"album_removals_unsupported":17,"title_fills_unconfirmed":18,"flags_failed":19}"""
            ) as ReplicateEvent.Done
        val totals = done.totals
        assertEquals(1, totals.copied)
        assertEquals(15, totals.removalsStillInReference)
        assertEquals(19, totals.flagsFailed)
        assertEquals(
            ReplicateTotals(2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30, 32, 34, 36, 38),
            totals + totals,
        )
    }

    private val planFile =
        """{"v":1,"copy":[{"dedup":"a","size":10},{"dedup":"b","size":30}],
        "albums":[
          {"source":"1","title":"New","target":null,"add":["a","b"],"matched":"new","held":null},
          {"source":"2","title":"Paired","target":"t2","add":["a"],"matched":"ledger","held":null},
          {"source":"3","title":"By title","target":"t3","add":["a"],"matched":"title","held":null},
          {"source":"4","title":"Unknown match","target":"t4","add":["a"],"matched":"later","held":null},
          {"source":"5","title":"No match field","target":"t5","add":["a"]},
          {"source":"6","title":"Shared","target":"t6","add":[],"would_add":4,"matched":"title","held":"target_shared"},
          {"source":"7","title":"Untitled twin","target":null,"add":[],"would_add":2,"matched":"new","held":"target_untitled"},
          {"source":"8","title":"Held anew","target":"t8","add":[],"matched":"title","held":"a_later_reason"},
          {"source":"9","title":"Nothing to add","target":"t9","add":[],"matched":"ledger","held":null}
        ],
        "removals":{"trash":[{"dedup":"x","name":"IMG_1.HEIC"}],
          "album":[{"source":"2","target":"t2","title":"Paired","dedup":"y","name":"IMG_2.HEIC"}],"alarm":true}}"""

    @Test
    fun thePlanFileListsItsAlbumsAndRemovals() {
        val file = PlanFile.parse(planFile)
        assertEquals(30L, file.largestCopy)
        assertEquals(listOf(TrashEntry("x", "IMG_1.HEIC")), file.removals.trash)
        assertEquals(listOf(AlbumRemoval("Paired", "IMG_2.HEIC")), file.removals.album)
        assertTrue(file.removals.alarm)
        val albums = file.albums.associateBy { it.title }
        assertFalse("an entry that adds nothing and is not held is left out", "Nothing to add" in albums)
        assertTrue(albums.getValue("New").creates)
        assertEquals(2, albums.getValue("New").adds)
        assertEquals(AlbumMatch.LEDGER, albums.getValue("Paired").matched)
        assertEquals(AlbumMatch.TITLE, albums.getValue("By title").matched)
        assertEquals("an unknown match asks first", AlbumMatch.TITLE, albums.getValue("Unknown match").matched)
        assertEquals("a missing match asks first", AlbumMatch.TITLE, albums.getValue("No match field").matched)
        assertEquals(AlbumHold.TARGET_SHARED, albums.getValue("Shared").held)
        assertEquals(4, albums.getValue("Shared").wouldAdd)
        assertEquals(AlbumHold.TARGET_UNTITLED, albums.getValue("Untitled twin").held)
        assertEquals("never read as not held", AlbumHold.OTHER, albums.getValue("Held anew").held)
    }

    @Test
    fun aListWithAnEntryThatCannotBeReadIsNotShortenedSilently() {
        val file = PlanFile.parse("""{"removals":{"trash":[{"dedup":"x","name":"a"},{"name":"no key"}]},"albums":[1]}""")
        assertTrue(file.removals.trash.isEmpty())
        assertTrue(file.albums.isEmpty())
    }

    private fun planEvent(summary: PlanSummary) =
        ReplicateEvent.Plan(summary, PlanSkipped(), PlanHeld(), alarm = false)

    @Test
    fun aListThatDisagreesWithThePlansCountIsNeverConfirmable() {
        val file = PlanFile.parse(planFile)
        val counts =
            PlanSummary(
                trash = 1, titleFills = 3, albumsCreate = 1, albumsFill = 4,
                albumsHeldShared = 1, albumsHeldUntitled = 1,
            )
        val agreeing = TargetPlan.of(planEvent(counts), file)
        assertFalse(agreeing.removalsUnlisted)
        assertFalse(agreeing.albumsUnlisted)
        assertEquals(1, agreeing.removalCount)
        assertEquals(setOf("t3", "t4", "t5"), agreeing.titleMatchedIds)
        assertTrue("the file's alarm counts too", agreeing.alarm)

        val short = TargetPlan.of(planEvent(counts.copy(trash = 2, titleFills = 4)), file)
        assertTrue(short.removalsUnlisted)
        assertTrue(short.albumsUnlisted)
        assertEquals(0, short.removalCount)

        val uncreated = TargetPlan.of(planEvent(counts.copy(albumsCreate = 2)), file)
        assertTrue("an album to be made is missing from the list", uncreated.albumsUnlisted)
        assertFalse(uncreated.removalsUnlisted)

        val unread = TargetPlan.of(planEvent(PlanSummary()), null)
        assertTrue(unread.removalsUnlisted && unread.albumsUnlisted)
    }

    @Test
    fun oneUnreadableAlbumEntryIsSaidWhateverThePlanHolds() {
        // The entry that cannot be read empties the list, the held ones with it.
        val broken = PlanFile.parse("""{"albums":[{"add":["a"],"target":5,"matched":{}},7]}""")
        assertTrue(broken.albums.isEmpty())
        listOf(
                PlanSummary(albumsHeldShared = 1),
                PlanSummary(albumsHeldUntitled = 2),
                PlanSummary(albumsFill = 1),
            )
            .forEach { summary ->
                val plan = TargetPlan.of(planEvent(summary), broken)
                assertTrue("$summary", plan.albumsUnlisted && plan.titlesUnread)
            }

        val held = TargetPlan.of(planEvent(PlanSummary(albumsHeldShared = 1, albumsHeldUntitled = 2)), broken)
        assertEquals("the hold is still shown", 1, held.heldSharedCount)
        assertTrue(held.holdsUntitled)

        val nothing = TargetPlan.of(planEvent(PlanSummary()), PlanFile.parse("{}"))
        assertFalse(nothing.albumsUnlisted || nothing.titlesUnread || nothing.holdsUntitled)
    }

    @Test
    fun theChargeCountsOnlyCopiedItemsTheTargetHoldsNow() {
        val snapshot = """{"items":{"a":{"q":4096},"b":{"q":0},"c":{"q":10}}}"""
        assertEquals(
            ReplicateCharge(found = 2, items = 1, bytes = 4096, copied = 3),
            ReplicateCharge.of(snapshot, setOf("a", "b", "gone")),
        )
    }
}
