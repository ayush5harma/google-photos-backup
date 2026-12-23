package com.photosbackup.domain

import java.net.URI
import java.net.URLDecoder
import java.util.Locale

object Policy {
    fun allowedGoogleUrl(value: String): Boolean =
        runCatching {
                val u = URI(value)
                u.scheme == "https" &&
                    u.userInfo == null &&
                    (u.port == -1 || u.port == 443) &&
                    u.host in
                        setOf(
                            "accounts.google.com",
                            "myaccount.google.com",
                            "www.google.com",
                            "accounts.youtube.com",
                        )
            }
            .getOrDefault(false)

    fun allowedGoogleResource(value: String): Boolean =
        runCatching {
                val u = URI(value)
                val host = u.host ?: return@runCatching false
                u.scheme == "https" &&
                    u.userInfo == null &&
                    (u.port == -1 || u.port == 443) &&
                    listOf(
                            "google.com",
                            "gstatic.com",
                            "googleusercontent.com",
                            "googleapis.com",
                            "youtube.com",
                        )
                        .any { host == it || host.endsWith(".$it") }
            }
            .getOrDefault(false)

    fun email(auth: String): String? =
        runCatching {
                auth
                    .split('&')
                    .map { it.split('=', limit = 2) }
                    .firstOrNull { it.size == 2 && it[0] == "Email" }
                    ?.get(1)
                    ?.let { URLDecoder.decode(it, "UTF-8") }
                    ?.takeIf { it.matches(Regex("""[^\s@]+@[^\s@]+\.[^\s@]+""")) }
            }
            .getOrNull()

    /**
     * The one spelling of an address that every alias of the account shares, the key of its
     * credential and records (the Mac's GoogleSignIn.normalizedEmail): case never matters, and
     * for Gmail neither do dots nor googlemail.com. Mistaking one account for two would upload
     * its library again and create its albums again.
     */
    fun accountKey(email: String): String {
        val lowered = email.lowercase(Locale.ROOT)
        val domain = lowered.substringAfterLast('@', "")
        if (domain != "gmail.com" && domain != "googlemail.com") return lowered
        return lowered.substringBeforeLast('@').replace(".", "") + "@gmail.com"
    }

    /** The bridge's answer to an add by id whose album Google does not have: an HTTP 404. */
    fun albumNotFound(kind: String, message: String) =
        kind !in setOf("auth", "network", "rate_limit") && Regex("\\b404 Client Error\\b").containsMatchIn(message)

    fun confirmed(eventType: String, mediaKey: String) =
        eventType == "item" && mediaKey.isNotBlank()
}
