package com.photosbackup

import com.photosbackup.data.*
import com.photosbackup.domain.*
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** The bridge as the controller sees it: scripted events, and the files a request would write. */
private class ScriptedReplicateBridge : ReplicateBridge {
    val requests = mutableListOf<JSONObject>()

    /** Removals each plan proposes, by the number of the plan. */
    var trash: (Int) -> List<String> = { emptyList() }
    var titleMatched: (Int) -> List<String> = { emptyList() }
    var copies = listOf("k1")
    /** Counts a plan claims that its file does not list, by the number of the plan. */
    var extraTrash: (Int) -> Int = { 0 }
    var extraCreates: (Int) -> Int = { 0 }
    /** What a snapshot writes, by the number of the read. */
    var written: (Int) -> String = { """{"items":{"k1":{"q":0},"k2":{"q":2048}}}""" }
    private var reads = 0
    var archive = 0
    var snapshot: (((String) -> Unit) -> Int)? = null
    var apply: ((JSONObject, (String) -> Unit) -> Int)? = null
    private var plans = 0

    override fun run(request: String, cancellation: AtomicBoolean, onEvent: (String) -> Unit): Int {
        val body = JSONObject(request)
        requests += body
        return when (body.getString("command")) {
            "snapshot" -> snapshot?.invoke(onEvent) ?: read(body, onEvent)
            "replicate-plan" -> plan(body, onEvent)
            else -> apply?.invoke(body, onEvent) ?: applied(onEvent)
        }
    }

    fun commands() = requests.map { it.getString("command") }

    fun applies() = requests.filter { it.getString("command") == "replicate-apply" }

    private fun read(body: JSONObject, onEvent: (String) -> Unit): Int {
        File(body.getString("out")).writeText(written(++reads))
        onEvent("""{"type":"snapshot","items":2,"complete":true}""")
        return 0
    }

    private fun plan(body: JSONObject, onEvent: (String) -> Unit): Int {
        val number = ++plans
        val removals = trash(number)
        val titles = titleMatched(number)
        val albums = JSONArray()
        titles.forEach {
            albums.put(
                JSONObject().put("title", "Album $it").put("target", it).put("matched", "title").put("add", JSONArray().put("k1"))
            )
        }
        File(body.getString("out")).writeText(
            JSONObject()
                .put("copy", JSONArray(copies.map { JSONObject().put("dedup", it).put("size", 10) }))
                .put("albums", albums)
                .put("removals", JSONObject().put("trash", JSONArray(removals.map { JSONObject().put("dedup", it).put("name", "$it.jpg") })))
                .toString()
        )
        onEvent(
            JSONObject()
                .put("type", "plan")
                .put(
                    "summary",
                    JSONObject()
                        .put("copy", copies.size)
                        .put("trash", removals.size + extraTrash(number))
                        .put("albums_create", extraCreates(number))
                        .put("archive", archive)
                        .put("albums_fill", titles.size)
                        .put("title_fills", titles.size),
                )
                .toString()
        )
        return 0
    }

    fun applied(onEvent: (String) -> Unit, copied: List<String> = copies): Int {
        copied.forEach { onEvent("""{"type":"replicate_item","dedup":"$it","status":"uploaded"}""") }
        onEvent("""{"type":"replicate_done","copied":${copied.size}}""")
        return 0
    }

    fun limited(onEvent: (String) -> Unit): Int {
        onEvent("""{"type":"fatal","kind":"rate_limit","message":"429"}""")
        return 6
    }
}

class ReplicateControllerTest {
    @get:Rule val folder = TemporaryFolder()

    private val memory = MemoryFiles()
    private val key = softwareKey()
    private val store by lazy { Store(memory::get, { key }, memory::names) }
    private val files by lazy { ReplicateStore(folder.newFolder("no-backup"), folder.newFolder("cache")) }
    private val bridge = ScriptedReplicateBridge()
    private var now = 0L
    private val slept = mutableListOf<Long>()
    private var free: Long? = null
    private var onPause: () -> Unit = {}
    private val controller by lazy {
        ReplicateController(
            store, files, bridge,
            metered = { false },
            freeSpace = { free },
            clock = { now },
            pause = { slept += it; now += it; onPause() },
        )
    }

