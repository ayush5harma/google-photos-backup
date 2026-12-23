package com.photosbackup

import com.photosbackup.domain.*
import com.photosbackup.domain.AutomaticPolicy.Enqueue
import com.photosbackup.domain.AutomaticPolicy.Gate
import org.junit.Assert.*
import org.junit.Test

private const val HOUR = 3_600_000L
private const val NOW = 1_000 * HOUR

class AutomaticPolicyTest {
    private val on = AutomaticSettings(enabled = true)
    private val home = DeviceConditions(online = true, metered = false, charging = false, batteryLow = false)
    private val idle = AppActivity()

    private fun gate(
        settings: AutomaticSettings = on,
        activity: AppActivity = idle,
        conditions: DeviceConditions = home,
        interruptedAt: Long = 0,
    ) = AutomaticPolicy.gate(settings, activity, conditions, interruptedAt, NOW)

    @Test
    fun automaticBackupsAreOffUntilAskedForWithTheIPhonesDefaults() {
        val defaults = AutomaticSettings()
        assertFalse(defaults.enabled)
        assertTrue(defaults.wifiOnly)
        assertFalse(defaults.onlyWhileCharging)
        assertTrue(defaults.notWhenBatteryLow)
        assertEquals(Gate.Off, gate(settings = defaults))
        assertEquals(Gate.Open, gate())
    }

    @Test
    fun nothingStartsWhileAnythingElseIsBusy() {
        listOf(
                AppActivity(backingUp = true),
                AppActivity(working = true),
                AppActivity(signingIn = true),
                AppActivity(replicating = true),
                AppActivity(updating = true),
            )
            .forEach { assertEquals(it.toString(), Gate.Busy, gate(activity = it)) }
    }

    @Test
    fun oneReasonIsShownInTheIPhonesOrder() {
        val strict = on.copy(onlyWhileCharging = true)
        val worst = DeviceConditions(online = false, metered = true, charging = false, batteryLow = true)
        assertEquals(WaitReason.OFFLINE, AutomaticPolicy.blocking(strict, worst))
        assertEquals(WaitReason.METERED, AutomaticPolicy.blocking(strict, worst.copy(online = true)))
        assertEquals(
            WaitReason.BATTERY_LOW,
            AutomaticPolicy.blocking(strict, worst.copy(online = true, metered = false)),
        )
        assertEquals(WaitReason.ON_BATTERY, AutomaticPolicy.blocking(strict, home))
        assertNull(AutomaticPolicy.blocking(strict, home.copy(charging = true)))
        assertEquals(Gate.Waiting(WaitReason.ON_BATTERY), gate(settings = strict))
        assertEquals("Paused on a metered network", WaitReason.METERED.title)
    }

    @Test
    fun eachConditionCanBeSwitchedOff() {
        val any = on.copy(wifiOnly = false, notWhenBatteryLow = false)
        val poor = DeviceConditions(online = true, metered = true, charging = false, batteryLow = true)
        assertNull(AutomaticPolicy.blocking(any, poor))
        assertEquals(WaitReason.OFFLINE, AutomaticPolicy.blocking(any, poor.copy(online = false)))
        // As WorkManager's constraint: the charger does not lift it.
        assertEquals(
            WaitReason.BATTERY_LOW,
            AutomaticPolicy.blocking(on, home.copy(charging = true, batteryLow = true)),
        )
    }

    @Test
    fun theScheduleAsksOnlyForWhatTheSettingsSay() {
        assertEquals(ScheduleSpec(unmetered = true, charging = false, batteryNotLow = true), AutomaticPolicy.schedule(on))
        assertEquals(
            ScheduleSpec(unmetered = false, charging = true, batteryNotLow = false),
            AutomaticPolicy.schedule(on.copy(wifiOnly = false, onlyWhileCharging = true, notWhenBatteryLow = false)),
        )
    }

    @Test
    fun aRunAndroidCutOffIsNotStartedAgainAtOnce() {
        assertEquals(Gate.CutOffRecently, gate(interruptedAt = NOW - 60_000))
        assertEquals(Gate.Open, gate(interruptedAt = NOW - AutomaticPolicy.CUT_OFF_PAUSE_MILLIS))
        // A clock set back must not hold automatic backups until it catches up.
        assertEquals(Gate.Open, gate(interruptedAt = NOW + HOUR))
    }

    @Test
    fun failuresAndBusyRunsAreRetriedAFewTimesThenLeftToTheNextTrigger() {
        assertTrue(AutomaticPolicy.retryFailure(attempt = 0))
        assertTrue(AutomaticPolicy.retryFailure(attempt = 1))
        assertFalse(AutomaticPolicy.retryFailure(attempt = 2))
        assertTrue(AutomaticPolicy.retryBusy(attempt = 4))
        assertFalse(AutomaticPolicy.retryBusy(attempt = 5))
    }

