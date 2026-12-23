package com.photosbackup

import com.photosbackup.data.*
import javax.crypto.Cipher
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AccountStoreTest {
    private val files = MemoryFiles()
    private val key = softwareKey()

    /** A new one is what the next process start sees. */
    private fun open() = Store(files::get, { key }, files::names)

    private fun Store.queue(vararg ids: String) =
        update { s -> s.copy(items = ids.map { MediaItem(it, "content://media/$it", "$it.jpg") }) }

    private fun Store.confirm(account: String, vararg ids: String) =
        updateRecords(state.value.generation, account, ids.toSet()) {
            it.copy(status = "Backed up", key = "key-$account", progress = 1f)
        }

    private fun Store.auth(account: String) = auth(state.value.generation, account)

    private fun credentialFiles() = files.bytes.keys.filter { it.endsWith(".enc") }

    private val first = "first@example.com"
    private val second = "second@example.com"

    @Test
    fun aSecondAccountLeavesTheFirstAndTheQueueAlone() {
        val store = open()
        store.connect(auth("First@Example.com", "one"))
        store.queue("a", "b")
        store.confirm(first, "a")

        store.connect(auth(second, "two"))

        val state = open().state.value
        assertEquals(listOf(first, second), state.accounts.map { it.id })
        assertEquals("First@Example.com", state.accounts.first().email)
        assertEquals("key-$first", state.items[0].record(first).key)
        assertEquals("", state.items[0].record(second).key)
        assertEquals(auth("First@Example.com", "one"), open().auth(first))
        assertEquals(auth(second, "two"), open().auth(second))
    }

    @Test
    fun onlyTheFirstAccountStartsIncluded() {
        val store = open()
        store.connect(auth(first))
        store.connect(auth(second))
        assertEquals(listOf(true, false), store.state.value.accounts.map { it.included })

        store.include(second, true)
        store.include(first, false)
        assertEquals(listOf(second), open().state.value.included.map { it.id })
    }

    @Test
    fun signingInAgainKeepsRecordsAndChoiceAndReplacesTheCredential() {
        val store = open()
        store.connect(auth("some.one@gmail.com", "old"))
        store.queue("a")
        store.confirm("someone@gmail.com", "a")
        store.include("someone@gmail.com", false)

        store.connect(auth("Some.One@googlemail.com", "new"))

        val state = store.state.value
        assertEquals(listOf("someone@gmail.com"), state.accounts.map { it.id })
        assertEquals("some.one@gmail.com", state.accounts.single().email)
        assertFalse(state.accounts.single().included)
        assertEquals("key-someone@gmail.com", state.items.single().record("someone@gmail.com").key)
        assertEquals(auth("Some.One@googlemail.com", "new"), store.auth("someone@gmail.com"))
        assertEquals(1, credentialFiles().size)
    }

    @Test
    fun removingAnAccountClearsOnlyItsRecordsAndCredential() {
        val store = open()
        store.connect(auth(first))
        store.connect(auth(second))
        store.queue("a")
        store.confirm(first, "a")
        store.confirm(second, "a")

        store.remove(first)

        val state = open().state.value
        assertEquals(listOf(second), state.accounts.map { it.id })
        assertEquals(setOf(second), state.items.single().records.keys)
        assertEquals(1, credentialFiles().size)
        assertTrue(runCatching { store.auth(first) }.isFailure)
        assertEquals(auth(second), store.auth(second))
    }

    @Test
    fun accountsAreFixedWhileABackupRuns() {
        val store = open()
        store.connect(auth(first))
        store.update { it.copy(running = true) }
        assertTrue(runCatching { store.connect(auth(second)) }.isFailure)
        assertTrue(runCatching { store.remove(first) }.isFailure)
        assertTrue(runCatching { store.include(first, false) }.isFailure)
        assertEquals(listOf(first), store.state.value.accounts.map { it.id })
    }

    @Test
    fun aQueueThatCannotBeWrittenLeavesTheExistingAccountAsItWas() {
        val store = open()
        store.connect(auth(first, "one"))
        files.failing += "queue.json"

        assertTrue(runCatching { store.connect(auth(second)) }.isFailure)

        files.failing.clear()
        assertEquals(listOf(first), open().state.value.accounts.map { it.id })
        assertEquals(auth(first, "one"), open().auth(first))
        assertEquals(1, credentialFiles().size)
    }

    @Test
    fun aCredentialThatCannotBeWrittenAddsNoAccount() {
        val store = Store({ name ->
            object : DurableFile by files.get(name) {
                override fun write(bytes: ByteArray) {
                    check(!name.endsWith(".enc")) { "synthetic" }
                    files.get(name).write(bytes)
                }
            }
        }, { key }, files::names)
        assertTrue(runCatching { store.connect(auth(first)) }.isFailure)
        assertTrue(store.state.value.accounts.isEmpty())
    }

    @Test
    fun aRunFreezesWhatItCoversHoweverLongTheQueue() {
        val store = open()
        store.connect(auth(first))
        // WorkManager's input holds 10 KB, under 300 picked items' ids: the queue holds them.
        store.queue(*Array(2_000) { "picked-item-$it" })

        val run = store.beginRun()!!

        assertEquals(2_000, run.selection.size)
        assertTrue(run.running)
        assertEquals(run.selection, open().state.value.selection)
        assertNull("one run at a time", store.beginRun())
    }

    @Test
    fun aRunNeedsAnIncludedAccountAndSomethingPending() {
        val store = open()
        assertNull(store.beginRun())
        store.connect(auth(first))
        assertNull(store.beginRun())
        store.queue("a")
        store.include(first, false)
        assertNull(store.beginRun())
        assertEquals("No account is included in backups. Turn one on in Settings.", store.state.value.notice)
    }

    @Test
    fun accountsStayFixedUntilTheWorkerHasExited() {
        val store = open()
        store.connect(auth(first))
        store.queue("a")
        // Cancel clears "running" at once, while the worker is still inside a request.
        store.working(true)
        assertFalse(store.beginConnection())
        assertTrue(runCatching { store.connect(auth(second)) }.isFailure)
        assertTrue(runCatching { store.remove(first) }.isFailure)
        assertTrue(runCatching { store.include(first, false) }.isFailure)
        assertNull(store.beginRun())

        store.working(false)
        assertTrue(store.beginConnection())
    }

    @Test
    fun credentialFilesNothingNamesAreDeletedAtTheNextStart() {
        val store = open()
        store.connect(auth(first))
        val kept = store.state.value.accounts.single().credential
        // What a process killed mid sign-in leaves behind.
        files.bytes["account-orphan.enc"] = byteArrayOf(1)
        files.bytes["account-half.enc.new"] = byteArrayOf(1)
        files.bytes["account.enc"] = byteArrayOf(1)

        open()

        assertEquals(listOf(kept), credentialFiles())
        assertFalse(files.bytes.containsKey("account-half.enc.new"))
    }

    @Test
    fun noCredentialIsDeletedWhenTheQueueCannotBeRead() {
        open().connect(auth(first))
        val before = credentialFiles()
        files.bytes["queue.json"] = "damaged".toByteArray()
        open()
        assertEquals(before, credentialFiles())
    }

    // Migration from the single account.enc and email of 0.6.4 and earlier.

    private fun installWithOneAccount(email: String = "First@Example.com", credentialFor: String = email) {
        fun row(id: String, key: String, album: String = "") =
            JSONObject()
                .put("id", id)
                .put("uri", "content://media/$id")
                .put("name", "$id.jpg")
                .put("status", if (key.isBlank()) "Ready" else "Backed up")
                .put("key", key)
                .put("progress", if (key.isBlank()) 0 else 1)
                .put("albumName", album)
                .put("albumId", if (album.isBlank()) "" else "google-album")
                .put("membership", if (album.isBlank()) "" else "Added")
                .put("sha256", "hash-$id")
                .put("folderId", if (album.isBlank()) "" else "external:camera")
                .put("albumCreation", if (album.isBlank()) "" else "Acknowledged")
        files.bytes["queue.json"] =
            JSONObject()
                .put("generation", "old-generation")
                .put("email", email)
                .put("quality", "saver")
                .put("parallelUploads", 3)
                .put("items", JSONArray(listOf(row("done", "google-key", "Camera"), row("waiting", ""))))
                .toString()
                .toByteArray()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        val payload =
            JSONObject().put("generation", "old-generation").put("auth", auth(credentialFor, "old")).toString()
        files.bytes["account.enc"] = cipher.iv + cipher.doFinal(payload.toByteArray())
    }

    private fun assertMigrated(store: Store) {
        val state = store.state.value
        assertEquals("old-generation", state.generation)
        assertEquals("saver", state.quality)
        assertEquals(3, state.parallelUploads)
        val account = state.accounts.single()
        assertEquals(first, account.id)
        assertEquals("First@Example.com", account.email)
        assertTrue(account.included)
        val (done, waiting) = state.items
        assertEquals(
            ItemRecord("Backed up", "google-key", 1f, "google-album", "Added"),
            done.record(first),
        )
        assertEquals(listOf(FolderAlbum(first, "external:camera", "google-album")), state.albums)
        assertEquals("Camera", done.albumName)
        assertEquals("hash-done", done.sha256)
        assertEquals("external:camera", done.folderId)
        assertFalse(done.needsWork(first))
        assertTrue(waiting.needsUpload(first))
        assertEquals(auth("First@Example.com", "old"), store.auth(first))
    }

    @Test
    fun anInstallWithOneAccountKeepsItItsQueueAndItsConfirmedUploads() {
        installWithOneAccount()
        val credential = files.bytes.getValue("account.enc")

        assertMigrated(open())
        // Loading writes nothing, and the credential file is never moved or re-encrypted.
        assertArrayEquals(credential, files.bytes.getValue("account.enc"))

        open().update { it }
        assertMigrated(open())
        assertArrayEquals(credential, files.bytes.getValue("account.enc"))
    }

    @Test
    fun theMigratedAccountKeepsItsRecordsWhenAnotherIsAdded() {
        installWithOneAccount()
        val store = open()
        store.connect(auth(second))
        val state = open().state.value
        assertEquals("google-key", state.items[0].record(first).key)
        assertEquals("", state.items[0].record(second).key)
        assertEquals(auth("First@Example.com", "old"), open().auth(first))
    }

    @Test
    fun signingInAgainAfterTheUpgradeRetiresTheOldCredentialFile() {
        installWithOneAccount()
        val store = open()
        store.connect(auth(first, "new"))
        assertFalse(files.bytes.containsKey("account.enc"))
        assertEquals("google-key", store.state.value.items[0].record(first).key)
        assertEquals(auth(first, "new"), open().auth(first))
    }

    @Test
    fun anOldCredentialForAnotherAddressIsNotUsed() {
        installWithOneAccount(credentialFor = "other@example.com")
        val store = open()
        assertEquals("google-key", store.state.value.items[0].record(first).key)
        assertTrue(runCatching { store.auth(first) }.isFailure)
    }

    @Test
    fun anInstallWithNoAccountKeepsItsSelection() {
        files.bytes["queue.json"] =
            JSONObject()
                .put("generation", "g")
                .put("email", "")
                .put(
                    "items",
                    JSONArray(
                        listOf(
                            JSONObject().put("id", "a").put("uri", "content://media/a").put("name", "a.jpg")
                                .put("status", "Ready"),
                        ),
                    ),
                )
                .toString()
                .toByteArray()
        val state = open().state.value
        assertTrue(state.accounts.isEmpty())
        assertEquals("a", state.items.single().id)
    }
}
