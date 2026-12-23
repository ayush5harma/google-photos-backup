package com.photosbackup

import androidx.work.Constraints
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.WorkInfo
import com.photosbackup.data.*
import com.photosbackup.domain.AutomaticSettings
import com.photosbackup.domain.ScheduleSpec
import org.junit.Assert.*
import org.junit.Test

private class FakeWork : WorkPort {
    val asked = mutableListOf<String>()
    var run = emptyList<WorkInfo.State>()
    var constraints: Constraints? = null

    override fun states(name: String) = run

    override fun cancel(name: String) {
        asked += "cancel $name"
    }

    override fun armTimer() {
        asked += "timer"
    }

    override fun watchMedia(policy: ExistingWorkPolicy) {
        asked += "watch $policy"
    }

    override fun run(constraints: Constraints, policy: ExistingWorkPolicy) {
        this.constraints = constraints
        asked += "run $policy"
    }
}

class ScheduleTest {
    private val work = FakeWork()
    private var settings = AutomaticSettings()
    private val scheduler = Scheduler(work) { settings }

    @Test
    fun switchedOffNothingIsArmedOrAskedFor() {
        scheduler.sync()
        scheduler.trigger(fromPerson = true)

        assertEquals(listOf("cancel automatic-backup-timer", "cancel automatic-backup-media"), work.asked)
    }

    @Test
    fun switchedOnTheTimerAndTheLibraryWatchAreArmed() {
        settings = settings.copy(enabled = true)

        scheduler.sync()

        assertEquals(listOf("timer", "watch KEEP"), work.asked)
    }

    @Test
    fun aRunIsAskedForUnderThePersonsConditions() {
        settings = settings.copy(enabled = true)

        scheduler.trigger(fromPerson = false)

        assertEquals(listOf("run KEEP"), work.asked)
        assertEquals(NetworkType.UNMETERED, work.constraints!!.requiredNetworkType)
        assertFalse(work.constraints!!.requiresCharging())
        assertTrue(work.constraints!!.requiresBatteryNotLow())
    }

    @Test
    fun theConstraintsAreTheSpecs() {
        val any = runConstraints(ScheduleSpec(unmetered = false, charging = true, batteryNotLow = false))

        assertEquals(NetworkType.CONNECTED, any.requiredNetworkType)
        assertTrue(any.requiresCharging())
        assertFalse(any.requiresBatteryNotLow())
    }

    @Test
    fun cancelEndsTheManualAndTheAutomaticRun() {
        scheduler.cancelRuns()

        assertEquals(listOf("cancel backup", "cancel automatic-backup"), work.asked)
    }
}
