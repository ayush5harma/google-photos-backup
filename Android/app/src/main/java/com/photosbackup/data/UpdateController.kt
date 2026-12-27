package com.photosbackup.data

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build
import android.os.SystemClock
import com.photosbackup.BuildConfig
import com.photosbackup.domain.DownloadResponse
import com.photosbackup.domain.DownloadSource
import com.photosbackup.domain.SegmentedDownload
import com.photosbackup.domain.UpdateAsset
import com.photosbackup.domain.UpdateCheck
import com.photosbackup.domain.UpdateChecker
import com.photosbackup.domain.UpdateDownload
import com.photosbackup.domain.UpdateException
import com.photosbackup.domain.UpdateFiles
import com.photosbackup.domain.UpdateOffer
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

sealed interface UpdateUi {
    data object Idle : UpdateUi

    data object Checking : UpdateUi

    data class UpToDate(val version: String) : UpdateUi

    data class Available(val version: String, val asset: UpdateAsset, val releasePage: String) :
        UpdateUi

    data class NotCheckable(val version: String, val releasePage: String) : UpdateUi

    /** [total] is 0 when neither GitHub's response nor its release list gave a size. */
    data class Downloading(val version: String, val bytes: Long, val total: Long) : UpdateUi

    data class Verifying(val version: String) : UpdateUi

    /** The APK matches its checksum and waits for the screen to hand it to Android. */
    data class Verified(val version: String) : UpdateUi

    /** Handed to Android; its own screen asks the person to confirm. */
    data class Installing(val version: String) : UpdateUi

    data class Failed(val message: String) : UpdateUi
}

/**
 * The update flow, kept in the process rather than in a screen so a rotation
 * does not cancel a download. Only the check starts by itself, when the app is
 * opened ([opened]); a download or an install takes the person's tap. The
 * download itself runs in [UpdateDownloadWorker], and [state] is what the
 * screens read throughout.
 */
object UpdateController {
    const val BACKUP_RUNNING = "Wait for the backup to finish, or stop it, then update."
    const val REPLICATE_RUNNING = "Wait for Replicate to finish, or stop it, then update."
    const val SIGN_IN_RUNNING = "Wait for the sign-in to finish, then update."
    internal const val FINISH_INSTALLING = "Open Photos Backup and tap Update to finish installing."
    private const val NOT_CONFIRMED = "The update was not confirmed, so nothing changed."
    private const val NOT_IN_BACKGROUND =
        "Android did not let the download run in the background. Tap Update to continue where it stopped."

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val mutable = MutableStateFlow<UpdateUi>(UpdateUi.Idle)
    val state: StateFlow<UpdateUi> = mutable.asStateFlow()
    /** The APK waiting for the screen, with the digest it has to have. */
    private var verified: Pair<File, String>? = null
    /** When the install session was committed, in time since boot; 0 before that. */
    @Volatile private var committedAt = 0L
    /** The download the person tapped, until its worker takes it; WorkManager keeps only the token. */
    private var job: Pair<String, UpdateUi.Available>? = null

    /** What the banner offers (2026-12-27), apart from [state], which follows the button and the download. */
    private val offered = MutableStateFlow(UpdateOffer())
    val offer: StateFlow<UpdateOffer> = offered.asStateFlow()
    private var watching: UpdateWatch? = null
    /** Set by the first opening in this process. */
    private var started = false

    @Synchronized
    private fun watch(app: Context) =
        watching
            ?: UpdateWatch(
                    fetch = { UpdateNetwork.get(UpdateChecker.RELEASES_URL) },
                    running = BuildConfig.VERSION_NAME,
                    settings = Store.get(app)::updateSettings,
                    save = Store.get(app)::recordUpdateCheck,
                )
                .also { watching = it }

    /** The app came to the front. Touches the offer only, never a download or install under way. */
    fun opened(context: Context) {
        val starting = !started
        started = true
        val app = context.applicationContext
        giveUpUnanswered(app)
        // Nothing uncaught may leave this scope: it would end the app.
        scope.launch {
            runCatching { sweep(app) }
            runCatching {
                val result = watch(app).onOpen(starting) ?: return@runCatching
                offered.update { it.after(Result.success(result), byButton = false) }
            }
        }
    }

    fun later() = offered.update { it.copy(later = true) }

    /** "Skip this version" also withdraws a press of the button's claim to show it. */
    fun skip(context: Context, version: String) {
        offered.update { it.copy(asked = "") }
        runCatching { Store.get(context.applicationContext).skipUpdate(version) }
    }

    /** The installer session waiting on the person's answer, so it can be dropped rather than left behind. */
    private var session: Int? = null

    private fun busy() =
        mutable.value.let {
            it is UpdateUi.Checking || it is UpdateUi.Downloading || it is UpdateUi.Verifying ||
                it is UpdateUi.Verified
        }

