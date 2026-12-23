package com.photosbackup

import com.photosbackup.data.*
import java.io.File
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermissions
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class ReplicateStoreTest {
    @get:Rule val folder = TemporaryFolder()

    private val store by lazy { ReplicateStore(folder.newFolder("no-backup"), folder.newFolder("cache")) }
    private val reference = "ref@example.com"
    private val target = "dst@example.com"

    private fun mode(file: File) = PosixFilePermissions.toString(Files.getPosixFilePermissions(file.toPath()))

    private fun touch(vararg files: File) = files.forEach { it.writeText("{}") }

    @Test
    fun noFileIsNamedAfterAnAddress() {
        for (file in listOf(store.snapshot(reference), store.plan(target), store.ledger(reference, target))) {
            assertFalse(file.name, "example" in file.name || "@" in file.name)
        }
        assertNotEquals(store.ledger(reference, target).name, store.ledger(target, reference).name)
        assertNotEquals(store.snapshot(reference), store.snapshot(target))
    }

    @Test
    fun theFoldersAndFilesAreTheOwnersAlone() {
        store.prepare()
        touch(store.snapshot(reference))
        store.harden()
        assertEquals("rwx------", mode(store.directory))
        assertEquals("rwx------", mode(store.workDirectory))
        assertEquals("rw-------", mode(store.snapshot(reference)))
    }

    @Test
    fun aRunLeavesOnlyItsLedgers() {
        store.prepare()
        touch(store.snapshot(reference), store.plan(target), store.ledger(reference, target))
        File(store.workDirectory, "IMG_1.HEIC").writeText("bytes")

        store.finishRun()

        assertEquals(listOf(store.ledger(reference, target).name), store.directory.list()!!.toList())
        assertFalse(store.workDirectory.exists())
    }

    @Test
    fun removingAnAccountRemovesItsLedgersBothWays() {
        store.prepare()
        val other = "third@example.com"
        val kept = store.ledger(reference, other)
        touch(store.ledger(reference, target), store.ledger(target, reference), store.ledger(target, other), kept)

        store.removeLedgers(target, listOf(reference, other, target))

        assertEquals(listOf(kept.name), store.directory.list()!!.toList())
    }

    @Test
    fun finishingWithNothingThereIsNotAnError() {
        store.finishRun()
        store.removeLedgers(target, listOf(reference))
        assertFalse(store.directory.exists())
    }
}
