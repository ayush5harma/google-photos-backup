package com.photosbackup

import com.photosbackup.domain.*
import com.photosbackup.domain.ReplicateEligibility.Blocked
import com.photosbackup.domain.ReplicateEligibility.Reason
import org.junit.Assert.*
import org.junit.Test

class ReplicateRunTest {
    private fun account(id: String, included: Boolean = true) = ReplicateEligibility.Candidate(id, included)

    private fun evaluate(
        accounts: List<ReplicateEligibility.Candidate>,
        credentials: Set<String> = accounts.map { it.id }.toSet(),
        chosen: String = "",
        off: Set<String> = emptySet(),
    ) = ReplicateEligibility.evaluate(accounts, credentials, chosen, off)

    @Test
    fun oneAccountIsNotEnough() {
        assertEquals(Blocked.NEEDS_TWO_ACCOUNTS, evaluate(listOf(account("a"))).blocked)
    }

    @Test
    fun everyOtherIncludedAccountIsATargetOfTheFirstByDefault() {
        val result = evaluate(listOf(account("a"), account("b"), account("c")))
        assertEquals("a", result.reference)
        assertEquals(listOf("b", "c"), result.targets)
        assertNull(result.blocked)
    }

    @Test
    fun theChosenReferenceIsNeverItsOwnTargetAndAGoneChoiceFallsBack() {
        val accounts = listOf(account("a"), account("b"))
        assertEquals(listOf("a"), evaluate(accounts, chosen = "b").targets)
        assertEquals("a", evaluate(accounts, chosen = "removed").reference)
    }

    @Test
    fun anAccountLeftOutOfBackupsOrSignedOutIsNotFilled() {
        val result =
            evaluate(
                listOf(account("a"), account("new", included = false), account("gone")),
                credentials = setOf("a", "new"),
            )
        assertEquals(emptyList<String>(), result.targets)
        assertEquals(mapOf("new" to Reason.LEFT_OUT_OF_BACKUPS, "gone" to Reason.NO_SIGN_IN), result.excluded)
        assertEquals(Blocked.NO_TARGET, result.blocked)
    }

    @Test
    fun aSwitchedOffTargetStaysListedButIsNotTouched() {
        val result = evaluate(listOf(account("a"), account("b"), account("c")), off = setOf("b"))
        assertEquals(listOf("b", "c"), result.eligible)
        assertEquals(listOf("c"), result.targets)
        assertEquals(Blocked.ALL_SWITCHED_OFF, evaluate(listOf(account("a"), account("b")), off = setOf("b")).blocked)
    }

    @Test
    fun aReferenceWithoutASignInBlocksThePreview() {
        assertEquals(
            Blocked.REFERENCE_SIGNED_OUT,
            evaluate(listOf(account("a"), account("b")), credentials = setOf("b")).blocked,
        )
    }

    private fun planned(removals: Map<String, Int> = mapOf("b" to 2), titles: Map<String, Set<String>> = mapOf("b" to setOf("t1"))) =
        ReplicateRunState().beginReading()!!.planned(removals, titles)

    @Test
    fun aRunWalksItsPhasesAndNothingAppliesWithoutAPlan() {
        assertNull(ReplicateRunState().beginApplying())
        val applying = planned().beginApplying()!!
        assertEquals(ReplicatePhase.APPLYING, applying.phase)
        assertNull("a running run cannot be started again", applying.beginReading())
        assertEquals(ReplicatePhase.FINISHED, applying.beginVerifying().finish().phase)
    }

    @Test
    fun removalsAreConfirmedOnlyForTheTargetAndCountTheOwnerSaw() {
        val state = planned(mapOf("b" to 2, "c" to 0))
        assertFalse(state.confirmsRemovals("b"))
        assertTrue(state.confirmRemovals("b").confirmsRemovals("b"))
        assertFalse(state.confirmRemovals("b").confirmsRemovals("c"))
        assertFalse(state.confirmRemovals("c").confirmsRemovals("c"))
        assertFalse(state.confirmRemovals("b").withdrawRemovals("b").confirmsRemovals("b"))
        assertFalse("removals never confirm title fills", state.confirmRemovals("b").confirmsTitleFills("b"))
    }

