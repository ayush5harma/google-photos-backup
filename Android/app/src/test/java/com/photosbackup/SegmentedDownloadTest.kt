package com.photosbackup

import com.photosbackup.domain.DownloadParts
import com.photosbackup.domain.DownloadResponse
import com.photosbackup.domain.DownloadSource
import com.photosbackup.domain.SegmentedDownload
import com.photosbackup.domain.UpdateException
import com.photosbackup.domain.retryWaitMillis
import java.io.ByteArrayInputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.net.SocketTimeoutException
import java.security.MessageDigest
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.CyclicBarrier
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.rules.Timeout

private const val MIB = 1 shl 20

internal fun sha256(bytes: ByteArray) =
    MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

/** Bytes that differ from one place to the next, so a part written at the wrong offset shows. */
internal fun content(size: Int) = ByteArray(size).also { java.util.Random(7).nextBytes(it) }

/** A download host. [answer] may replace the honest answer to the [number]th request. */
internal class FakeHost(val file: ByteArray) : DownloadSource {
    val asked: MutableList<LongRange?> = Collections.synchronizedList(mutableListOf<LongRange?>())
    private val count = AtomicInteger()
    var answer: (number: Int, range: LongRange?) -> DownloadResponse? = { _, _ -> null }

    override fun open(range: LongRange?): DownloadResponse {
        asked += range
        return answer(count.incrementAndGet(), range) ?: honest(range)
    }

    fun honest(range: LongRange?): DownloadResponse =
        if (range == null) DownloadResponse(200, null, file.size.toLong(), ByteArrayInputStream(file))
        else part(range, ByteArrayInputStream(file, range.first.toInt(), length(range)))

    fun part(range: LongRange, body: InputStream, close: () -> Unit = {}) =
        DownloadResponse(206, "bytes ${range.first}-${range.last}/${file.size}", length(range).toLong(), body, close)

    fun length(range: LongRange) = (range.last - range.first + 1).toInt()

    /** The first [bytes] of the range, then [then]. */
    fun cut(range: LongRange, bytes: Int, then: () -> Int = { -1 }) =
        part(
            range,
            object : InputStream() {
                private var at = 0
                override fun read() = error("unused")
                override fun read(b: ByteArray, off: Int, len: Int): Int {
                    if (at >= bytes) return then()
                    val n = minOf(len, bytes - at)
                    System.arraycopy(file, range.first.toInt() + at, b, off, n)
                    at += n
                    return n
                }
            },
        )
}

class SegmentedDownloadTest {
    @get:Rule val folder = TemporaryFolder()
    @get:Rule val timeout: Timeout = Timeout.seconds(60)

    private val part by lazy { File(folder.root, "download.part") }
    private val sidecar by lazy { File(folder.root, "download.json") }

    private fun download(
        host: FakeHost,
        sha: String = sha256(host.file),
        size: Long = host.file.size.toLong(),
        cap: Long = 300L * MIB,
        stopped: () -> Boolean = { false },
        onProgress: (Long) -> Unit = {},
        onVerifying: () -> Unit = {},
    ) = SegmentedDownload(host, cap, retryWait = { 0 }).run(part, sidecar, sha, size, stopped, onProgress, onVerifying)

    private fun sidecar(sha: String, size: Int, vararg have: Long) =
        sidecar.writeText(
            JSONObject().put("sha256", sha).put("size", size.toLong()).put("have", JSONArray(have.toList())).toString(),
        )

    private fun have(): List<Long> {
        val array = JSONObject(sidecar.readText()).getJSONArray("have")
        return (0 until array.length()).map { array.getLong(it) }
    }

    @Test
    fun aFileIsSplitIntoUpToEightPartsOfAtLeastOneMebibyte() {
        assertEquals(listOf(0L..99L), DownloadParts.split(100))
        assertEquals(1, DownloadParts.split(2L * MIB - 1).size)
        assertEquals(2, DownloadParts.split(2L * MIB).size)
        assertEquals(3, DownloadParts.split(3L * MIB + 5).size)
        assertEquals(8, DownloadParts.split(49L * MIB).size)
        for (size in listOf(1L, 2L * MIB, 5L * MIB + 3, 49_000_001L)) {
            val parts = DownloadParts.split(size)
            assertEquals(0L, parts.first().first)
            assertEquals(size - 1, parts.last().last)
            parts.zipWithNext().forEach { (a, b) -> assertEquals(a.last + 1, b.first) }
            if (parts.size > 1) assertTrue(parts.all { it.last - it.first + 1 >= MIB })
        }
    }

