package com.photosbackup.data

import java.io.File
import java.security.MessageDigest

/**
 * The files of a Replicate run, as the Mac's ReplicateStore keeps them. Snapshots hold every
 * file name and album title of an account and plans hold names too, so they are the app's
 * alone, deleted when a run ends, and named by a hash, never an address. Only the ledger of the
 * last completed run per reference and target pair stays: it is what lets the next run tell
 * "the reference dropped this" from "the target has something extra". All of it is left out of
 * Android's own backup.
 *
 * @param noBackupDir for snapshots, plans and ledgers.
 * @param cacheDir for the originals being copied, which Android may reclaim.
 */
class ReplicateStore(noBackupDir: File, cacheDir: File) {
    val directory = File(noBackupDir, "replicate")
    val workDirectory = File(cacheDir, "replicate-work")

    fun snapshot(account: String) = File(directory, "snapshot-${tag(account)}.json")

    fun plan(target: String) = File(directory, "plan-${tag(target)}.json")

    /** One per reference and target pair: reversing them is another ledger. */
    fun ledger(reference: String, target: String) = File(directory, "ledger-${tag("$reference\n$target")}.json")

    /** An account was removed: the ledgers it shared with each other, in both directions. */
    fun removeLedgers(account: String, others: List<String>) {
        for (other in others.filter { it != account }) {
            ledger(account, other).delete()
            ledger(other, account).delete()
        }
    }

    fun prepare() {
        for (folder in listOf(directory, workDirectory)) {
            check(folder.isDirectory || folder.mkdirs()) { "Could not make room for Replicate's files" }
            ownerOnly(folder)
        }
    }

    /** Every file the folder holds, whoever wrote it: the app's guarantee, not its trust. */
    fun harden() {
        directory.listFiles().orEmpty().filter { it.isFile }.forEach(::ownerOnly)
    }

    /** A run ended, or a new process found one's leftovers: all but the ledgers goes. */
    fun finishRun() {
        directory
            .listFiles()
            .orEmpty()
            .filter { it.name.startsWith("snapshot-") || it.name.startsWith("plan-") }
            .forEach { it.delete() }
        workDirectory.deleteRecursively()
    }

    /** 0700 for a folder, 0600 for a file. */
    private fun ownerOnly(file: File) {
        file.setReadable(false, false)
        file.setReadable(true, true)
        file.setWritable(false, false)
        file.setWritable(true, true)
        file.setExecutable(false, false)
        if (file.isDirectory) file.setExecutable(true, true)
    }

    private fun tag(value: String) =
        MessageDigest.getInstance("SHA-256")
            .digest(value.toByteArray())
            .joinToString("") { "%02x".format(it) }
            .take(16)
}
