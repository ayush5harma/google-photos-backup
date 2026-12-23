package com.photosbackup.data

import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest
import org.json.JSONObject

/**
 * The files of a Replicate run, as the Mac's ReplicateStore keeps them. Snapshots hold every
 * file name and album title of an account and plans hold names too, so they are the app's
 * alone, deleted when a run ends, and named by a hash, never an address. Only the ledger of the
 * last completed run per reference and target pair stays (without its album titles once either
 * account is removed): it is what lets the next run tell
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

    /**
     * An account was removed. The ledgers it shared stay, both directions, so that adding it
     * again still knows what was paired: without one, an album renamed or shared since is made a
     * second time. They keep content hashes, album ids and a short hash of each address, but no
     * album title. Listings, plans and any ledger that cannot be cleared so are deleted.
     */
    fun untitleLedgers(account: String, others: List<String>) {
        finishRun()
        for (other in others.filter { it != account }) {
            untitle(ledger(account, other))
            untitle(ledger(other, account))
        }
    }

    /** Takes each album's title out of [ledger] through a file beside it, so it is never torn. */
    private fun untitle(ledger: File) {
        if (!ledger.exists()) return
        val beside = File(ledger.path + ".untitled.tmp")
        val rewritten =
            try {
                val json = JSONObject(ledger.readText())
                if (json.has("albums")) {
                    val albums = json.getJSONObject("albums")
                    for (id in albums.keys()) albums.getJSONObject(id).remove("title")
                }
                FileOutputStream(beside).use {
                    ownerOnly(beside)
                    it.write(json.toString().toByteArray())
                    it.fd.sync()
                }
                beside.renameTo(ledger)
            } catch (e: Throwable) {
                false
            }
        if (rewritten) return
        beside.delete()
        // Losing the pairing costs a second album at worst; a title left behind is not recoverable.
        check(ledger.delete()) { "Could not clear Replicate's record of this account" }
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

    /**
     * A run ended, or a new process found one's leftovers: all but the ledgers goes, half-written
     * ones included, which hold titles.
     */
    fun finishRun() {
        directory
            .listFiles()
            .orEmpty()
            .filter { it.name.startsWith("snapshot-") || it.name.startsWith("plan-") || it.name.endsWith(".tmp") }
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
