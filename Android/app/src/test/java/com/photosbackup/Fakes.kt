package com.photosbackup

import com.photosbackup.data.DurableFile
import java.io.IOException
import java.net.URLEncoder
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey

/** The app's private files, in memory. A name in [failing] cannot be written. */
class MemoryFiles {
    val bytes = HashMap<String, ByteArray>()
    val failing = HashSet<String>()
    /** Runs inside a write, before the bytes land: for what another thread does meanwhile. */
    var whileWriting: ((String) -> Unit)? = null

    fun names() = bytes.keys.toList()

    fun get(name: String): DurableFile =
        object : DurableFile {
            override fun read() = bytes[name]?.copyOf() ?: throw IOException("no $name")

            override fun write(bytes: ByteArray) {
                if (name in failing) throw IOException("synthetic write failure")
                whileWriting?.invoke(name)
                this@MemoryFiles.bytes[name] = bytes.copyOf()
            }

            override fun delete() {
                // As AtomicFile: the unfinished and backup copies go with the file.
                listOf("", ".new", ".bak").forEach { this@MemoryFiles.bytes.remove(name + it) }
            }
        }
}

/** Stands in for the Android Keystore key, which exists only on a device. */
fun softwareKey(): SecretKey = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()

fun auth(email: String, token: String = "synthetic-test-only") =
    "Email=${URLEncoder.encode(email, "UTF-8")}&Token=$token"