    @Test
    fun theWaitDoublesFromASecondToEight() {
        assertEquals(listOf(1000L, 2000L, 4000L, 8000L, 8000L), (1..5).map(::retryWaitMillis))
    }

    @Test
    fun thePartsAreAskedForAtTheSameTime() {
        val host = FakeHost(content(8 * MIB + 11))
        val together = CyclicBarrier(8)
        host.answer = { _, _ -> together.await(20, TimeUnit.SECONDS); null }
        val seen = mutableListOf<Long>()
        var verifying = false

        download(host, sha = sha256(host.file).uppercase(), onProgress = { seen += it }, onVerifying = { verifying = true })

        assertArrayEquals(host.file, part.readBytes())
        assertEquals(DownloadParts.split(host.file.size.toLong()).toSet(), host.asked.toSet())
        assertEquals(seen.sorted(), seen)
        assertEquals(host.file.size.toLong(), seen.last())
        assertTrue(verifying)
    }

    @Test
    fun aPartThatBreaksMidWayResumesFromWhereItStopped() {
        val host = FakeHost(content(2 * MIB))
        var broke = false
        host.answer = { _, range ->
            if (range!!.first == MIB.toLong() && !broke) {
                broke = true
                host.cut(range, 1000) { throw IOException("connection reset") }
            } else null
        }

        download(host)

        assertArrayEquals(host.file, part.readBytes())
        assertEquals(3, host.asked.size)
        assertTrue((MIB + 1000L)..(2L * MIB - 1) in host.asked)
    }

    @Test
    fun aShortBodyIsAskedForAgain() {
        val host = FakeHost(content(MIB))
        host.answer = { number, range -> if (number == 1) host.cut(range!!, 5000) else null }

        download(host)

        assertArrayEquals(host.file, part.readBytes())
        assertEquals(listOf(0L..MIB - 1L, 5000L..MIB - 1L), host.asked)
    }

    @Test
    fun aStalledPartDoesNotHoldUpTheOthersAndIsAskedForAgain() {
        val host = FakeHost(content(4 * MIB))
        val others = CountDownLatch(3)
        var stalled = false
        host.answer = { _, range ->
            if (range!!.first == 0L && !stalled) {
                stalled = true
                host.cut(range, 100) {
                    // The read times out only once the other three have finished.
                    check(others.await(20, TimeUnit.SECONDS))
                    throw SocketTimeoutException("timeout")
                }
            } else if (range.first > 0) host.part(range, host.honest(range).body) { others.countDown() }
            else null
        }

        download(host)

        assertArrayEquals(host.file, part.readBytes())
        assertEquals(100L..MIB - 1L, host.asked.last())
    }

    @Test
    fun fiveFailuresWithoutANewByteGiveUpAndKeepWhatArrived() {
        val host = FakeHost(content(2 * MIB))
        val first = CountDownLatch(1)
        host.answer = { _, range ->
            when {
                range!!.first == 0L -> host.part(range, host.honest(range).body) { first.countDown() }
                range.first == MIB.toLong() -> {
                    check(first.await(20, TimeUnit.SECONDS))
                    host.cut(range, 700) { throw IOException("reset") }
                }
                else -> throw IOException("unreachable")
            }
        }

        val error = assertThrows(IOException::class.java) { download(host) }

        assertEquals("unreachable", error.message)
        // The one that brought 700 bytes, then five that brought nothing.
        assertEquals(6, host.asked.count { it!!.first > 0 })
        assertEquals(700L, have()[1])
        assertTrue(part.length() >= MIB + 700)
    }

