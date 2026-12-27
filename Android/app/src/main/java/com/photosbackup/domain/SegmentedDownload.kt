package com.photosbackup.domain

import java.io.Closeable
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.RandomAccessFile
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLongArray
import java.util.concurrent.atomic.AtomicReference
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.thread
import kotlin.concurrent.withLock
import org.json.JSONArray
import org.json.JSONObject

/** What one request for the file, or for a part of it, answered. */
class DownloadResponse(
    val status: Int,
    val contentRange: String?,
    val length: Long,
    val body: InputStream,
    private val release: () -> Unit = {},
) : Closeable {
    override fun close() = release()
}

/** Asks for the file: all of it with null, or the bytes of [range]. */
fun interface DownloadSource {
    fun open(range: LongRange?): DownloadResponse
}

/**
 * GitHub's release download host limits each connection (measured 2026-12-27 on a home line:
 * 8 to 45 KB/s for one, where another host gave 5 MB/s; eight ranges together 224 KB/s), so the
 * file is asked for in several parts at once.
 */
object DownloadParts {
    const val MAX = 8
    private const val MIN_BYTES = 1L shl 20

    fun count(size: Long): Int = (size / MIN_BYTES).coerceIn(1, MAX.toLong()).toInt()

    /** [size] bytes as [count] ranges, in order. */
    fun split(size: Long, count: Int = count(size)): List<LongRange> =
        (0 until count).map { size * it / count..<size * (it + 1) / count }
}

/**
 * How many bytes of each part are on disk, kept beside the part file so that a download cut off
 * (the app's process ending, the connection dropping) goes on from there.
 */
internal object DownloadRecord {
    /** Null unless [sidecar] describes this very file and [part] holds what it says. */
    fun load(sidecar: File, part: File, sha256: String, size: Long): LongArray? =
        runCatching {
                val json = JSONObject(sidecar.readText())
                if (!json.getString("sha256").equals(sha256, ignoreCase = true) || json.getLong("size") != size)
                    return null
                val array = json.getJSONArray("have")
                if (array.length() !in 1..DownloadParts.MAX) return null
                val ranges = DownloadParts.split(size, array.length())
                val have = LongArray(array.length()) { array.getLong(it) }
                var needed = 0L
                for (i in have.indices) {
                    if (have[i] !in 0..ranges[i].last - ranges[i].first + 1) return null
                    if (have[i] > 0) needed = maxOf(needed, ranges[i].first + have[i])
                }
                have.takeIf { part.length() >= needed }
            }
            .getOrNull()

    /** Written whole and then renamed over the last one, so a cut-off never leaves half of it. */
    fun save(sidecar: File, sha256: String, size: Long, have: LongArray) {
        val next = File(sidecar.path + ".tmp")
        val array = JSONArray()
        have.forEach { array.put(it) }
        next.writeText(JSONObject().put("sha256", sha256).put("size", size).put("have", array).toString())
        if (!next.renameTo(sidecar)) throw IOException("The update could not be saved.")
    }
}

/**
 * Downloads one file into [run]'s part file and checks it against the digest GitHub lists. A
 * part that breaks is asked for again from where it stopped; a failed or stopped download keeps
 * the part file and its record, and only a checksum mismatch deletes them.
 */
