package com.photosbackup

import com.photosbackup.data.*
import java.io.File
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermissions
import org.json.JSONObject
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

    private val written =
        """{"v":1,"written_at":"2026-12-23T00:00:00Z","source_account":"aa","target_account":"bb","library":["h1","h2"],
        "albums":{"s1":{"target":"t1","title":"Private Trip","members":["h1"]},"s2":{"target":"t2","title":"Other","members":[]}}}"""

    private fun assertUntitled(ledger: File) {
        val kept = JSONObject(ledger.readText())
        assertEquals(1, kept.getInt("v"))
        assertEquals("2026-12-23T00:00:00Z", kept.getString("written_at"))
        assertEquals("aa", kept.getString("source_account"))
        assertEquals("bb", kept.getString("target_account"))
        assertEquals("""["h1","h2"]""", kept.getJSONArray("library").toString())
        val albums = kept.getJSONObject("albums")
        for ((id, target) in listOf("s1" to "t1", "s2" to "t2")) {
            val album = albums.getJSONObject(id)
            assertFalse("no title is left", album.has("title"))
            assertEquals(target, album.getString("target"))
        }
        assertEquals("""["h1"]""", albums.getJSONObject("s1").getJSONArray("members").toString())
        assertFalse("Private Trip" in ledger.readText())
    }

    @Test
    fun removingAnAccountKeepsItsLedgersWithoutAlbumTitles() {
        store.prepare()
        val other = "third@example.com"
        val both = listOf(store.ledger(reference, target), store.ledger(target, reference), store.ledger(target, other))
        val unrelated = store.ledger(reference, other)
        (both + unrelated).forEach { it.writeText(written) }

        store.untitleLedgers(target, listOf(reference, other, target))

        both.forEach(::assertUntitled)
        both.forEach { assertEquals("rw-------", mode(it)) }
        assertEquals("another pair is not touched", written, unrelated.readText())
        assertEquals((both + unrelated).map { it.name }.toSet(), store.directory.list()!!.toSet())
    }

    @Test
    fun removingAnAccountDeletesItsListingsPlansAndHalfWrittenLedgers() {
        store.prepare()
        val ledger = store.ledger(reference, target)
        ledger.writeText(written)
        touch(store.snapshot(reference), store.plan(target))
        // What the bridge leaves when the process dies while it writes: titles and all.
        File(store.directory, "${ledger.name}.k3j9.tmp").writeText(written)

        store.untitleLedgers(target, listOf(reference))

        assertEquals(listOf(ledger.name), store.directory.list()!!.toList())
    }

    @Test
    fun aLedgerThatCannotBeReadIsDeleted() {
        store.prepare()
        val torn = store.ledger(reference, target)
        val odd = store.ledger(target, reference)
        torn.writeText("""{"albums":{"s1":{"title":"Private""")
        odd.writeText("""{"albums":[{"title":"Private Trip"}]}""")

        store.untitleLedgers(target, listOf(reference))

        assertFalse(torn.exists())
        assertFalse(odd.exists())
    }

    /** Something in the way of the file the rewrite goes through. */
    private fun blockRewrite(ledger: File) = File(ledger.path + ".untitled.tmp/in-the-way").apply { parentFile!!.mkdirs(); writeText("x") }

    @Test
    fun aLedgerThatCannotBeRewrittenIsDeleted() {
        store.prepare()
        val ledger = store.ledger(reference, target)
        ledger.writeText(written)
        blockRewrite(ledger)

        store.untitleLedgers(target, listOf(reference))

        assertFalse(ledger.exists())
    }

    @Test
    fun aLedgerThatCanBeNeitherRewrittenNorDeletedIsNotPassedOver() {
        store.prepare()
        val ledger = store.ledger(reference, target)
        ledger.writeText(written)
        assertTrue(store.directory.setWritable(false))
        try {
            assertThrows(IllegalStateException::class.java) { store.untitleLedgers(target, listOf(reference)) }
        } finally {
            store.directory.setWritable(true)
        }
    }

    @Test
    fun removingThroughTheAccountStoreLeavesNoTitle() {
        val memory = MemoryFiles()
        val key = softwareKey()
        val accounts = Store(memory::get, { key }, memory::names, untitleReplicate = store::untitleLedgers)
        accounts.connect(auth(reference))
        accounts.connect(auth(target))
        store.prepare()
        val ledger = store.ledger(reference, target)
        ledger.writeText(written)

        accounts.remove(target)

        assertUntitled(ledger)
    }

    @Test
    fun finishingWithNothingThereIsNotAnError() {
        store.finishRun()
        store.untitleLedgers(target, listOf(reference))
        assertFalse(store.directory.exists())
    }
}
