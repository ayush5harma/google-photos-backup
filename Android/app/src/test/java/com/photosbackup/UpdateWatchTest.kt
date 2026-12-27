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
            settings = { store.state.value.updates },
            save = store::recordUpdateCheck,
            answer = files.get("update-releases.json"),
            now = { clock },
        )

    @Test
    fun openingTheAppAsksOnceADayAndTheTimeOutlivesTheProcess() {
        assertEquals("0.12.0", (watch().onOpen() as UpdateCheck.Available).version)
        assertEquals(clock, open().state.value.updates.checkedAt)

        clock += 23 * HOUR
        assertNull(watch().onOpen())
        assertEquals(1, asked)

        clock += 2 * HOUR
        assertNotNull(watch().onOpen())
        assertEquals(2, asked)
    }

    @Test
    fun withTheSwitchOffNothingIsAsked() {
        store.update { it.copy(updates = it.updates.copy(automatic = false)) }
        assertNull(watch().onOpen())
        assertNull(watch().remembered())
        assertEquals(0, asked)
    }

    @Test
    fun aFailedCheckShowsNothingAndWaitsAnHour() {
        offline = true
        assertNull(watch().onOpen())
        offline = false
        clock += HOUR - 1
        assertNull(watch().onOpen())
        assertEquals(1, asked)

        clock += 1
        assertNotNull(watch().onOpen())
        assertEquals(0, store.state.value.updates.failedAt)
    }

    @Test
    fun aCheckThatCannotBeRecordedIsNotMade() {
        files.failing += "queue.json"
        assertNull(watch().onOpen())
        assertEquals(0, asked)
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
                settings = { damaged.state.value.updates },
                save = damaged::recordUpdateCheck,
                answer = files.get("update-releases.json"),
                now = { clock },
            )

        assertNull(watch.onOpen())

        assertEquals(0, asked)
        assertArrayEquals(unreadable, files.get("queue.json").read())
    }

    @Test
    fun theButtonAlwaysAsksAndReportsItsFailure() {
        store.update { it.copy(updates = UpdateSettings(automatic = false, checkedAt = clock)) }
        assertEquals("0.12.0", (watch().ask() as UpdateCheck.Available).version)
        assertEquals(1, asked)
        // Only the automatic checks are timed.
        assertEquals(UpdateSettings(automatic = false, checkedAt = clock), store.state.value.updates)

        offline = true
        assertThrows(IOException::class.java) { watch().ask() }
    }

    @Test
    fun theLastAnswerIsReadAgainWithoutAsking() {
        assertNull(watch().remembered())
        watch().ask()
        assertEquals("0.12.0", (watch().remembered() as UpdateCheck.Available).version)
        // The process that runs the update finds nothing newer in the same answer.
        assertEquals(UpdateCheck.UpToDate("0.12.0"), watch("0.12.0").remembered())
        assertEquals(1, asked)

        files.get("update-releases.json").write("not json".toByteArray())
        assertNull(watch().remembered())
    }

    @Test
    fun anAnswerThatCannotBeKeptIsStillShown() {
        files.failing += "update-releases.json"
        assertNotNull(watch().onOpen())
    }

    @Test
    fun theSwitchAndTheSkippedVersionAreKept() {
        assertEquals(UpdateSettings(), store.state.value.updates)
        store.update { it.copy(updates = UpdateSettings(false, 5, 6, "0.12.0")) }
        assertEquals(UpdateSettings(false, 5, 6, "0.12.0"), open().state.value.updates)
    }

    @Test
    fun aQueueFromBeforeChecksAutomatically() {
        val old = JSONObject(QueueCodec.encode(store.state.value))
        old.remove("updates")
        assertEquals(UpdateSettings(), QueueCodec.decode(old.toString()).updates)
    }
}