    private val ref = "ref@example.com"
    private val dst = "dst@example.com"

    private fun signIn(vararg extra: String) {
        store.connect(auth(ref, "reference-secret"))
        (listOf(dst) + extra).forEach {
            store.connect(auth(it, "target-secret"))
            store.include(it, true)
        }
    }

    private fun preview() = controller.run(requireNotNull(controller.beginPreview()) { controller.screen.value.notice ?: "" })

    private fun replicate() = controller.run(requireNotNull(controller.beginApply()) { controller.screen.value.notice ?: "" })

    private val screen
        get() = controller.screen.value

    @Test
    fun aPreviewReadsTheReferenceFirstThenPlansWithoutACredential() {
        signIn()
        preview()

        assertEquals(listOf("snapshot", "snapshot", "replicate-plan"), bridge.commands())
        assertEquals(auth(ref, "reference-secret"), bridge.requests[0].getString("auth_data"))
        assertEquals(auth(dst, "target-secret"), bridge.requests[1].getString("auth_data"))
        assertFalse(bridge.requests[2].has("auth_data"))
        assertEquals(ReplicatePhase.PLANNED, screen.run.phase)
        assertEquals(1, screen.plans.getValue(dst).summary.copy)
        assertFalse("the accounts are free again while the plan is read", store.state.value.replicating)
        assertTrue("the apply needs them", files.plan(dst).exists() && files.snapshot(ref).exists())
    }

    @Test
    fun nothingAppliesWithoutAPreview() {
        signIn()
        assertNull(controller.beginApply())
        assertTrue(bridge.requests.isEmpty())
        assertFalse(store.state.value.replicating)
    }

    @Test
    fun confirmationsReachTheApplyAndOnlyWhereGiven() {
        signIn("third@example.com")
        bridge.trash = { listOf("gone") }
        bridge.titleMatched = { listOf("album") }
        preview()
        controller.confirmRemovals(dst)
        controller.confirmTitleFills("third@example.com")

        replicate()

        val (first, second) = bridge.applies()
        assertTrue(first.getBoolean("confirm_removals"))
        assertFalse(first.getBoolean("allow_title_fills"))
        assertFalse(second.getBoolean("confirm_removals"))
        assertTrue(second.getBoolean("allow_title_fills"))
        assertEquals(auth(ref, "reference-secret"), first.getString("source_auth_data"))
        assertEquals(8, first.getInt("threads"))
    }

    @Test
    fun aRunEndsByReadingEachTargetAgainAndKeepsOnlyTheLedger() {
        signIn()
        bridge.apply = { body, emit ->
            File(body.getString("ledger")).writeText("{}")
            bridge.applied(emit, listOf("k1", "k2"))
        }
        preview()
        replicate()

        assertEquals(
            listOf("snapshot", "snapshot", "replicate-plan", "replicate-apply", "snapshot", "replicate-plan"),
            bridge.commands(),
        )
        assertEquals(ReplicatePhase.FINISHED, screen.run.phase)
        val result = screen.results.getValue(dst)
        assertEquals(2, result.totals.copied)
        assertEquals(1, result.left?.copy)
        assertEquals(ReplicateCharge(found = 2, items = 1, bytes = 2048, copied = 2), result.charge)
        assertFalse(result.countsAreLowerBound)
        assertEquals(listOf(files.ledger(ref, dst).name), files.directory.list()!!.toList())
        assertFalse(store.state.value.replicating)
    }

    @Test
    fun aRemovalListThatCannotBeReadWholeIsNeverConfirmed() {
        signIn()
        bridge.trash = { listOf("gone") }
        bridge.extraTrash = { 1 }
        preview()
        assertTrue(screen.plans.getValue(dst).removalsUnlisted)

        controller.confirmRemovals(dst)
        replicate()

        assertFalse(bridge.applies().single().getBoolean("confirm_removals"))
    }

