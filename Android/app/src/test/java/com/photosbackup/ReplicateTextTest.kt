package com.photosbackup

import com.photosbackup.domain.*
import com.photosbackup.presentation.ReplicateText
import org.junit.Assert.*
import org.junit.Test

class ReplicateTextTest {
    @Test
    fun eachPlanWideHoldSaysItsOwnReason() {
        val texts = AlbumCreateHold.entries.map(ReplicateText::albumCreateHeld)
        assertEquals(3, texts.toSet().size)
        assertTrue(texts.all { it.startsWith("No albums will be created on this account in this run") })
        assertTrue(ReplicateText.REMOVALS_HELD.contains("nothing to confirm"))
    }

    @Test
    fun heldAlbumsAreCountedInTheSingularAndThePlural() {
        assertTrue(ReplicateText.heldUnknown(1).contains("1 album is held back"))
        assertTrue(ReplicateText.heldUnknown(2).contains("2 albums are held back"))
        assertTrue(ReplicateText.heldShared(1).startsWith("1 album is left alone"))
        assertTrue(ReplicateText.heldShared(2).contains("they are shared or hold other people's photos"))
    }

    @Test
    fun albumsHeldOnPurposeAreNotWorkLeftButAreSaid() {
        val reading = ReplicateText.leftReading(PlanSummary(albumsHeldUntitled = 2))
        assertTrue(reading.startsWith("Checked again: nothing is left to do."))
        assertTrue(reading.contains("2 albums were not created on purpose"))
        assertEquals("In line", ReplicateText.status(PlanSummary(albumsHeldUntitled = 2)))
    }

    @Test
    fun whatIsLeftIsListed() {
        val left = PlanSummary(copy = 1, albumsCreate = 1, albumsFill = 1, archive = 1, trash = 2, albumRemovals = 1)
        assertEquals(
            "Checked again: left to do, 1 photo to copy, 2 albums to create or fill, 1 archive or favourite change, " +
                "2 removals, 1 album removal to do by hand. Preview again to continue.",
            ReplicateText.leftReading(left),
        )
        assertEquals("Some work left", ReplicateText.status(left))
        assertEquals("Done", ReplicateText.status(null))
    }

    @Test
    fun copiesNotFoundAgainAreNeverStatedAsFree() {
        val size: (Long) -> String = { "$it B" }
        assertEquals(
            "None of the 3 copied items was found when the account was read again, so what they are charged is not known.",
            ReplicateText.storage(ReplicateCharge(copied = 3), size),
        )
        assertEquals(
            "2 of 3 copied items were found when the account was read again. " +
                "Those add nothing to this account's storage; the rest are not known.",
            ReplicateText.storage(ReplicateCharge(found = 2, copied = 3), size),
        )
        assertEquals(
            "2 of 3 copied items were found when the account was read again. " +
                "1 of those counts against this account's storage: 10 B. The rest are not known.",
            ReplicateText.storage(ReplicateCharge(found = 2, items = 1, bytes = 10, copied = 3), size),
        )
    }

    @Test
    fun theStorageLineIsNeverZeroWhenUnread() {
        val size: (Long) -> String = { "$it B" }
        assertEquals("Storage charged for the copies could not be read.", ReplicateText.storage(null, size))
        assertEquals(
            "Nothing the copies added counts against this account's storage.",
            ReplicateText.storage(ReplicateCharge(found = 2), size),
        )
        assertEquals(
            "1 copied item counts against this account's storage: 7 B.",
            ReplicateText.storage(ReplicateCharge(found = 2, items = 1, bytes = 7), size),
        )
    }

    @Test
    fun theResultExplainsEveryCountThatIsNotWorkDone() {
        val notes =
            ReplicateText.resultNotes(
                ReplicateTotals(
                    removalsUnconfirmed = 1,
                    removalsStillInReference = 2,
                    removalsUnchecked = 1,
                    titleFillsUnconfirmed = 1,
                    flagsFailed = 2,
                    albumsAdopted = 1,
                    albumRemovalsUnsupported = 3,
                ),
                confirmationLapsed = true,
                titleFillsLapsed = true,
                countsAreLowerBound = true,
            )
        assertEquals(10, notes.size)
        assertEquals(10, notes.map { it.text }.toSet().size)
        assertTrue(ReplicateText.resultNotes(ReplicateTotals(), false, false, false).isEmpty())
    }

    @Test
    fun aCountTheRunCannotVouchForIsNeverShownAlone() {
        assertEquals("0", ReplicateText.trashed(0, unknown = false))
        assertEquals("Unknown", ReplicateText.trashed(0, unknown = true))
        assertEquals("At least 3", ReplicateText.trashed(3, unknown = true))
        assertEquals("0, 2", ReplicateText.flagsChanged(0, 2, unknown = false))
        assertEquals("Unknown", ReplicateText.flagsChanged(0, 0, unknown = true))
        assertEquals("At least 1, 0", ReplicateText.flagsChanged(1, 0, unknown = true))
    }

    @Test
    fun theConfirmingButtonsSayHowManyAndWhere() {
        assertEquals("Move 1 item to the trash on a@x.com", ReplicateText.confirmRemovals(1, "a@x.com"))
        assertEquals("Move 12 items to the trash on a@x.com", ReplicateText.confirmRemovals(12, "a@x.com"))
        assertEquals("Add to this album on a@x.com", ReplicateText.confirmTitleFills(1, "a@x.com"))
        assertEquals("Add to these 3 albums on a@x.com", ReplicateText.confirmTitleFills(3, "a@x.com"))
    }

    @Test
    fun whatARunReadsCannotUseIsStated() {
        assertTrue(ReplicateText.readFacts(SnapshotReport(complete = true), isReference = false).isEmpty())
        val facts =
            ReplicateText.readFacts(
                SnapshotReport(untitled = 1, unhashed = 1, locked = 1, undecoded = 1, unreadable = 1),
                isReference = false,
            )
        assertEquals(6, facts.size)
        assertEquals("This account was not read completely.", facts.first())
    }
}