    @Test
    fun aTriggerNeverMakesASecondWaitingRun() {
        fun enqueue(person: Boolean, running: Boolean, waiting: Boolean) =
            AutomaticPolicy.enqueue(person, running, waiting)
        assertEquals(Enqueue.NEW, enqueue(person = false, running = false, waiting = false))
        // New photos during a run: one more run after it, never one beside it.
        assertEquals(Enqueue.AFTER_RUNNING, enqueue(person = false, running = true, waiting = false))
        assertEquals(Enqueue.NOTHING, enqueue(person = false, running = true, waiting = true))
        // A backoff or a wait for conditions is not cut short by the periodic timer.
        assertEquals(Enqueue.NOTHING, enqueue(person = false, running = false, waiting = true))
        // A change the person made takes effect now.
        assertEquals(Enqueue.REPLACE, enqueue(person = true, running = false, waiting = true))
        assertEquals(Enqueue.REPLACE, enqueue(person = true, running = true, waiting = false))
        assertEquals(Enqueue.NEW, enqueue(person = true, running = false, waiting = false))
    }

    @Test
    fun aForegroundServiceIsAskedForOnlyWhereAndroidAllowsIt() {
        fun allowed(sdk: Int, exempt: Boolean, visible: Boolean, spentAt: Long = 0) =
            AutomaticPolicy.foregroundAllowed(sdk, exempt, visible, spentAt, NOW)
        assertTrue(allowed(sdk = 30, exempt = false, visible = false))
        assertFalse(allowed(sdk = 31, exempt = false, visible = false))
        assertTrue(allowed(sdk = 31, exempt = true, visible = false))
        assertTrue(allowed(sdk = 36, exempt = false, visible = true))
        // Android 15's six hours a day are gone until a day has passed or the app is opened.
        assertFalse(allowed(sdk = 35, exempt = true, visible = false, spentAt = NOW - HOUR))
        assertTrue(allowed(sdk = 35, exempt = true, visible = true, spentAt = NOW - HOUR))
        assertTrue(allowed(sdk = 35, exempt = true, visible = false, spentAt = NOW - 24 * HOUR))
    }

    @Test
    fun theProgressNotificationCountsAccountsInsteadOfNamingThem() {
        assertEquals("3 of 40 backed up", RunNotices.progress(account = 1, accounts = 1, done = 3, total = 40, speed = null))
        assertEquals(
            "Account 2 of 3 · 3 of 40 backed up · 3.4 MB/s",
            RunNotices.progress(account = 2, accounts = 3, done = 3, total = 40, speed = "3.4 MB/s"),
        )
    }

    @Test
    fun aRunWithNothingToReportIsSilent() {
        assertNull(RunNotices.result(RunReport(uploaded = 0, failed = 0, finished = true)))
    }

    @Test
    fun theResultIsWordedAsOnTheIPhone() {
        assertEquals(
            Notice("1 photo backed up", "Everything you selected is in Google Photos."),
            RunNotices.result(RunReport(uploaded = 1, failed = 0, finished = true)),
        )
        assertEquals(
            Notice("12 photos backed up", "The rest continues with the next backup."),
            RunNotices.result(RunReport(uploaded = 12, failed = 0, finished = false)),
        )
        assertEquals(
            Notice("12 photos backed up", "3 couldn't be backed up. Open Activity to try again."),
            RunNotices.result(RunReport(uploaded = 12, failed = 3, finished = false)),
        )
        assertEquals(
            Notice("1 item couldn't be backed up", "Open Activity to see why and try again."),
            RunNotices.result(RunReport(uploaded = 0, failed = 1, finished = false)),
        )
    }

    @Test
    fun theSameFailuresAreAnnouncedAtMostOnceAnHour() {
        assertTrue(RunNotices.mayRepeat(lastAt = 0, now = NOW))
        assertFalse(RunNotices.mayRepeat(lastAt = NOW - HOUR + 1, now = NOW))
        assertTrue(RunNotices.mayRepeat(lastAt = NOW - HOUR, now = NOW))
    }

    @Test
    fun heldPhotosAreDescribedAsOnTheMac() {
        assertEquals("1 photo waiting to be added to \u201CTrip\u201D", HeldAlbumText.title(1, "Trip"))
        assertEquals("26 photos waiting to be added to \u201CTrip\u201D", HeldAlbumText.title(26, "Trip"))
        assertEquals(
            "More than 25 photos would have gone at once into a Google album that already exists in b@example.com, " +
                "so none were sent. If the album is shared, everyone in it would see them.",
            HeldAlbumText.body("b@example.com"),
        )
    }

    @Test
    fun theScreenSaysWhenAnUpdateIsWhatHoldsRuns() {
        val on = AutomaticSettings(enabled = true)
        val home = DeviceConditions(online = true, metered = false, charging = false, batteryLow = false)

        assertNull(AutomaticPolicy.shown(on, home, updating = false))
        assertEquals(
            "Paused while an app update waits to be installed",
            AutomaticPolicy.shown(on, home.copy(metered = true), updating = true)?.title,
        )
        assertEquals(WaitReason.METERED, AutomaticPolicy.shown(on, home.copy(metered = true), updating = false))
    }
}