    @Test
    fun aRateLimitHoldsThenReadsPlansAndCarriesOnMoreGently() {
        signIn()
        var tries = 0
        bridge.apply = { _, emit ->
            if (++tries == 1) {
                emit("""{"type":"replicate_item","dedup":"k0","status":"uploaded"}""")
                bridge.limited(emit)
            } else bridge.applied(emit)
        }
        preview()
        replicate()

        assertEquals(60_000, slept.sum())
        assertTrue("Stop is heard during a hold", slept.all { it <= 1_000 })
        assertEquals(listOf(8, 4), bridge.applies().map { it.getInt("threads") })
        assertEquals("replicate-plan", bridge.requests[bridge.requests.indexOf(bridge.applies()[1]) - 1].getString("command"))
        val result = screen.results.getValue(dst)
        assertEquals("the first try's copies are kept", 2, result.totals.copied)
        assertTrue(result.countsAreLowerBound)
    }

    @Test
    fun aTargetHasNoResultWhileItIsHeldButKeepsItsCountsIfStopped() {
        signIn()
        bridge.apply = { _, emit ->
            emit("""{"type":"replicate_item","dedup":"k0","status":"uploaded"}""")
            bridge.limited(emit)
        }
        val shownWhileHeld = mutableListOf<Boolean>()
        onPause = {
            shownWhileHeld += dst in screen.results
            controller.stop()
        }
        preview()
        replicate()

        assertEquals(listOf(false), shownWhileHeld)
        assertEquals(1, screen.results.getValue(dst).totals.copied)
        assertTrue(screen.results.getValue(dst).countsAreLowerBound)
    }

    @Test
    fun aStoppedApplyDoesNotStateTheCountsItNeverHeard() {
        signIn()
        bridge.trash = { listOf("gone") }
        bridge.archive = 1
        bridge.apply = { _, emit ->
            emit("""{"type":"stopped"}""")
            5
        }
        preview()
        controller.confirmRemovals(dst)
        replicate()

        val result = screen.results.getValue(dst)
        assertTrue(result.trashUnknown)
        assertTrue(result.flagsUnknown)
    }

    @Test
    fun aStoppedApplyThatCouldNotHaveTrashedSaysNothingOfTheTrash() {
        signIn()
        bridge.trash = { listOf("gone") }
        bridge.apply = { _, _ -> 5 }
        preview()
        replicate()

        val result = screen.results.getValue(dst)
        assertFalse("removals were not confirmed", result.trashUnknown)
        assertFalse("the plan changes no flag", result.flagsUnknown)
    }

    @Test
    fun aRefusedApplyChangedNothingSoItsCountsAreKnown() {
        signIn()
        bridge.trash = { listOf("gone") }
        bridge.archive = 1
        bridge.apply = { _, emit ->
            emit("""{"type":"fatal","kind":"request","message":"taken_at differs"}""")
            4
        }
        preview()
        controller.confirmRemovals(dst)
        replicate()

        val result = screen.results.getValue(dst)
        assertFalse(result.trashUnknown)
        assertFalse(result.flagsUnknown)
    }

    @Test
    fun aHeldTryThatMayHaveTrashedStaysUnknownAfterTheNextSucceeds() {
        signIn()
        var tries = 0
        bridge.trash = { plan -> if (plan == 1) listOf("seen") else listOf("unseen") }
        bridge.apply = { _, emit -> if (++tries == 1) bridge.limited(emit) else bridge.applied(emit) }
        preview()
        controller.confirmRemovals(dst)
        replicate()

        val result = screen.results.getValue(dst)
        assertFalse(result.removalsConfirmed)
        assertTrue("the first try may have trashed a batch before the 429", result.trashUnknown)
    }

    /** A rate-limited first try, then whatever the second plan allows. */
    private fun replanOnce() {
        var tries = 0
        bridge.apply = { _, emit -> if (++tries == 1) bridge.limited(emit) else bridge.applied(emit) }
    }

    @Test
    fun aNewRemovalListThatCannotBeReadWholeLosesTheConfirmation() {
        signIn()
        // Nothing unseen in what can be read; the plan only claims more than it lists.
        bridge.trash = { listOf("seen") }
        bridge.extraTrash = { plan -> if (plan == 1) 0 else 1 }
        replanOnce()
        preview()
        controller.confirmRemovals(dst)
        replicate()

        assertFalse(bridge.applies()[1].getBoolean("confirm_removals"))
        assertTrue(screen.results.getValue(dst).confirmationLapsed)
    }