    /**
     * Drops an install the person never answered. Android may refuse to show its
     * confirm screen once the app is in the background; without this the state
     * would stay on Installing and Check for updates would stay switched off.
     */
    private fun abandonPending(context: Context) {
        val id = session ?: return
        session = null
        try {
            context.packageManager.packageInstaller.abandonSession(id)
        } catch (_: Exception) {
            // Already finished or already gone: nothing is left to drop.
        }
    }

    private fun files(context: Context) = UpdateFiles(File(context.cacheDir, "updates"))

    /** Drops leftovers older than a week, while nothing is using the folder. */
    @Synchronized
    private fun sweep(context: Context) {
        if (!busy() && mutable.value !is UpdateUi.Installing) files(context).sweep(System.currentTimeMillis())
    }

    /**
     * Leaving Android's confirm screen with Home sends no answer, and while one is awaited the
     * screen offers neither Update nor Check, and no automatic backup runs.
     */
    @Synchronized
    private fun giveUpUnanswered(context: Context) {
        if (mutable.value !is UpdateUi.Installing || !unanswered(committedAt, SystemClock.elapsedRealtime())) return
        abandonPending(context)
        finish(NOT_CONFIRMED)
    }

    /** A backup or the like started while the update downloaded: say why; the APK stays for later. */
    fun refuse(reason: String) = finish(reason)

    @Synchronized
    fun check(context: Context) {
        if (busy()) return
        val app = context.applicationContext
        // Checking again while an install waits on an answer starts over.
        abandonPending(app)
        mutable.value = UpdateUi.Checking
        scope.launch {
            mutable.value =
                try {
                    val answer = runCatching { watch(app).ask() }
                    offered.update { it.after(answer, byButton = true) }
                    val result = answer.getOrThrow()
                    // What was downloaded of this release stays; a check that failed removes nothing.
                    val found = result as? UpdateCheck.Available
                    runCatching { files(app).keepOnly(found?.version, found?.asset) }
                    when (result) {
                        is UpdateCheck.UpToDate -> UpdateUi.UpToDate(result.version)
                        is UpdateCheck.Available ->
                            UpdateUi.Available(result.version, result.asset, result.releasePage)
                        is UpdateCheck.NotCheckable ->
                            UpdateUi.NotCheckable(result.version, result.releasePage)
                    }
                } catch (error: UpdateException) {
                    UpdateUi.Failed(error.message ?: "The update check failed.")
                } catch (error: IOException) {
                    UpdateUi.Failed(UpdateNetwork.describe(error))
                } finally {
                    runCatching { files(app).sweep(System.currentTimeMillis()) }
                }
        }
    }

    /**
     * The person's tap on Update. An APK verified earlier and never installed is used as it is;
     * otherwise the download starts, or goes on from what an earlier try left.
     */
    @Synchronized
    fun download(context: Context, update: UpdateUi.Available) {
        if (busy()) return
        val total = update.asset.size.coerceAtLeast(0)
        mutable.value = UpdateUi.Downloading(update.version, 0, total)
        val app = context.applicationContext
        scope.launch {
            try {
                UpdateNotifications.cancelReady(app)
                val files = files(app)
                files.sweep(System.currentTimeMillis())
                if (files.apk(update.version).isFile) {
                    mutable.value = UpdateUi.Verifying(update.version)
                    val kept = files.verified(update.version, update.asset)
                    if (kept != null) return@launch ready(app, update, kept)
                }
                // Another release's leftovers go before this one's bytes arrive.
                files.keepOnly(update.version, update.asset)
                mutable.value =
                    UpdateUi.Downloading(update.version, files.resumableBytes(update.asset), total)
                val token = UUID.randomUUID().toString()
                synchronized(this@UpdateController) { job = token to update }
                UpdateDownloadWorker.start(app, token)
            } catch (error: Exception) {
                // Nothing uncaught may leave this scope: it would end the app.
                mutable.value = UpdateUi.Failed("The download could not be started.")
            }
        }
    }

    /** The download behind [token], once; null in a process that never saw the tap. */
    @Synchronized
    internal fun claim(token: String): UpdateUi.Available? =
        job?.takeIf { it.first == token }?.second?.also { job = null }

    /** The worker could not become a foreground job, so it does not download. */
    internal fun foregroundRefused() {
        mutable.value = UpdateUi.Failed(NOT_IN_BACKGROUND)
    }