    @Test
    fun aConfirmationIsNotTakenOutsideThePlannedScreen() {
        val applying = planned().beginApplying()!!
        assertFalse(applying.confirmRemovals("b").confirmsRemovals("b"))
        assertFalse(applying.confirmTitleFills("b").confirmsTitleFills("b"))
    }

    @Test
    fun aNewPreviewForgetsEveryConfirmation() {
        val confirmed = planned().confirmRemovals("b").confirmTitleFills("b")
        val again = confirmed.beginReading()!!.planned(mapOf("b" to 2), mapOf("b" to setOf("t1")))
        assertFalse(again.confirmsRemovals("b"))
        assertFalse(again.confirmsTitleFills("b"))
    }

    @Test
    fun titleFillsAreCoveredOnlyForAlbumsThatWereListed() {
        val state = planned(titles = mapOf("b" to setOf("t1", "t2"))).confirmTitleFills("b")
        assertTrue(state.confirmsTitleFills("b"))
        assertTrue(state.titleFillsStillCovered("b", setOf("t2"), listed = true))
        assertFalse(state.titleFillsStillCovered("b", setOf("t3"), listed = true))
        assertFalse("an unread list is unknown, not empty", state.titleFillsStillCovered("b", emptySet(), listed = false))
    }

    @Test
    fun aStoppedRunKeepsNoPlanToApply() {
        val failed = planned().beginApplying()!!.fail(stopped = true)
        assertEquals(ReplicatePhase.FAILED, failed.phase)
        assertNull(failed.beginApplying())
        assertNotNull(failed.beginReading())
    }

    @Test
    fun replicateRunsAsWideAsTheNetworkAllows() {
        assertEquals(8, ReplicateRules.threads(UploadParallelism.AUTOMATIC, metered = false))
        assertEquals(2, ReplicateRules.threads(UploadParallelism.AUTOMATIC, metered = true))
        assertEquals(3, ReplicateRules.threads(3, metered = false))
        assertEquals(2, ReplicateRules.threads(8, metered = true))
    }

    @Test
    fun downloadsStayInsideTheFreeSpace() {
        val floor = StagingWindow.FREE_SPACE_FLOOR
        assertEquals(ReplicateRules.MAX_TEMP_BYTES, ReplicateRules.tempBytes(null))
        assertEquals(ReplicateRules.MAX_TEMP_BYTES, ReplicateRules.tempBytes(floor + 10_000_000_000))
        assertEquals(500_000_000L, ReplicateRules.tempBytes(floor + 500_000_000))
        assertNull(ReplicateRules.tempBytes(floor + 1_000_000))
        assertNull(ReplicateRules.tempBytes(0))
    }

    @Test
    fun theLargestFileMustFitTheFreeSpace() {
        val floor = StagingWindow.FREE_SPACE_FLOOR
        assertTrue(ReplicateRules.fits(largest = 3_000_000_000, free = floor + 3_000_000_000))
        assertFalse(ReplicateRules.fits(largest = 3_000_000_001, free = floor + 3_000_000_000))
        assertTrue("unknown space is not a refusal", ReplicateRules.fits(largest = 3_000_000_000, free = null))
    }

    @Test
    fun theRateIsOverTheLastTenSeconds() {
        val meter = ReplicateRateMeter()
        meter.record(0, 0, 0)
        meter.record(500, 100, 500)
        assertNull("too short a span to mean anything", meter.rates())
        meter.record(2_000, 1_000, 2_000)
        assertEquals(1_000.0 to 500.0, meter.rates())
        meter.record(2_000, 1_000, 30_000)
        assertEquals("old readings drop out", 0.0 to 0.0, meter.rates())
        meter.reset()
        assertNull(meter.rates())
    }

    @Test
    fun aRateLimitHoldDoublesAsTheMacs() {
        assertEquals(listOf(60_000L, 120_000L, 240_000L), (1..3).map(ReplicateRules::holdMillis))
        assertEquals(600_000L, ReplicateRules.holdMillis(9))
    }
}