    @Test
    fun aNewTitleListThatCannotBeReadWholeLosesTheConfirmation() {
        signIn()
        bridge.titleMatched = { listOf("seen") }
        bridge.extraCreates = { plan -> if (plan == 1) 0 else 1 }
        replanOnce()
        preview()
        controller.confirmTitleFills(dst)
        replicate()

        assertFalse(bridge.applies()[1].getBoolean("allow_title_fills"))
        assertTrue(screen.results.getValue(dst).titleFillsLapsed)
    }

    @Test
    fun titleFillsThatCannotBeListedAreNeverConfirmed() {
        signIn()
        bridge.titleMatched = { listOf("album") }
        bridge.extraCreates = { 1 }
        preview()
        assertTrue(screen.plans.getValue(dst).albumsUnlisted)

        controller.confirmTitleFills(dst)
        assertFalse(screen.run.confirmsTitleFills(dst))
        replicate()

        assertFalse(bridge.applies().single().getBoolean("allow_title_fills"))
    }

    @Test
    fun aChargeThatCannotBeReadIsNotReportedAsZero() {
        signIn()
        // The third read is the one that checks the target after the apply.
        val whole = bridge.written
        bridge.written = { read -> if (read == 3) "{" else whole(read) }
        preview()
        replicate()

        assertEquals(ReplicatePhase.FINISHED, screen.run.phase)
        assertNull(screen.results.getValue(dst).charge)
    }

    @Test
    fun anAccountChangeDropsThePlanOnScreen() {
        signIn()
        preview()
        store.connect(auth("third@example.com", "another-secret"))

        controller.dropStale()

        assertTrue(screen.plans.isEmpty())
        assertEquals(ReplicatePhase.IDLE, screen.run.phase)
        assertEquals(ReplicateController.ACCOUNTS_CHANGED_NOTICE, screen.notice)
        assertFalse(files.plan(dst).exists() || files.snapshot(ref).exists())
    }

    @Test
    fun workThatCouldNotBeScheduledGivesTheAccountsBack() {
        signIn()
        val token = controller.beginPreview()!!

        controller.abandon(token)

        assertFalse(store.state.value.replicating || store.state.value.working)
        assertEquals("Replicate could not be scheduled. Please try again.", screen.notice)
        assertEquals(ReplicatePhase.FAILED, screen.run.phase)
        assertFalse("nothing is left to run", controller.run(token))
        assertNotNull(controller.beginPreview())
    }

    @Test
    fun aChoiceThatCannotBeSavedIsSaidAndChangesNothing() {
        signIn()
        preview()
        // A full disk: the queue file refuses the write.
        memory.failing += "queue.json"

        controller.chooseReference(dst)

        assertEquals(ReplicateController.CHOICE_NOT_SAVED_NOTICE, screen.notice)
        assertEquals("the plan was not made for another reference", ReplicatePhase.PLANNED, screen.run.phase)
        assertEquals("", store.state.value.replicateReference)

        controller.setTarget(dst, false)

        assertEquals(ReplicateController.CHOICE_NOT_SAVED_NOTICE, screen.notice)
        assertTrue(store.state.value.replicateOff.isEmpty())
    }

    /** One that wrote to Google, which is what makes a reviewed plan stale. */
    private fun runABackup() {
        assertTrue(store.beginWork())
        store.remoteWrite()
        store.working(false)
    }

    @Test
    fun aPlanMadeBeforeABackupIsNotApplied() {
        signIn()
        preview()
        // The backup may have made an album the plan would make a second time.
        runABackup()

        assertNull(controller.beginApply())

        assertTrue(bridge.applies().isEmpty())
        assertEquals(ReplicateController.BACKUP_RAN_NOTICE, screen.notice)
        assertTrue(screen.plans.isEmpty())
        assertFalse(files.plan(dst).exists())
        assertFalse(store.state.value.replicating)
    }

    @Test
    fun aBackupDropsThePlanOnScreenAndSaysWhy() {
        signIn()
        preview()
        controller.dropStale()
        assertEquals("nothing changed yet", ReplicatePhase.PLANNED, screen.run.phase)

        runABackup()
        controller.dropStale()

        assertTrue(screen.plans.isEmpty())
        assertEquals(ReplicateController.BACKUP_RAN_NOTICE, screen.notice)
    }

