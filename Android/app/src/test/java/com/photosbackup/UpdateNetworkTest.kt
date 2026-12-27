package com.photosbackup

import com.photosbackup.data.UpdateNetwork
import com.photosbackup.domain.UpdateException
import java.io.ByteArrayInputStream
import java.net.HttpURLConnection
import java.net.URL
import org.junit.Assert.*
import org.junit.Test

/** What a part's request sends and follows, with connections that go nowhere. */
class UpdateNetworkTest {
    private class Answer(url: URL, private val status: Int, private val headers: Map<String, String>) :
        HttpURLConnection(url) {
        var range: String? = null

        override fun getResponseCode(): Int {
            range = getRequestProperty("Range")
            return status
        }

        override fun getHeaderField(name: String) = headers[name]

        override fun getInputStream() = ByteArrayInputStream(ByteArray(10))

        override fun connect() = Unit

        override fun disconnect() = Unit

        override fun usingProxy() = false
    }

    private val asked = mutableListOf<Answer>()

    private fun source(location: String) =
        UpdateNetwork.source("https://github.com/a/b.apk") { url ->
            val answer =
                if (asked.isEmpty()) Answer(url, 302, mapOf("Location" to location))
                else Answer(url, 206, mapOf("Content-Range" to "bytes 0-9/10"))
            asked += answer
            answer
        }

    @Test
    fun theRangeGoesAlongToWhereTheRedirectLeads() {
        val response = source("https://release-assets.example/b.apk").open(0L..9L)

        assertEquals(206, response.status)
        assertEquals("bytes 0-9/10", response.contentRange)
        assertEquals(listOf("bytes=0-9", "bytes=0-9"), asked.map { it.range })
        assertEquals("release-assets.example", asked.last().url.host)
    }

    @Test
    fun aRedirectToAnAddressThatIsNotSecureIsNotFollowed() {
        val error = assertThrows(UpdateException::class.java) { source("http://evil.example/b.apk").open(0L..9L) }

        assertTrue(error.final)
        assertEquals(1, asked.size)
    }
}