    @Test
    fun aPartIsNotGivenUpWhileAnotherIsStillReceiving() {
        val host = FakeHost(content(2 * MIB))
        val oneMore = java.util.concurrent.Semaphore(0)
        val received = java.util.concurrent.Semaphore(0)
        val failures = AtomicInteger()
        host.answer = { _, range ->
            if (range!!.first == 0L) {
                // A thousand bytes for each failure of the other part, eight times, then the rest.
                var reads = 0
                var at = 0
                host.part(
                    range,
                    object : InputStream() {
                        override fun read() = error("unused")
                        override fun read(b: ByteArray, off: Int, len: Int): Int {
                            // The next read means the last one's bytes are counted.
                            if (reads in 1..8) received.release()
                            if (reads < 8) check(oneMore.tryAcquire(20, TimeUnit.SECONDS))
                            if (at == MIB) return -1
                            val n = minOf(len, if (reads < 8) 1000 else MIB - at)
                            reads++
                            System.arraycopy(host.file, at, b, off, n)
                            at += n
                            return n
                        }
                    },
                )
            } else if (failures.incrementAndGet() <= 8) {
                oneMore.release()
                check(received.tryAcquire(20, TimeUnit.SECONDS))
                throw IOException("unreachable")
            } else null
        }

        download(host)

        assertArrayEquals(host.file, part.readBytes())
        assertEquals(9, host.asked.count { it!!.first > 0 })
    }

    @Test
    fun aByteReceivedStartsTheCountOfFailuresAgain() {
        val host = FakeHost(content(MIB))
        // Nine failures in all, but never five running without a byte.
        host.answer = { number, range ->
            when {
                number > 9 -> null
                number % 4 == 0 -> host.cut(range!!, 10)
                else -> throw IOException("reset")
            }
        }

        download(host)

        assertArrayEquals(host.file, part.readBytes())
        assertEquals(10, host.asked.size)
    }

    @Test
    fun aRefusalFromTheHostIsNotAskedAgain() {
        val host = FakeHost(content(MIB))
        host.answer = { _, _ -> throw UpdateException("limited", final = true) }

        assertEquals("limited", assertThrows(UpdateException::class.java) { download(host) }.message)
        assertEquals(1, host.asked.size)
    }

    @Test
    fun aHostWithoutRangesIsReadInOneStream() {
        val host = FakeHost(content(3 * MIB))
        host.answer = { _, _ -> host.honest(null) }

        download(host)

        assertArrayEquals(host.file, part.readBytes())
        assertNull(host.asked.last())
        assertFalse(sidecar.exists())
    }

    @Test
    fun anUnknownSizeIsReadInOneStream() {
        val host = FakeHost(content(3 * MIB))

        download(host, size = -1)

        assertArrayEquals(host.file, part.readBytes())
        assertEquals(listOf<LongRange?>(null), host.asked)
    }

    @Test
    fun anAnswerForOtherBytesOrAnotherFileIsRefused() {
        val size = MIB
        val wrong =
            listOf(
                null,
                "bytes 1-${size - 1}/$size",
                "bytes 0-${size - 1}/${size + 1}",
                "bytes 0-${size - 1}/*",
                "items 0-${size - 1}/$size",
            )
        for (header in wrong) {
            val host = FakeHost(content(size))
            host.answer = { _, range -> DownloadResponse(206, header, size.toLong(), host.honest(range).body) }

            assertThrows(header, UpdateException::class.java) { download(host) }

            assertEquals(header, 1, host.asked.size)
            assertEquals(header, 0L, part.length())
        }
    }

    @Test
    fun aFileOverTheCapIsRefused() {
        val host = FakeHost(content(2000))
        assertThrows(UpdateException::class.java) { download(host, cap = 1999) }
        assertTrue(host.asked.isEmpty())

        // The size GitHub listed passes, the one the host names does not.
        host.answer = { _, range -> DownloadResponse(206, "bytes 0-1999/5000", 2000, host.honest(range).body) }
        assertThrows(UpdateException::class.java) { download(host, cap = 3000) }

        val unknown = FakeHost(content(2000))
        assertThrows(UpdateException::class.java) { download(unknown, size = -1, cap = 1999) }
        assertFalse(part.exists())
    }

    @Test
    fun aDownloadCutOffByTheProcessEndingResumesFromTheSidecar() {
        val host = FakeHost(content(2 * MIB))
        var down = true
        host.answer = { _, range ->
            when {
                !down -> null
                range!!.first == 0L -> null
                range.first == MIB.toLong() -> host.cut(range, 3000) { throw IOException("reset") }
                else -> throw IOException("unreachable")
            }
        }
        assertThrows(IOException::class.java) { download(host) }
        assertEquals(3000L, have()[1])

        down = false
        host.asked.clear()
        val seen = mutableListOf<Long>()
        val first = have()[0]
        // A new object, as after a restart: only the two files are left of the first try.
        download(host, onProgress = { seen += it })

        assertArrayEquals(host.file, part.readBytes())
        assertTrue((MIB + 3000L)..(2L * MIB - 1) in host.asked)
        assertFalse(host.asked.any { it!!.first == MIB.toLong() })
        assertTrue(seen.first() >= first + 3000)
    }

