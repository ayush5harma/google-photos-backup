package com.photosbackup

import com.photosbackup.data.*
import org.junit.Assert.*
import org.junit.Test

/** Replicate, a backup and account changes never overlap; and what Replicate remembers. */
class ReplicateLockTest {
    private val files = MemoryFiles()
    private val key = softwareKey()
    private val forgotten = mutableListOf<Pair<String, List<String>>>()

    private fun open() =
        Store(files::get, { key }, files::names, untitleReplicate = { id, others -> forgotten += id to others })

    private val first = "first@example.com"
    private val second = "second@example.com"

    private fun two(): Store {
        val store = open()
        store.connect(auth(first))
        store.connect(auth(second))
        store.update { s -> s.copy(items = listOf(MediaItem("a", "content://media/a", "a.jpg"))) }
        return store
    }

    @Test
    fun whileReplicatingNoBackupStartsAndNoAccountChanges() {
        val store = two()
        assertTrue(store.beginReplicate())
        assertTrue(store.state.value.replicating && store.state.value.working)
        assertNull(store.beginRun())
        assertFalse("a backup WorkManager kept from before waits", store.beginWork())
        assertFalse(store.beginConnection())
        assertFalse(store.beginReplicate())
        assertThrows(IllegalArgumentException::class.java) { store.include(second, true) }
        assertThrows(IllegalArgumentException::class.java) { store.remove(second) }
        assertThrows(IllegalArgumentException::class.java) { store.connect(auth("third@example.com")) }

        store.endReplicate()

        assertFalse(store.state.value.replicating || store.state.value.working)
        assertNotNull(store.beginRun())
    }

    @Test
    fun replicateDoesNotStartNextToABackupOrASignIn() {
        val store = two()
        assertNotNull(store.beginRun())
        assertFalse("a backup is waiting to run", store.beginReplicate())
        store.update { it.copy(running = false) }

        assertTrue(store.beginWork())
        assertFalse("its worker has not exited", store.beginReplicate())
        store.working(false)

        assertTrue(store.beginConnection())
        assertFalse(store.beginReplicate())
    }

    @Test
    fun endingWhatNeverBeganLeavesABackupsLockAlone() {
        val store = two()
        assertTrue(store.beginWork())
        store.endReplicate()
        assertTrue(store.state.value.working)
    }

    @Test
    fun theReferenceAndSwitchesOutliveTheProcess() {
        val store = two()
        store.replicateFrom(second)
        store.replicateTo(first, false)

        val state = open().state.value

        assertEquals(second, state.replicateReference)
        assertEquals(setOf(first), state.replicateOff)
        assertFalse("not persisted: a new process has no run", state.replicating)
    }

    @Test
    fun removingAnAccountForgetsWhatReplicateHeldAboutIt() {
        val store = two()
        store.replicateFrom(second)
        store.replicateTo(second, false)

        store.remove(second)

        assertEquals(listOf(second to listOf(first)), forgotten)
        assertEquals("", store.state.value.replicateReference)
        assertTrue(store.state.value.replicateOff.isEmpty())
    }
}
