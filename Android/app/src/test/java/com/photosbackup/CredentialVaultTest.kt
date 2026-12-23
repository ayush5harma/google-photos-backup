package com.photosbackup

import com.photosbackup.data.CredentialVault
import javax.crypto.Cipher
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CredentialVaultTest {
    private val files = MemoryFiles()
    private val key = softwareKey()
    private val vault = CredentialVault(files::get) { key }
    private val auth = auth("person@example.com", "synthetic-secret")

    @Test
    fun whatIsStoredIsEncryptedAndReadsBack() {
        vault.write("one.enc", "person@example.com", auth)
        val stored = String(files.bytes.getValue("one.enc"), Charsets.ISO_8859_1)
        assertFalse(stored.contains("synthetic-secret"))
        assertFalse(stored.contains("example.com"))
        assertEquals(auth, vault.read("one.enc", "person@example.com"))
    }

    @Test
    fun aCredentialNeverServesAnotherAccount() {
        vault.write("one.enc", "person@example.com", auth)
        assertNotNull(runCatching { vault.read("one.enc", "other@example.com") }.exceptionOrNull())
    }

    @Test
    fun aCredentialFromBeforeAccountsServesOnlyTheAddressInsideIt() {
        seal("account.enc", JSONObject().put("generation", "old").put("auth", auth).toString())
        assertEquals(auth, vault.read("account.enc", "person@example.com"))
        assertNotNull(runCatching { vault.read("account.enc", "other@example.com") }.exceptionOrNull())
    }

    @Test
    fun aDamagedFileIsRefused() {
        vault.write("one.enc", "person@example.com", auth)
        val bytes = files.bytes.getValue("one.enc")
        bytes[bytes.size - 1] = (bytes.last().toInt() xor 1).toByte()
        assertTrue(runCatching { vault.read("one.enc", "person@example.com") }.isFailure)
    }

    /** The layout the app has always written: 12 bytes of IV, then the sealed payload. */
    private fun seal(name: String, payload: String) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        assertEquals(12, cipher.iv.size)
        files.bytes[name] = cipher.iv + cipher.doFinal(payload.toByteArray())
    }
}