    /** On the worker's thread, until the file is verified, the download fails or [stopped]. */
    internal fun runDownload(context: Context, update: UpdateUi.Available, stopped: () -> Boolean) {
        val files = files(context)
        val total = update.asset.size.coerceAtLeast(0)
        try {
            val apk =
                files.fetch(
                    SegmentedDownload(UpdateNetwork.source(update.asset.url)),
                    update.version,
                    update.asset,
                    stopped,
                    onProgress = { mutable.value = UpdateUi.Downloading(update.version, it, total) },
                    onVerifying = { mutable.value = UpdateUi.Verifying(update.version) },
                )
            ready(context, update, apk)
        } catch (error: Throwable) {
            // An Error too, such as no memory for a thread, or the state would stay Downloading.
            val message =
                when (error) {
                    is UpdateException -> error.message ?: "The download failed."
                    is IOException -> UpdateNetwork.describe(error)
                    else -> "The download failed."
                }
            mutable.value = UpdateUi.Failed(files.failure(message, update.asset))
        }
    }

    private fun ready(context: Context, update: UpdateUi.Available, apk: File) {
        val next = afterVerification(update.version, AppVisibility.visible)
        verified = if (next is UpdateUi.Verified) apk to update.asset.sha256 else null
        mutable.value = next
        // The person is elsewhere, and the download's own notification is about to go.
        if (next !is UpdateUi.Verified) UpdateNotifications.ready(context, update.version)
    }

    /**
     * Hands the verified APK to Android's installer. A session is used rather
     * than an ACTION_VIEW intent on a FileProvider address because only the
     * session reports why an install failed (a different signing key, for one),
     * and the file never leaves the app's own cache.
     */
    @Synchronized
    fun install(context: Context) {
        val current = mutable.value as? UpdateUi.Verified ?: return
        val (file, sha256) = verified ?: return
        committedAt = 0
        mutable.value = UpdateUi.Installing(current.version)
        val app = context.applicationContext
        scope.launch {
            try {
                val installer = app.packageManager.packageInstaller
                // Naming this package makes Android reject any APK that is not
                // Photos Backup, such as a release APK offered to a debug build.
                val params =
                    PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
                        .apply {
                            setAppPackageName(app.packageName)
                            setSize(file.length())
                        }
                val id = installer.createSession(params)
                session = id
                val refused = installer.openSession(id).use { session ->
                    val copied =
                        file.inputStream().use { input ->
                            session.openWrite("update.apk", 0, file.length()).use { out ->
                                UpdateDownload.copyAndHash(input, out).also { session.fsync(out) }
                            }
                        }
                    val result =
                        Intent(app, UpdateInstallReceiver::class.java).setPackage(app.packageName)
                    // The system adds the status extras, so the intent must be mutable
                    // from Android 12; it stays explicit, as Android 14 requires.
                    val flags =
                        PendingIntent.FLAG_UPDATE_CURRENT or
                            (if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0)
                    when {
                        // Hashed as it was copied: the file may have waited days since its check.
                        !copied.equals(sha256, ignoreCase = true) -> {
                            file.delete()
                            UpdateDownload.MISMATCH
                        }
                        // The person may have left during the copy, and Android shows no
                        // confirm screen to an app that is not in front.
                        !AppVisibility.visible -> FINISH_INSTALLING
                        else -> {
                            session.commit(PendingIntent.getBroadcast(app, id, result, flags).intentSender)
                            committedAt = SystemClock.elapsedRealtime()
                            null
                        }
                    }
                }
                if (refused != null) {
                    abandonPending(app)
                    finish(refused)
                }
            } catch (error: Exception) {
                // IOException and SecurityException are the documented ones; the
                // installer also throws IllegalStateException (no room for a
                // session, a session already sealed), and nothing uncaught may
                // leave this scope: it would end the app.
                abandonPending(app)
                finish("Android did not install the update: ${error.message ?: "it could not be handed over"}.")
            }
        }
    }

    /**
     * Whether an answer from the installer is still wanted. Dropping a session makes Android
     * report it as aborted, which must not replace what was said when it was dropped. In a
     * process started by the answer itself the state is Idle.
     */
    private fun awaitingInstall() =
        mutable.value.let { it is UpdateUi.Installing || it is UpdateUi.Idle }

    internal fun installStatus(context: Context, status: Int, message: String?) {
        if (status == PackageInstaller.STATUS_SUCCESS) {
            session = null
            UpdateNotifications.cancelReady(context)
            files(context).keepOnly(null, null)
            mutable.value = UpdateUi.Idle
            return
        }
        if (!awaitingInstall()) return
        finish(
            if (status == PackageInstaller.STATUS_FAILURE_ABORTED)
                NOT_CONFIRMED
            else
                "Android did not install the update: ${message?.takeIf { it.isNotBlank() } ?: "no reason was given"}"
        )
    }

    /** The confirm screen could not be shown: drop the session and say so, rather than wait for an answer that cannot come. */
    internal fun confirmNotShown(context: Context, id: Int) {
        if (!awaitingInstall()) return
        // The session may be from a process that has since ended.
        if (id >= 0) session = id
        abandonPending(context)
        finish(FINISH_INSTALLING)
    }