class SegmentedDownload(
    private val source: DownloadSource,
    private val cap: Long = UpdateDownload.SIZE_CAP,
    private val retryWait: (failures: Int) -> Long = ::retryWaitMillis,
) {
    fun run(
        part: File,
        sidecar: File,
        sha256: String,
        size: Long,
        stopped: () -> Boolean = { false },
        onProgress: (bytes: Long) -> Unit = {},
        onVerifying: () -> Unit = {},
    ) {
        if (size > cap) throw tooLarge()
        val progress = Progress(onProgress)
        // Without a size there is nothing to divide.
        if (size <= 0) return inOneStream(part, sidecar, sha256, stopped, progress, onVerifying)
        val have =
            DownloadRecord.load(sidecar, part, sha256, size)
                ?: LongArray(DownloadParts.count(size)).also {
                    sidecar.delete()
                    part.delete()
                }
        try {
            inParts(part, sidecar, sha256, size, have, stopped, progress)
        } catch (_: NoRanges) {
            return inOneStream(part, sidecar, sha256, stopped, progress, onVerifying)
        }
        onVerifying()
        if (!UpdateDownload.sha256(part).equals(sha256, ignoreCase = true)) {
            part.delete()
            sidecar.delete()
            throw UpdateException(UpdateDownload.MISMATCH)
        }
    }

    /**
     * For a host that will not give ranges. It starts from the beginning each time and writes
     * beside the part file, which keeps what earlier parts left until a whole file has passed:
     * one answer without ranges, late in a download, is no reason to lose it, nor is one that
     * turns out to be some other body.
     */
    private fun inOneStream(
        part: File,
        sidecar: File,
        sha256: String,
        stopped: () -> Boolean,
        progress: Progress,
        onVerifying: () -> Unit,
    ) {
        val whole = File(part.path + ".whole")
        source.open(null).use { response ->
            if (response.status != 200) throw UpdateException("GitHub answered with error ${response.status}.")
            if (response.length > cap) throw tooLarge()
            var total = 0L
            // A read may wait out its whole timeout, so a stop closes the connection under it.
            val read = CountDownLatch(1)
            val watcher =
                thread(name = "update-stop") {
                    while (!read.await(WATCH_MILLIS, TimeUnit.MILLISECONDS)) {
                        if (stopped()) {
                            runCatching { response.close() }
                            break
                        }
                    }
                }
            try {
                UpdateDownload.store(
                    response.body,
                    whole,
                    sha256,
                    cap,
                    onProgress = {
                        if (stopped()) throw stopError()
                        total = it
                        progress.report(it)
                    },
                    onVerifying,
                )
            } catch (error: Exception) {
                // What closing the connection did to the read is not the reason.
                if (stopped()) throw stopError()
                throw error
            } finally {
                read.countDown()
                watcher.join()
            }
            progress.report(total, always = true)
        }
        sidecar.delete()
        if (!whole.renameTo(part)) throw IOException("The update could not be saved.")
    }

    /**
     * One thread for each part that lacks bytes. This thread watches them: it alone reports the
     * progress and writes the record.
     */
    private fun inParts(
        part: File,
        sidecar: File,
        sha256: String,
        size: Long,
        have: LongArray,
        stopped: () -> Boolean,
        progress: Progress,
    ) {
        val ranges = DownloadParts.split(size, have.size)
        val counts = AtomicLongArray(have)
        fun snapshot() = LongArray(counts.length()) { counts.get(it) }
        fun save() = DownloadRecord.save(sidecar, sha256, size, snapshot())
        val halt = Halt()
        val failure = AtomicReference<Throwable>()

        save()
        var savedAt = nanos()
        progress.report(snapshot().sum(), always = true)
        try {
            val threads =
                ranges.indices
                    .filter { counts.get(it) < ranges[it].last - ranges[it].first + 1 }
                    .map { index ->
                        thread(name = "update-part-$index") {
                            try {
                                fetch(part, ranges[index], size, index, counts, halt)
                            } catch (error: Throwable) {
                                // The first failure is the reason; what follows a stop is not one.
                                if (!halt.set) failure.compareAndSet(null, error)
                                halt.now()
                            }
                        }
                    }
            while (!halt.set && !stopped()) {
                val running = threads.firstOrNull { it.isAlive } ?: break
                running.join(WATCH_MILLIS)
                progress.report(snapshot().sum())
                if (nanos() - savedAt >= SAVE_NANOS) {
                    save()
                    savedAt = nanos()
                }
            }
        } finally {
            // Closing the connections ends reads that would otherwise wait out their timeout.
            // No thread writes the file once this returns.
            halt.close()
            runCatching { save() }
        }
        failure.get()?.let { throw it }
        val done = snapshot().sum()
        if (done < size) throw stopError()
        progress.report(done, always = true)
    }

    private fun fetch(
        part: File,
        range: LongRange,
        size: Long,
        index: Int,
        counts: AtomicLongArray,
        halt: Halt,
    ) {
        val length = range.last - range.first + 1
        val buffer = ByteArray(BUFFER)
        fun received() = (0 until counts.length()).sumOf { counts.get(it) }
        var failures = 0
        // What every part together had at this one's last failure.
        var seen = received()
        while (counts.get(index) < length && !halt.set) {
            val before = counts.get(index)
            try {
                val from = range.first + before
                val response = source.open(from..range.last)
                if (!halt.watch(response)) return
                try {
                    if (response.status == 200) throw NoRanges()
                    checkRange(response, from, size)
                    RandomAccessFile(part, "rw").use { out ->
                        out.seek(from)
                        while (!halt.set) {
                            val left = length - counts.get(index)
                            if (left == 0L) break
                            val n = response.body.read(buffer, 0, minOf(left, buffer.size.toLong()).toInt())
                            if (n < 0) break
                            out.write(buffer, 0, n)
                            counts.addAndGet(index, n.toLong())
                        }
                    }
                } finally {
                    halt.drop(response)
                }
                if (counts.get(index) < length && !halt.set) throw IOException("the connection closed early")
            } catch (error: IOException) {
                if (halt.set) return
                if (error is UpdateException && error.final) throw error
                val now = received()
                failures = if (now > seen) 0 else failures + 1
                seen = now
                if (failures >= TRIES) throw error
                if (halt.await(retryWait(failures))) return
            }
        }
    }

    /** Only an answer that names the first byte asked for and the file GitHub listed is written. */
    private fun checkRange(response: DownloadResponse, from: Long, size: Long) {
        val (first, total) =
            response.contentRange
                ?.takeIf { response.status == 206 }
                ?.let { CONTENT_RANGE.matchEntire(it) }
                ?.destructured
                ?.let { (first, total) -> first.toLongOrNull() to total.toLongOrNull() }
                ?: (null to null)
        if (total != null && total > cap) throw tooLarge()
        if (first != from || total != size)
            throw UpdateException("GitHub sent something other than the part asked for.", final = true)
    }

    private fun tooLarge() = UpdateException("The update is larger than this app accepts.", final = true)

    private fun stopError() = UpdateException("The download was stopped.", final = true)

    private fun nanos() = System.nanoTime()

    /** Bytes on disk, only ever rising, at most a few times a second. */
    private inner class Progress(private val out: (Long) -> Unit) {
        private var shown = -1L
        private var at = 0L

        fun report(bytes: Long, always: Boolean = false) {
            if (bytes <= shown || (!always && shown >= 0 && nanos() - at < REPORT_NANOS)) return
            shown = bytes
            at = nanos()
            out(bytes)
        }
    }

    /** Tells the part threads to stop, and ends the requests they are waiting on. */
    private class Halt {
        private val latch = CountDownLatch(1)
        private val lock = ReentrantLock()
        private val dropped = lock.newCondition()
        /** The answers being read, each by a thread that may be writing. */
        private val open = mutableSetOf<DownloadResponse>()
        val set get() = latch.count == 0L

        fun now() = latch.countDown()

        /** False, having closed it, when the download is already stopping. */
        fun watch(response: DownloadResponse): Boolean =
            lock.withLock {
                if (set) runCatching { response.close() } else open += response
                !set
            }

        fun drop(response: DownloadResponse) {
            runCatching { response.close() }
            lock.withLock {
                open -= response
                dropped.signalAll()
            }
        }

        /**
         * Returns once no thread can still write. A thread that is still connecting cannot be
         * interrupted and is not waited for: its answer is closed unread.
         */
        fun close() {
            val reading = lock.withLock {
                now()
                open.toList()
            }
            reading.forEach { runCatching { it.close() } }
            lock.withLock { while (open.isNotEmpty()) dropped.await() }
        }

        fun await(millis: Long) = latch.await(millis, TimeUnit.MILLISECONDS)
    }

    private class NoRanges : RuntimeException()

    private companion object {
        /**
         * The download is given up when a part fails this many times running and no part
         * received a byte between them. Counting one part's bytes alone ended downloads that
         * were going well. Measured 2026-12-27 from a JVM, which tries only the first address
         * of a name: one of the download host's four addresses never connected and a second
         * failed now and then, so one part spent its tries while others received megabytes.
         */
        const val TRIES = 5
        const val BUFFER = 64 * 1024
        const val WATCH_MILLIS = 100L
        const val SAVE_NANOS = 1_000_000_000L
        const val REPORT_NANOS = 250_000_000L
        val CONTENT_RANGE = Regex("""bytes (\d+)-\d+/(\d+)""")
    }
}

internal fun retryWaitMillis(failures: Int): Long = minOf(1000L shl (failures - 1).coerceIn(0, 3), 8000L)
