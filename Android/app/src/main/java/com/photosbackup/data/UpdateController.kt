package com.photosbackup.data

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build
import com.photosbackup.BuildConfig
import com.photosbackup.domain.UpdateAsset
import com.photosbackup.domain.UpdateCheck
import com.photosbackup.domain.UpdateChecker
import com.photosbackup.domain.UpdateDownload
import com.photosbackup.domain.UpdateException
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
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
 * opened ([opened]); a download or an install takes the person's tap.
 */
object UpdateController {
    const val BACKUP_RUNNING = "Wait for the backup to finish, or stop it, then update."
    const val REPLICATE_RUNNING = "Wait for Replicate to finish, or stop it, then update."
    const val SIGN_IN_RUNNING = "Wait for the sign-in to finish, then update."

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val mutable = MutableStateFlow<UpdateUi>(UpdateUi.Idle)
    val state: StateFlow<UpdateUi> = mutable.asStateFlow()
    private var verified: File? = null

    /** What the banner offers (2026-12-27), apart from [state], which follows the button and the download. */
    data class Offer(
        val release: UpdateCheck.Newer? = null,
        /** "Later", until the app is next opened. */
        val later: Boolean = false,
        /** The version a press of the button found: shown even if skipped. */
        val asked: String = "",
    )

    private val offered = MutableStateFlow(Offer())
    val offer: StateFlow<Offer> = offered.asStateFlow()
    private var watching: UpdateWatch? = null

    @Synchronized
    private fun watch(app: Context) =
        watching
            ?: UpdateWatch(
                    fetch = { UpdateNetwork.get(UpdateChecker.RELEASES_URL) },
                    running = BuildConfig.VERSION_NAME,
                    settings = { Store.get(app).state.value.updates },
                    save = Store.get(app)::recordUpdateCheck,
                    answer = AtomicDurableFile(File(app.noBackupFilesDir, "update-releases.json")),
                )
                .also { watching = it }

    /** The app came to the front. Touches the offer only, never a download or install under way. */
    fun opened(context: Context) {
        offered.update { it.copy(later = false) }
        val app = context.applicationContext
        scope.launch {
            // Nothing uncaught may leave this scope: it would end the app.
            runCatching {
                val watch = watch(app)
                if (offered.value.release == null) watch.remembered()?.let(::learn)
                watch.onOpen()?.let(::learn)
            }
        }
    }

    private fun learn(result: UpdateCheck) = offered.update { it.copy(release = result as? UpdateCheck.Newer) }

    fun later() = offered.update { it.copy(later = true) }