    @Test
    fun aNewPlanThatListsUnseenRemovalsLosesTheConfirmation() {
        signIn()
        var tries = 0
        bridge.trash = { plan -> if (plan == 1) listOf("seen") else listOf("seen", "unseen") }
        bridge.titleMatched = { plan -> if (plan == 1) listOf("a") else listOf("a", "b") }
        bridge.apply = { _, emit -> if (++tries == 1) bridge.limited(emit) else bridge.applied(emit) }
        preview()
        controller.confirmRemovals(dst)
        controller.confirmTitleFills(dst)
        replicate()

        val retry = bridge.applies()[1]
        assertFalse(retry.getBoolean("confirm_removals"))
        assertFalse(retry.getBoolean("allow_title_fills"))
        val result = screen.results.getValue(dst)
        assertTrue(result.confirmationLapsed)
        assertTrue(result.titleFillsLapsed)
    }

    @Test
    fun aRateLimitThatNeverLiftsEndsTheRun() {
        signIn()
        bridge.apply = { _, emit -> bridge.limited(emit) }
        preview()
        replicate()

        assertEquals(4, bridge.applies().size)
        assertEquals((60 + 120 + 240) * 1_000L, slept.sum())
        assertEquals(ReplicatePhase.FAILED, screen.run.phase)
        assertEquals(ReplicateController.RATE_LIMITED_NOTICE, screen.notice)
    }

    @Test
    fun aRateLimitedReadIsHeldAndAskedAgain() {
        signIn()
        var reads = 0
        bridge.snapshot = { emit ->
            if (++reads == 1) bridge.limited(emit)
            else {
                emit("""{"type":"snapshot","complete":true}""")
                0
            }
        }
        preview()

        assertEquals(60_000, slept.sum())
        assertEquals(ReplicatePhase.PLANNED, screen.run.phase)
    }

    @Test
    fun anApplyThatEndsWithoutItsResultIsNotASuccess() {
        signIn()
        bridge.apply = { _, _ -> 0 }
        preview()
        replicate()

        assertEquals(ReplicatePhase.FAILED, screen.run.phase)
        assertTrue(screen.notice!!, screen.notice!!.startsWith("The uploader ended without a result"))
        assertFalse(files.plan(dst).exists())
    }

    @Test
    fun aRefusedPlanSaysNothingWasChanged() {
        signIn()
        bridge.apply = { _, emit ->
            emit("""{"type":"fatal","kind":"request","message":"taken_at differs"}""")
            4
        }
        preview()
        replicate()

        assertEquals(
            "This plan no longer matches the accounts it was made for, so nothing was changed. Preview again.",
            screen.notice,
        )
    }

    @Test
    fun noErrorTextFromBelowReachesTheScreen() {
        signIn()
        bridge.snapshot = { _ -> error("auth_data=reference-secret") }
        preview()

        assertEquals("The uploader failed.", screen.notice)
        assertFalse(screen.toString().contains("secret"))
    }

    @Test
    fun theScreenNeverHoldsACredential() {
        signIn()
        preview()
        assertFalse(screen.toString().contains("secret"))
    }

    @Test
    fun stopEndsTheRunAndFreesTheAccounts() {
        signIn()
        bridge.snapshot = { _ ->
            controller.stop()
            assertTrue("the request in flight still has them", store.state.value.replicating)
            5
        }
        preview()

        assertEquals(1, bridge.requests.size)
        assertEquals(ReplicatePhase.FAILED, screen.run.phase)
        assertEquals("Stopped. Preview again to continue where it left off.", screen.notice)
        assertFalse(store.state.value.replicating)
    }

    @Test
    fun stopDuringAHoldDoesNotWaitItOut() {
        signIn()
        bridge.apply = { _, emit -> bridge.limited(emit) }
        onPause = { controller.stop() }
        preview()
        replicate()

        assertEquals(1_000, slept.sum())
        assertEquals("Stopped. Preview again to continue where it left off.", screen.notice)
    }

    @Test
    fun stopBeforeTheWorkerStartsCallsItOff() {
        signIn()
        val token = controller.beginPreview()!!
        controller.stop()

        assertFalse(store.state.value.replicating)
        assertFalse(controller.run(token))
        assertTrue(bridge.requests.isEmpty())
    }