    /** The verified APK stays in the folder, so that Update installs it without downloading it again. */
    private fun finish(message: String) {
        session = null
        verified = null
        mutable.value = UpdateUi.Failed(message)
    }
}

/**
 * Where a verified download goes. In front, the screen hands it to Android. Behind, Verified
 * would count as an update under way and every automatic backup would be skipped until the
 * app was opened, so it ends here with the APK kept.
 */
internal fun afterVerification(version: String, visible: Boolean): UpdateUi =
    if (visible) UpdateUi.Verified(version) else UpdateUi.Failed(UpdateController.FINISH_INSTALLING)

/** Whether an install committed at [committedAt] has waited over a minute by [now]. */
internal fun unanswered(committedAt: Long, now: Long) = committedAt > 0 && now - committedAt > 60_000

internal object UpdateNetwork {
    private const val MAX_REDIRECTS = 5
    private const val LIST_CAP = 4 * 1024 * 1024

    fun get(url: String): String =
        open(url, "application/vnd.github+json").let { connection ->
            try {
                val out = java.io.ByteArrayOutputStream()
                connection.inputStream.use { input ->
                    val buffer = ByteArray(16 * 1024)
                    while (true) {
                        val n = input.read(buffer)
                        if (n < 0) break
                        out.write(buffer, 0, n)
                        if (out.size() > LIST_CAP) throw UpdateException("GitHub's answer was too large to read.")
                    }
                }
                out.toString(Charsets.UTF_8.name())
            } finally {
                connection.disconnect()
            }
        }

    /**
     * Opens [start] and follows redirects by hand, because the platform follows
     * a redirect from https to http without asking. GitHub serves release files
     * from its own storage host, so any https host is allowed after the first
     * hop; the checksum is what makes the bytes trustworthy.
     */
    fun open(
        start: String,
        accept: String,
        headers: Map<String, String> = emptyMap(),
        connect: (URL) -> HttpURLConnection = ::connection,
    ): HttpURLConnection {
        var url = URL(start)
        repeat(MAX_REDIRECTS + 1) {
            if (url.protocol != "https")
                throw UpdateException("GitHub sent the download to an address that is not secure.", final = true)
            val connection = connect(url)
            connection.instanceFollowRedirects = false
            // 2026-12-27: of the four addresses of GitHub's download host, one never
            // connected from the owner's link and a second failed now and then, while
            // the others connected in 0.03 to 1.0 s. Android tries the next address
            // after this timeout, so a dead one costs 6 s where it cost 20.
            connection.connectTimeout = 6_000
            connection.readTimeout = 30_000
            connection.setRequestProperty("Accept", accept)
            connection.setRequestProperty("User-Agent", "PhotosBackup-Android/${BuildConfig.VERSION_NAME}")
            headers.forEach(connection::setRequestProperty)
            val code = connection.responseCode
            when (code) {
                200, 206 -> return connection
                301, 302, 303, 307, 308 -> {
                    val location = connection.getHeaderField("Location")
                    connection.disconnect()
                    url = URL(url, location ?: throw UpdateException("GitHub sent an empty redirect.", final = true))
                }
                403, 429 -> {
                    connection.disconnect()
                    throw UpdateException("GitHub is limiting requests right now. Try again in a few minutes.", final = true)
                }
                else -> {
                    connection.disconnect()
                    throw UpdateException("GitHub answered with error $code.", final = code < 500)
                }
            }
        }
        throw UpdateException("GitHub redirected too many times.", final = true)
    }

    private fun connection(url: URL) = url.openConnection() as HttpURLConnection

    /**
     * The asset at [url], whole or in part. Every request starts at that address and follows the
     * redirect afresh, so the storage host's signed address never goes stale between tries.
     */
    fun source(url: String, connect: (URL) -> HttpURLConnection = ::connection) = DownloadSource { range ->
        // Ranges count the bytes as sent, so they must not be sent compressed.
        val headers =
            if (range == null) emptyMap()
            else mapOf("Range" to "bytes=${range.first}-${range.last}", "Accept-Encoding" to "identity")
        val connection = open(url, "application/octet-stream", headers, connect)
        try {
            DownloadResponse(
                connection.responseCode,
                connection.getHeaderField("Content-Range"),
                connection.contentLengthLong,
                connection.inputStream,
                // Disconnecting, unlike closing the stream, may be done from another thread.
                connection::disconnect,
            )
        } catch (error: IOException) {
            connection.disconnect()
            throw error
        }
    }

    fun describe(error: IOException) =
        when (error) {
            is java.net.UnknownHostException,
            is java.net.SocketTimeoutException,
            is java.net.ConnectException -> "Could not reach GitHub. Check the connection and try again."
            else -> "The update could not be downloaded: ${error.message ?: "connection problem"}."
        }
}