    /** "Skip this version" also withdraws a press of the button's claim to show it. */
    fun skip(context: Context, version: String) {
        offered.update { it.copy(asked = "") }
        runCatching {
            Store.get(context.applicationContext).update { it.copy(updates = it.updates.copy(skipped = version)) }
        }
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

    private fun updatesDir(context: Context) = File(context.cacheDir, "updates")

    /** The backup started while the update downloaded: drop the file and say why. */
    fun refuse(context: Context, reason: String) = finish(context.applicationContext, reason)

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
                    val result = watch(app).ask()
                    val release = result as? UpdateCheck.Newer
                    offered.value = Offer(release, asked = release?.version.orEmpty())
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
                    // Nothing downloaded earlier is needed once a new check runs.
                    updatesDir(app).deleteRecursively()
                }
        }
    }

    @Synchronized
    fun download(context: Context, update: UpdateUi.Available) {
        if (busy()) return
        mutable.value = UpdateUi.Downloading(update.version, 0, update.asset.size.coerceAtLeast(0))
        val app = context.applicationContext
        scope.launch {
            val dir = updatesDir(app)
            dir.deleteRecursively()
            dir.mkdirs()
            // Only a file that passed the checksum gets the .apk name.
            val part = File(dir, "download.part")
            val apk = File(dir, "Photos-Backup-${update.version}-Android.apk")
            try {
                val connection = UpdateNetwork.open(update.asset.url, "application/octet-stream")
                try {
                    val advertised = connection.contentLengthLong
                    if (advertised > UpdateDownload.SIZE_CAP)
                        throw UpdateException("The update is larger than this app accepts.")
                    val total = if (advertised > 0) advertised else update.asset.size.coerceAtLeast(0)
                    connection.inputStream.use { input ->
                        UpdateDownload.store(
                            input,
                            part,
                            update.asset.sha256,
                            onProgress = { mutable.value = UpdateUi.Downloading(update.version, it, total) },
                            onVerifying = { mutable.value = UpdateUi.Verifying(update.version) },
                        )
                    }
                } finally {
                    connection.disconnect()
                }
                if (!part.renameTo(apk)) throw IOException("The update could not be saved.")
                verified = apk
                mutable.value = UpdateUi.Verified(update.version)
            } catch (error: UpdateException) {
                dir.deleteRecursively()
                mutable.value = UpdateUi.Failed(error.message ?: "The download failed.")
            } catch (error: IOException) {
                dir.deleteRecursively()
                mutable.value = UpdateUi.Failed(UpdateNetwork.describe(error))
            }
        }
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
        val file = verified ?: return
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
                installer.openSession(id).use { session ->
                    file.inputStream().use { input ->
                        session.openWrite("update.apk", 0, file.length()).use { out ->
                            input.copyTo(out)
                            session.fsync(out)
                        }
                    }
                    val result =
                        Intent(app, UpdateInstallReceiver::class.java).setPackage(app.packageName)
                    // The system adds the status extras, so the intent must be mutable
                    // from Android 12; it stays explicit, as Android 14 requires.
                    val flags =
                        PendingIntent.FLAG_UPDATE_CURRENT or
                            (if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0)
                    session.commit(PendingIntent.getBroadcast(app, id, result, flags).intentSender)
                }
            } catch (error: Exception) {
                // IOException and SecurityException are the documented ones; the
                // installer also throws IllegalStateException (no room for a
                // session, a session already sealed), and nothing uncaught may
                // leave this scope: it would end the app.
                abandonPending(app)
                finish(app, "Android did not install the update: ${error.message ?: "it could not be handed over"}.")
            }
        }
    }

    internal fun installStatus(context: Context, status: Int, message: String?) {
        when (status) {
            PackageInstaller.STATUS_SUCCESS -> {
                session = null
                updatesDir(context).deleteRecursively()
                mutable.value = UpdateUi.Idle
            }
            PackageInstaller.STATUS_FAILURE_ABORTED ->
                finish(context, "The update was not confirmed, so nothing changed.")
            else ->
                finish(
                    context,
                    "Android did not install the update: ${message?.takeIf { it.isNotBlank() } ?: "no reason was given"}",
                )
        }
    }

    /** The confirm screen could not be shown: drop the session and say so, rather than wait for an answer that cannot come. */
    internal fun confirmNotShown(context: Context) {
        abandonPending(context)
        finish(context, "Android could not show its install screen. Keep Photos Backup open and try again.")
    }

    private fun finish(context: Context, message: String) {
        session = null
        verified = null
        updatesDir(context).deleteRecursively()
        mutable.value = UpdateUi.Failed(message)
    }
}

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
    fun open(start: String, accept: String): HttpURLConnection {
        var url = URL(start)
        repeat(MAX_REDIRECTS + 1) {
            if (url.protocol != "https") throw UpdateException("GitHub sent the download to an address that is not secure.")
            val connection = url.openConnection() as HttpURLConnection
            connection.instanceFollowRedirects = false
            connection.connectTimeout = 20_000
            connection.readTimeout = 30_000
            connection.setRequestProperty("Accept", accept)
            connection.setRequestProperty("User-Agent", "PhotosBackup-Android/${BuildConfig.VERSION_NAME}")
            val code = connection.responseCode
            when (code) {
                200 -> return connection
                301, 302, 303, 307, 308 -> {
                    val location = connection.getHeaderField("Location")
                    connection.disconnect()
                    url = URL(url, location ?: throw UpdateException("GitHub sent an empty redirect."))
                }
                403, 429 -> {
                    connection.disconnect()
                    throw UpdateException("GitHub is limiting requests right now. Try again in a few minutes.")
                }
                else -> {
                    connection.disconnect()
                    throw UpdateException("GitHub answered with error $code.")
                }
            }
        }
        throw UpdateException("GitHub redirected too many times.")
    }

    fun describe(error: IOException) =
        when (error) {
            is java.net.UnknownHostException,
            is java.net.SocketTimeoutException,
            is java.net.ConnectException -> "Could not reach GitHub. Check the connection and try again."
            else -> "The update could not be downloaded: ${error.message ?: "connection problem"}."
        }
}