    @Test
    fun anOlderWorkerBeingCancelledLeavesTheCurrentRunAlone() {
        signIn()
        val token = controller.beginPreview()!!
        controller.stop("an-earlier-job")
        assertTrue(controller.run(token))
        assertEquals(ReplicatePhase.PLANNED, screen.run.phase)
    }

    @Test
    fun theNotificationNamesNoAccountAlbumOrFile() {
        signIn()
        val lines = mutableListOf<String>()
        bridge.titleMatched = { listOf("secret-album") }
        bridge.apply = { _, emit ->
            emit("""{"type":"replicate_progress","phase":"copy","done":1,"total":3}""")
            lines += screen.notificationText()
            bridge.applied(emit)
        }
        bridge.snapshot = { emit ->
            emit("""{"type":"snapshot_progress","pages":1,"items":5}""")
            lines += screen.notificationText()
            emit("""{"type":"snapshot","complete":true}""")
            0
        }
        preview()
        controller.confirmTitleFills(dst)
        replicate()

        assertEquals("Reading account 1 of 2 · 5 items", lines.first())
        assertTrue("Copying photos · 1 of 3" in lines)
        assertTrue(lines.none { "@" in it || "secret" in it || "jpg" in it })
    }

    @Test
    fun aJobRunsOnceAndAnUnknownOneNotAtAll() {
        signIn()
        val token = controller.beginPreview()!!
        assertFalse("as after process death", controller.run("another"))
        assertTrue(controller.run(token))
        assertFalse(controller.run(token))
        assertEquals(1, bridge.commands().count { it == "replicate-plan" })
    }

    @Test
    fun aPlanIsNotAppliedToAccountsThatChangedSince() {
        signIn()
        preview()
        store.connect(auth(dst, "new-secret"))

        assertNull(controller.beginApply())
        assertEquals("Accounts changed since the preview. Preview again.", screen.notice)
        assertEquals(ReplicatePhase.IDLE, screen.run.phase)
        assertFalse(files.plan(dst).exists())
    }

    @Test
    fun anotherReferenceDropsThePlan() {
        signIn()
        preview()
        controller.chooseReference(dst)

        assertEquals(ReplicatePhase.IDLE, screen.run.phase)
        assertTrue(screen.plans.isEmpty())
        assertEquals(dst, store.state.value.replicateReference)
        assertFalse(files.snapshot(ref).exists())
    }

    @Test
    fun aBackupKeepsReplicateOut() {
        signIn()
        assertTrue(store.beginWork())

        assertNull(controller.beginPreview())
        assertEquals(ReplicateController.BUSY_NOTICE, screen.notice)
    }

    @Test
    fun aPreviewThatCannotStartGivesTheAccountsBack() {
        signIn()
        controller.setTarget(dst, false)

        assertNull(controller.beginPreview())
        assertEquals(ReplicateEligibility.Blocked.ALL_SWITCHED_OFF.text, screen.notice)
        assertFalse(store.state.value.working)
    }

    @Test
    fun aSwitchedOffTargetIsNeitherReadNorApplied() {
        signIn("third@example.com")
        controller.setTarget(dst, false)
        preview()
        replicate()

        assertTrue(bridge.requests.none { it.optString("auth_data") == auth(dst, "target-secret") })
        assertEquals(setOf("third@example.com"), screen.results.keys)
    }

    @Test
    fun aTargetSwitchedOffAfterThePreviewIsLeftAlone() {
        signIn("third@example.com")
        preview()
        controller.setTarget(dst, false)
        replicate()

        assertEquals(1, bridge.applies().size)
        assertEquals(auth("third@example.com", "target-secret"), bridge.applies().single().getString("auth_data"))
    }

    @Test
    fun noRoomForTheLargestFileStopsBeforeAnythingIsChanged() {
        signIn()
        preview()
        free = StagingWindow.FREE_SPACE_FLOOR

        replicate()

        assertTrue(bridge.applies().isEmpty())
        assertEquals(ReplicatePhase.FAILED, screen.run.phase)
        assertTrue(screen.notice!!, screen.notice!!.startsWith("Not enough free storage"))
    }
}