    @Test
    fun everyPartAlreadyOnDiskIsOnlyChecked() {
        val host = FakeHost(content(2 * MIB))
        part.writeBytes(host.file)
        sidecar(sha256(host.file), host.file.size, MIB.toLong(), MIB.toLong())

        download(host)

        assertTrue(host.asked.isEmpty())
    }

    @Test
    fun whatIsOnDiskForSomethingElseIsDiscarded() {
        val host = FakeHost(content(2 * MIB))
        val sha = sha256(host.file)
        val size = host.file.size
        val junk = ByteArray(size) { 1 }
        val cases =
            mapOf<String, () -> Unit>(
                "another sha" to { part.writeBytes(junk); sidecar("0".repeat(64), size, MIB.toLong(), 5) },
                "another size" to { part.writeBytes(junk); sidecar(sha, size + 1, MIB.toLong(), 5) },
                "unreadable" to { part.writeBytes(junk); sidecar.writeText("{") },
                "no part file" to { part.delete(); sidecar(sha, size, MIB.toLong(), 5) },
                "part too short" to { part.writeBytes(ByteArray(10)); sidecar(sha, size, 11, 0) },
                "more than a part holds" to { part.writeBytes(junk); sidecar(sha, size, MIB + 1L, 0) },
                "no parts" to { part.writeBytes(junk); sidecar(sha, size) },
            )
        for ((name, prepare) in cases) {
            prepare()
            host.asked.clear()

            download(host)

            assertArrayEquals(name, host.file, part.readBytes())
            assertEquals(name, setOf(0L..MIB - 1L, MIB.toLong()..2L * MIB - 1), host.asked.toSet())
        }
    }

    @Test
    fun aChecksumMismatchDeletesThePartAndTheSidecar() {
        val host = FakeHost(content(2 * MIB))

        val error = assertThrows(UpdateException::class.java) { download(host, sha = sha256(byteArrayOf(1))) }

        assertEquals("The download does not match the checksum GitHub lists, so it was discarded.", error.message)
        assertFalse(part.exists())
        assertFalse(sidecar.exists())
    }

    @Test
    fun aStopEndsAStalledDownloadAndKeepsWhatArrived() {
        val host = FakeHost(content(MIB))
        val closed = CountDownLatch(1)
        val stop = java.util.concurrent.atomic.AtomicBoolean()
        host.answer = { _, range ->
            val stalled = host.cut(range!!, 400) {
                stop.set(true)
                check(closed.await(20, TimeUnit.SECONDS))
                throw IOException("socket closed")
            }
            host.part(range, stalled.body) { closed.countDown() }
        }

        val error = assertThrows(UpdateException::class.java) { download(host, stopped = stop::get) }

        assertEquals("The download was stopped.", error.message)
        assertEquals(listOf(400L), have())
        assertEquals(1, host.asked.size)
    }

    @Test
    fun aStopStaysTheReasonWhateverClosingTheConnectionThrows() {
        val host = FakeHost(content(MIB))
        val closed = CountDownLatch(1)
        val stop = java.util.concurrent.atomic.AtomicBoolean()
        host.answer = { _, range ->
            val stalled = host.cut(range!!, 400) {
                stop.set(true)
                check(closed.await(20, TimeUnit.SECONDS))
                // A stream closed under a read need not answer with an IOException.
                throw IllegalStateException("closed")
            }
            host.part(range, stalled.body) { closed.countDown() }
        }

        val error = assertThrows(UpdateException::class.java) { download(host, stopped = stop::get) }

        assertEquals("The download was stopped.", error.message)
    }

    @Test
    fun aStopDoesNotWaitForARequestThatHasNotAnswered() {
        val host = FakeHost(content(2 * MIB))
        val stop = java.util.concurrent.atomic.AtomicBoolean()
        val answer = CountDownLatch(1)
        val answered = CountDownLatch(1)
        val connecting = CountDownLatch(1)
        host.answer = { _, range ->
            if (range!!.first == 0L) {
                check(connecting.await(20, TimeUnit.SECONDS))
                stop.set(true)
                null
            } else {
                // A connection still being made, which nothing can interrupt.
                connecting.countDown()
                check(answer.await(20, TimeUnit.SECONDS))
                host.part(range, host.honest(range).body) { answered.countDown() }
            }
        }

        assertThrows(UpdateException::class.java) { download(host, stopped = stop::get) }
        val kept = part.length()
        val record = sidecar.readText()

        // Answered late, it is closed unread.
        answer.countDown()
        assertTrue(answered.await(20, TimeUnit.SECONDS))
        assertEquals(kept, part.length())
        assertEquals(record, sidecar.readText())
    }

