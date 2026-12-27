package com.photosbackup

import com.photosbackup.data.QueueCodec
import com.photosbackup.data.Store
import com.photosbackup.data.UpdateWatch
import com.photosbackup.domain.UpdateCheck
import com.photosbackup.domain.UpdateSettings
import java.io.IOException
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

private const val HOUR = 60 * 60 * 1000L

class UpdateWatchTest {
    private val files = MemoryFiles()
    private val key = softwareKey()
    private fun open() = Store(files::get, { key }, files::names)
    private val store = open()

    private var clock = 1_800_000_000_000L
    private var asked = 0
    private var offline = false
    private val releases =
        """[{"tag_name":"v0.12.0","assets":[{"name":"Photos-Backup-0.12.0-Android.apk","browser_download_url":"https://github.com/ayush5harma/google-photos-backup/releases/download/v0.12.0/a.apk","digest":"sha256:${"a".repeat(64)}"}]}]"""

    private fun watch(running: String = "0.11.0") =
        UpdateWatch(
            fetch = {
                asked++
                if (offline) throw IOException("offline")
                releases
            },
            running = running,
            settings = store::updateSettings,
            save = store::recordUpdateCheck,
            now = { clock },
        )

    @Test
    fun openingTheAppAsksOnceADayAndTheTimeOutlivesTheProcess() {
        assertEquals("0.12.0", (watch().onOpen(starting = false) as UpdateCheck.Available).version)
        assertEquals(clock, open().state.value.updates.checkedAt)

        clock += 23 * HOUR
        assertNull(watch().onOpen(starting = false))
        assertEquals(1, asked)

        clock += 2 * HOUR
        assertNotNull(watch().onOpen(starting = false))
        assertEquals(2, asked)
    }

    @Test
    fun withTheSwitchOffNothingIsAsked() {
        store.update { it.copy(updates = it.updates.copy(automatic = false)) }
        assertNull(watch().onOpen(starting = false))
        assertNull(watch().onOpen(starting = true))
        assertEquals(0, asked)
    }

    @Test
    fun aFailedCheckShowsNothingAndWaitsAnHour() {
        offline = true
        assertNull(watch().onOpen(starting = false))
        offline = false
        clock += HOUR - 1
        assertNull(watch().onOpen(starting = false))
        assertEquals(1, asked)

        clock += 1
        assertNotNull(watch().onOpen(starting = false))
        assertEquals(0, store.state.value.updates.failedAt)
    }

    @Test
    fun aCheckThatCannotBeRecordedIsNotRepeatedAtOnce() {
        files.failing += "queue.json"
        val watch = watch()
        assertNotNull(watch.onOpen(starting = false))
        clock += HOUR - 1
        assertNull(watch.onOpen(starting = true))
        assertEquals(1, asked)

        clock += 1
        assertNotNull(watch.onOpen(starting = false))
        assertEquals(2, asked)
    }

    @Test
    fun aSaveThatFailsLeavesARunAndTheNoticeAlone() {
        store.update { it.copy(running = true, notice = "Uploading") }
        files.failing += "queue.json"

        watch().onOpen(starting = false)
        offline = true
        clock += 25 * HOUR
        watch().onOpen(starting = false)

        assertTrue(store.state.value.running)
        assertEquals("Uploading", store.state.value.notice)
    }

    @Test
    fun eachCheckSavesOnce() {
        var saves = 0
        files.whileWriting = { if (it == "queue.json") saves++ }

        watch().onOpen(starting = false)
        assertEquals(1, saves)

        offline = true
        clock += 25 * HOUR
        watch().onOpen(starting = false)
        assertEquals(2, saves)

        offline = false
        watch().ask()
        assertEquals(3, saves)
    }

    @Test
    fun openingTheAppNeverWritesOverAQueueThatCouldNotBeRead() {
        val unreadable = "not a queue".toByteArray()
        files.get("queue.json").write(unreadable)
        val damaged = open()
        val watch =
            UpdateWatch(
                fetch = { asked++; releases },
                running = "0.11.0",
                settings = damaged::updateSettings,
                save = damaged::recordUpdateCheck,
                now = { clock },
            )

        assertNull(watch.onOpen(starting = false))

        assertEquals(0, asked)
        assertArrayEquals(unreadable, files.get("queue.json").read())
    }

    @Test
    fun theButtonAlwaysAsksAndReportsItsFailure() {
        store.update { it.copy(updates = UpdateSettings(automatic = false, checkedAt = clock)) }
        assertEquals("0.12.0", (watch().ask() as UpdateCheck.Available).version)
        assertEquals(1, asked)
        // Only the automatic checks are timed.
        assertEquals(UpdateSettings(automatic = false, checkedAt = clock, found = "0.12.0"), store.state.value.updates)

        offline = true
        assertThrows(IOException::class.java) { watch().ask() }
    }

    @Test
    fun aStartAsksAgainWhileAnUpdateIsNeitherInstalledNorSkipped() {
        watch().onOpen(starting = true)
        clock += HOUR
        assertNull(watch().onOpen(starting = false))
        // The next process reads what was found from the queue.
        val next = open()
        assertEquals("0.12.0", next.state.value.updates.found)
        assertNotNull(watch().onOpen(starting = true))
        assertEquals(2, asked)

        // The update was installed.
        assertNull(watch("0.12.0").onOpen(starting = true))
        store.update { it.copy(updates = it.updates.copy(skipped = "0.12.0")) }
        assertNull(watch().onOpen(starting = true))
        assertEquals(2, asked)
    }

    @Test
    fun aCheckThatFindsNothingNewerForgetsWhatWasFound() {
        watch().ask()
        assertEquals("0.12.0", store.state.value.updates.found)
        watch("0.12.0").ask()
        assertEquals("", store.state.value.updates.found)
    }

    @Test
    fun anAnswerThatCannotBeRememberedIsStillShown() {
        files.failing += "queue.json"
        assertNotNull(watch().ask())
    }

    /** A sign-in on file, then a queue that cannot be read: what [action] does must keep the file. */
    private fun signInSurvives(action: (Store) -> Unit) {
        store.connect(auth("a@example.com"))
        val credential = store.state.value.accounts.single().credential
        files.get("queue.json").write("not a queue".toByteArray())

        runCatching { action(open()) }
        // The next start deletes every credential a queue it can read does not name.
        open()

        assertTrue(credential in files.names())
    }

    @Test
    fun skippingAVersionKeepsTheSignInsWhenTheQueueCannotBeRead() = signInSurvives { it.skipUpdate("0.12.0") }

    @Test
    fun theSwitchKeepsTheSignInsWhenTheQueueCannotBeRead() = signInSurvives { it.checkUpdatesAutomatically(false) }

    @Test
    fun skipAndTheSwitchAreSaved() {
        store.skipUpdate("0.12.0")
        store.checkUpdatesAutomatically(false)
        assertEquals(UpdateSettings(automatic = false, skipped = "0.12.0"), open().state.value.updates)
    }

    @Test
    fun theSwitchAndTheSkippedVersionAreKept() {
        assertEquals(UpdateSettings(), store.state.value.updates)
        store.update { it.copy(updates = UpdateSettings(false, 5, 6, "0.12.0", "0.13.0")) }
        assertEquals(UpdateSettings(false, 5, 6, "0.12.0", "0.13.0"), open().state.value.updates)
    }

    @Test
    fun aQueueFromBeforeChecksAutomatically() {
        val old = JSONObject(QueueCodec.encode(store.state.value))
        old.remove("updates")
        assertEquals(UpdateSettings(), QueueCodec.decode(old.toString()).updates)
    }
}
