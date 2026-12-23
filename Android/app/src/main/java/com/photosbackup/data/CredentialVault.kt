package com.photosbackup.data

import android.util.AtomicFile
import com.photosbackup.domain.Policy
import java.io.File
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.json.JSONObject

/** One private file, replaced whole or not at all. Unit tests put these in memory. */
interface DurableFile {
    fun read(): ByteArray

    fun write(bytes: ByteArray)

    fun delete()
}

class AtomicDurableFile(file: File) : DurableFile {
    private val atomic = AtomicFile(file)

    override fun read(): ByteArray = atomic.readFully()

    override fun write(bytes: ByteArray) {
        val out = atomic.startWrite()
        try {
            out.write(bytes)
            atomic.finishWrite(out)
        } catch (e: Exception) {
            atomic.failWrite(out)
            throw e
        }
    }

    override fun delete() = atomic.delete()
}

/**
 * The accounts' credentials, one AES-GCM file each under a key that never leaves the Android
 * Keystore. The address is sealed in with the credential, so a file can only ever serve its own
 * account.
 */
class CredentialVault(
    private val files: (String) -> DurableFile,
    private val key: () -> SecretKey,
) {
    fun write(name: String, account: String, auth: String) {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, key())
        val payload = JSONObject().put("account", account).put("auth", auth).toString()
        files(name).write(cipher.iv + cipher.doFinal(payload.toByteArray()))
        check(read(name, account) == auth) { "Credential was not persisted" }
    }

    /**
     * A file from before there were accounts names no account, only the credential; it serves
     * the account whose address is inside that credential.
     */
    fun read(name: String, account: String): String {
        val bytes = files(name).read()
        require(bytes.size > IV_BYTES + TAG_BYTES)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(
            Cipher.DECRYPT_MODE,
            key(),
            GCMParameterSpec(TAG_BYTES * 8, bytes.copyOfRange(0, IV_BYTES)),
        )
        val payload = JSONObject(String(cipher.doFinal(bytes.copyOfRange(IV_BYTES, bytes.size))))
        val auth = payload.getString("auth")
        val owner =
            if (payload.has("account")) payload.getString("account")
            else Policy.email(auth)?.let(Policy::accountKey)
        require(owner == account) { "Credential belongs to another account" }
        return auth
    }

    fun delete(name: String) = files(name).delete()

    private companion object {
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        const val IV_BYTES = 12
        const val TAG_BYTES = 16
    }
}