    @Test
    fun aLateAnswerWithoutRangesKeepsThePartUntilTheWholeFileIsIn() {
        val host = FakeHost(content(2 * MIB))
        part.writeBytes(host.file.copyOf(MIB))
        sidecar(sha256(host.file), host.file.size, MIB.toLong(), 0)
        host.answer = { _, range ->
            if (range != null) host.honest(null)
            else host.cut(0L..<host.file.size.toLong(), 10) { throw IOException("reset") }
                .let { DownloadResponse(200, null, host.file.size.toLong(), it.body) }
        }

        assertThrows(IOException::class.java) { download(host) }

        assertArrayEquals(host.file.copyOf(MIB), part.readBytes())
        assertEquals(listOf(MIB.toLong(), 0L), have())
        assertEquals(setOf("download.part", "download.json"), folder.root.list()!!.toSet())
    }

    /** Half of a two-part download on disk, as an earlier try left it. */
    private fun halfKept(host: FakeHost) {
        part.writeBytes(host.file.copyOf(MIB))
        sidecar(sha256(host.file), host.file.size, MIB.toLong(), 0)
    }

    private fun assertHalfStillKept(host: FakeHost) {
        assertArrayEquals(host.file.copyOf(MIB), part.readBytes())
        assertEquals(listOf(MIB.toLong(), 0L), have())
        assertEquals(setOf("download.part", "download.json"), folder.root.list()!!.toSet())
    }

    @Test
    fun aBadAnswerWithoutRangesLeavesTheKeptPartAlone() {
        val host = FakeHost(content(2 * MIB))
        halfKept(host)
        host.answer = { _, _ -> DownloadResponse(200, null, 5, ByteArrayInputStream(ByteArray(5))) }

        val error = assertThrows(UpdateException::class.java) { download(host) }

        assertEquals("The download does not match the checksum GitHub lists, so it was discarded.", error.message)
        assertHalfStillKept(host)
    }

    @Test
    fun progressDoesNotGoBackWhenTheRestComesInOneStream() {
        val host = FakeHost(content(2 * MIB))
        halfKept(host)
        host.answer = { _, _ -> host.honest(null) }
        val seen = mutableListOf<Long>()

        download(host, onProgress = { seen += it })

        assertArrayEquals(host.file, part.readBytes())
        assertEquals(seen.sorted(), seen)
        assertEquals(MIB.toLong(), seen.first())
        assertEquals(2L * MIB, seen.last())
    }

    @Test
    fun aStopEndsAStalledDownloadInOneStream() {
        // Closing the connection under a read may throw, or may look like the end of the file.
        for (throws in listOf(true, false)) {
            val host = FakeHost(content(2 * MIB))
            halfKept(host)
            val closed = CountDownLatch(1)
            val stop = java.util.concurrent.atomic.AtomicBoolean()
            host.answer = { _, range ->
                if (range != null) host.honest(null)
                else {
                    val stalled = host.cut(0L..<host.file.size.toLong(), 400) {
                        stop.set(true)
                        check(closed.await(20, TimeUnit.SECONDS)) { "the connection was not closed" }
                        if (throws) throw IOException("socket closed") else -1
                    }
                    DownloadResponse(200, null, host.file.size.toLong(), stalled.body) { closed.countDown() }
                }
            }

            val error = assertThrows(UpdateException::class.java) { download(host, stopped = stop::get) }

            assertEquals("The download was stopped.", error.message)
            assertHalfStillKept(host)
        }
    }

    @Test
    fun aHostThatSendsMoreThanAskedIsReadOnlyThatFar() {
        val host = FakeHost(content(2 * MIB))
        host.answer = { _, range ->
            val from = range!!.first.toInt()
            val more = host.file.copyOfRange(from, host.file.size) + ByteArray(4096) { 1 }
            host.part(range, ByteArrayInputStream(more))
        }

        download(host)

        assertArrayEquals(host.file, part.readBytes())
        assertEquals(2, host.asked.size)
    }
}
