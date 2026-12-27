package com.photosbackup.data

import android.content.Context
import android.net.Uri
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import com.photosbackup.domain.AutomaticSettings
import com.photosbackup.domain.Policy
import com.photosbackup.domain.UpdateSettings
import java.io.File
import java.security.KeyStore
import java.util.UUID
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.update

class Store internal constructor(
    files: (String) -> DurableFile,
    key: () -> SecretKey,
    /** The names of the private files there are. */
    names: () -> List<String>,
    private val displayName: (Uri) -> String = { "Selected media" },
    /** Drops what Replicate keeps about an account and each of the others. */
    private val untitleReplicate: (String, List<String>) -> Unit = { _, _ -> },
) {
    private val file = files("queue.json")
    private val vault = CredentialVault(files, key)
    val state = MutableStateFlow(BackupState())
    /** There is a queue file and it could not be read. */
    private var unreadable = false

    init {
        runCatching { QueueCodec.decode(String(file.read())) }
            .onSuccess {
                state.value = it
                deleteStrayCredentials(names())
            }
            .onFailure { unreadable = names().any { it.startsWith("queue.json") } }
    }

    /**
     * A process killed during a sign-in can leave a credential file the queue never named (or
     * one it no longer names), which "Remove account" could then never reach. Only done once
     * the queue has been read: without it, every file would look unnamed.
     */
    private fun deleteStrayCredentials(names: List<String>) {
        val named = state.value.accounts.map { it.credential }.toSet()
        names
            .map { it.removeSuffix(".new").removeSuffix(".bak") }
            .filter { it.startsWith("account") && it.endsWith(".enc") && it !in named }
            .forEach(vault::delete)
    }

    @Synchronized
    fun update(change: (BackupState) -> BackupState) {
        val next = change(state.value)
        val bytes = QueueCodec.encode(next).toByteArray()
        try {
            persist(next, bytes)
        } catch (e: Exception) {
            state.value =
                state.value.copy(
                    running = false,
                    notice = "Could not save backup state. Free device storage and retry.",
                )
            throw e
        }
    }

    private fun persist(next: BackupState, bytes: ByteArray) {
        file.write(bytes)
        check(file.read().contentEquals(bytes)) { "Queue was not persisted" }
        state.value = next
        unreadable = false
    }

    /**
     * Writes what is kept about update checks (2026-12-27). Never over a queue that could not be
     * read: that would replace it with an empty one, and the next start would then delete the
     * credential files that one no longer names. And quietly: a failed write throws without the
     * notice, or the end of a run, that [update] gives one.
     */
    @Synchronized
    fun recordUpdateCheck(change: (UpdateSettings) -> UpdateSettings) {
        check(!unreadable) { "The queue could not be read" }
        val next = state.value.copy(updates = change(state.value.updates))
        persist(next, QueueCodec.encode(next).toByteArray())
    }

    /** With a queue that could not be read nothing can be recorded, so nothing is asked by itself. */
    @Synchronized
    fun updateSettings(): UpdateSettings =
        state.value.updates.let { if (unreadable) it.copy(automatic = false) else it }

    /**
     * The person's switches and schedule. Never over a queue that could not be read, as
     * [recordUpdateCheck] (2026-12-27), and saying so. The time aimed at under another
     * schedule, or before the switch went off, is forgotten.
     */
    @Synchronized
    fun chooseAutomatic(settings: AutomaticSettings) {
        if (unreadable) {
            // In memory only: keeping the notice would write over that queue.
            state.value = state.value.copy(notice = "Could not read backup state, so the change was not saved.")
            error("The queue could not be read")
        }
        update {
            val forget = !settings.enabled || settings.schedule != it.automatic.schedule
            it.copy(automatic = settings, marks = if (forget) it.marks.copy(dueAt = 0) else it.marks)
        }
    }

    fun skipUpdate(version: String) = recordUpdateCheck { it.copy(skipped = version) }

    fun checkUpdatesAutomatically(on: Boolean) = recordUpdateCheck { it.copy(automatic = on) }

    @Synchronized
    fun auth(generation: String, account: String): String {
        require(state.value.generation == generation)
        val known = requireNotNull(state.value.account(account))
        return vault.read(known.credential, known.id)
    }

    @Synchronized
    fun beginConnection(): Boolean {
        if (state.value.running || state.value.working || state.value.connecting) return false
        state.value = state.value.copy(connecting = true)
        return true
    }

    @Synchronized
    fun endConnection() {
        state.value = state.value.copy(connecting = false)
    }

    suspend fun connectValidated(auth: String, validate: suspend (String) -> Boolean): Account {
        check(beginConnection()) { "Another account operation or backup is running" }
        try {
            require(validate(auth)) { "Google Photos did not accept the account" }
            return kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) { connect(auth) }
        } finally {
            endConnection()
        }
    }

    /** Adds the account the credential names, or signs it in again. */
    @Synchronized
    fun connect(auth: String): Account {
        require(!state.value.running && !state.value.working) {
            "Wait for backup to finish before connecting"
        }
        val email = Policy.email(auth) ?: error("Credential must include an account email")
        val id = Policy.accountKey(email)
        val known = state.value.account(id)
        // A file of its own: the one in use stays whole until the queue names this one.
        val name = "account-${UUID.randomUUID()}.enc"
        try {
            vault.write(name, id, auth)
            update {
                it.signedIn(email, name)
                    .copy(
                        running = false,
                        connecting = false,
                        notice =
                            when {
                                known != null -> "Signed in to ${known.email} again"
                                it.accounts.isEmpty() -> "Connected to Google Photos"
                                else -> "Added $email. Turn on Include in backups when you're ready."
                            },
                        generation = UUID.randomUUID().toString(),
                    )
            }
        } catch (e: Exception) {
            if (state.value.accounts.none { it.credential == name }) vault.delete(name)
            throw e
        }
        known?.let { vault.delete(it.credential) }
        return state.value.account(id)!!
    }

    @Synchronized
    fun include(account: String, included: Boolean) {
        require(!state.value.running && !state.value.working && !state.value.connecting)
        update { it.including(account, included) }
    }

    /** The credential first: a removal that cannot finish never leaves it behind. */
    @Synchronized
    fun remove(account: String) {
        require(!state.value.running && !state.value.working && !state.value.connecting)
        val known = state.value.account(account) ?: return
        vault.delete(known.credential)
        // Before the queue forgets the account, which is what names the pairs: a removal that
        // could not clear their titles leaves the account listed, to be removed again.
        untitleReplicate(account, state.value.accounts.map { it.id } - account)
        update {
            it.removing(account)
                .copy(notice = "Removed ${known.email}", generation = UUID.randomUUID().toString())
        }
    }

    /** Marks a run as started and freezes what it covers; null when none can start. */
    @Synchronized
    fun beginRun(): BackupState? {
        val current = state.value
        if (current.running || current.working || current.connecting || current.accounts.isEmpty())
            return null
        if (current.included.isEmpty()) {
            update { it.copy(notice = "No account is included in backups. Turn one on in Settings.") }
            return null
        }
        val selection = current.items.filter(current::isPending).map { it.id }
        if (selection.isEmpty()) return null
        update {
            it.copy(running = true, selection = selection, notice = "Waiting for a network connection…")
        }
        return state.value
    }

    /** Set by the worker from start to exit: accounts do not change under a live request. */
    @Synchronized
    fun working(working: Boolean) {
        state.value = state.value.copy(working = working)
    }

    /**
     * [working] for a backup; false while Replicate or another backup worker has the accounts,
     * and the worker retries.
     */
    @Synchronized
    fun beginWork(): Boolean {
        if (state.value.replicating || state.value.working) return false
        state.value = state.value.copy(working = true)
        return true
    }

    /**
     * A backup is about to change, or has changed, what an account holds, which makes a reviewed
     * Replicate plan stale. Not at the start of a run: one that only fails to read a file writes
     * nothing, and an automatic one may do that every hour.
     *
     * Under the lock [update] holds across its disk write: an update reads the state, writes the
     * file and then puts its own copy back, which would drop a count added in between.
     */
    @Synchronized
    fun remoteWrite() {
        state.value = state.value.copy(backupRuns = state.value.backupRuns + 1)
    }

    /**
     * [beginRun] and [beginWork] in one step for a run nobody is watching, over what [accounts]
     * still lack. Null, with nothing changed, when anything else is using the accounts or there is
     * nothing to do.
     */
    @Synchronized
    fun beginAutomaticRun(accounts: List<String>): BackupState? {
        val current = state.value
        if (current.running || current.working || current.connecting || current.replicating) return null
        val selection = current.items.filter { item -> accounts.any(item::actionable) }.map { it.id }
        if (selection.isEmpty()) return null
        update { it.copy(running = true, selection = selection, notice = "Preparing selected media…") }
        state.value = state.value.copy(working = true)
        return state.value
    }

    /** Remembered so automatic runs leave the account alone until it signs in again. */
    @Synchronized
    fun signInRefused(generation: String, account: String) =
        updateFor(generation) { s ->
            s.copy(accounts = s.accounts.map { if (it.id == account) it.copy(signInNeeded = true) else it })
        }

    /** A request of this sign-in went through. */
    @Synchronized
    fun signInAccepted(generation: String, account: String) {
        if (state.value.account(account)?.signInNeeded != true) return
        updateFor(generation) { s ->
            s.copy(accounts = s.accounts.map { if (it.id == account) it.copy(signInNeeded = false) else it })
        }
    }

    @Synchronized
    fun mark(change: (AutomaticMarks) -> AutomaticMarks) {
        val next = change(state.value.marks)
        if (next != state.value.marks) update { it.copy(marks = next) }
    }

    /** "Add Them": the held photos go into the album with the next run. */
    fun addHeld(account: String, folderId: String) = decideHeld(account, folderId, ItemRecord.APPROVED, "Pending album")

    /** "Skip": they are never sent to the album; photos added to the folder later still go in. */
    fun skipHeld(account: String, folderId: String) = decideHeld(account, folderId, ItemRecord.SKIPPED, "Skipped")

    private fun decideHeld(account: String, folderId: String, hold: String, membership: String) =
        update { state ->
            val held =
                state.items
                    .filter { it.folderId == folderId && it.record(account).albumHold == ItemRecord.HELD }
                    .map { it.id }
                    .toSet()
            state.withRecords(account, held) { it.copy(albumHold = hold, membership = membership) }
        }

    fun removeItem(id: String) = update { it.withoutItem(id) }

    fun stopWatching(folder: String) =
        update { s -> s.copy(folders = s.folders.filterNot { it.id == folder }) }

    /** Takes the accounts for a Replicate run; false while anything else is using them. */
    @Synchronized
    fun beginReplicate(): Boolean {
        val current = state.value
        if (current.running || current.working || current.connecting || current.replicating) return false
        state.value = current.copy(replicating = true, working = true)
        return true
    }

    @Synchronized
    fun endReplicate() {
        if (state.value.replicating) state.value = state.value.copy(replicating = false, working = false)
    }

    @Synchronized
    fun replicateFrom(account: String) {
        require(!state.value.replicating)
        update { it.copy(replicateReference = account) }
    }

    @Synchronized
    fun replicateTo(account: String, on: Boolean) {
        require(!state.value.replicating)
        update { it.copy(replicateOff = if (on) it.replicateOff - account else it.replicateOff + account) }
    }

    fun add(uris: List<Uri>) {
        val added =
            uris.map { uri -> MediaItem(UUID.randomUUID().toString(), uri.toString(), displayName(uri)) }
        update { s ->
            s.copy(
                items = s.items + added.filter { a -> s.items.none { it.uri == a.uri } },
                notice = "${added.size} selected. Start when you're ready.",
            )
        }
    }

    /** [BackupState.withFolder], saying on screen what a folder added by hand now lists. */
    fun replaceFolderFor(
        generation: String,
        folder: DeviceFolder,
        media: List<DeviceMedia>,
        byPerson: Boolean = true,
        /** [DeviceLibrary.version] as the folder was listed. */
        version: String = "",
        /** See [BackupState.withFolder]. */
        knownOnly: Boolean = false,
    ) {
        updateFor(generation) { state ->
            val next = state.withMediaVersion(version).withFolder(folder, media, byPerson, knownOnly)
            if (!byPerson) next
            else {
                val then =
                    if (state.automatic.enabled) "Automatic backups include them and new ones."
                    else "Review before backup."
                next.copy(notice = "${media.size} currently accessible items in ${folder.name}. $then")
            }
        }
    }

    /** This is deliberately user initiated after they inspect Google Photos. It never guesses
     * whether an interrupted name-based request created an album. */
    fun confirmAlbumCreateRetry(account: String, folder: String): Boolean {
        var changed = false
        update { state ->
            val next = state.retryingAlbum(account, folder) ?: return@update state
            changed = true
            next.copy(notice = "Album retry confirmed. It may create another album with this name.")
        }
        return changed
    }

    /**
     * The person looked in Google Photos and the album is there: the same id is asked again.
     * False when the folder has no refused album.
     */
    fun tryAlbumAgain(account: String, folder: String): Boolean {
        var changed = false
        update { state ->
            val next = state.retryingSameAlbum(account, folder) ?: return@update state
            changed = true
            next.copy(notice = "The next backup tries the same album again.")
        }
        return changed
    }

    /** Saved before a create by name, so that one Google never answered is not repeated blindly. */
    fun albumAsked(generation: String, account: String, folder: String) =
        updateFor(generation) { it.withAlbum(FolderAlbum(account, folder)) }

    /**
     * Google put [ids] in the album [id], which is the folder's from now on. A photo that has
     * moved to another folder since it was asked for keeps nothing of the answer.
     */
    fun albumAdded(generation: String, account: String, folder: String, id: String, ids: Set<String>) =
        updateFor(generation) { s ->
            s.withAlbum(FolderAlbum(account, folder, id))
                .withRecords(account, s.stillIn(folder, ids)) { it.copy(albumId = id, membership = "Added") }
        }

    /** An album add said Google does not have these keys: see [ItemRecord.refusedByAlbum]. */
    fun keysRefused(generation: String, account: String, keys: Set<String>, unopened: Set<String>) =
        updateFor(generation) { s ->
            s.copy(items = s.items.map { item ->
                if (!item.needsAlbum(account) || item.record(account).key !in keys) item
                else {
                    // Without a file to send, forgetting the key would lose all that says
                    // Google ever had the photo.
                    val canSend = !item.gone && item.was.isEmpty() && item.id !in unopened
                    item.with(account) { it.refusedByAlbum(canSend) }
                }
            })
        }

    /** The person asks for a photo an album would not take to be tried again. */
    fun retryRefused(account: String, id: String) = update { s ->
        if (s.items.none { it.id == id && it.record(account).notAccepted }) s
        else s.withRecords(account, setOf(id)) { it.copy(notAccepted = false, lost = 0, membership = "Pending album") }
    }

    /** A create by name found every photo gone from Google, so it made no album to ask about. */
    fun nothingCreated(generation: String, account: String, folder: String) =
        updateFor(generation) {
            if (it.album(account, folder)?.id?.isBlank() == true) it.withoutAlbum(account, folder) else it
        }

    /** Google does not have the album [id]: the folder waits for the person, with [ids]. */
    fun albumGone(generation: String, account: String, folder: String, id: String, ids: Set<String>) =
        updateFor(generation) { s ->
            val next = s.withRecords(account, s.stillIn(folder, ids)) { it.copy(membership = ItemRecord.ALBUM_GONE) }
            if (s.album(account, folder)?.id != id) next else next.withAlbum(FolderAlbum(account, folder, id, gone = true))
        }

    @Synchronized
    fun updateFor(generation: String, change: (BackupState) -> BackupState) {
        if (state.value.generation == generation) update(change)
    }

    /** Changes what [account] has of [ids]; nothing is recorded for an account that is gone. */
    fun updateRecords(
        generation: String,
        account: String,
        ids: Set<String>,
        change: (ItemRecord) -> ItemRecord,
    ) = updateFor(generation) { it.withRecords(account, ids, change) }

    /** For what the screen shows but a restart need not keep (upload progress): update writes
     * and reads back the whole queue, and with several uploads at once progress arrives many
     * times a second. The next update persists whatever this left in the state.
     *
     * Lock-free, so it never waits behind update's disk write: a compare-and-set that retries
     * on a state update set meanwhile, so it never undoes a persisted change. An update running
     * across it may drop this change, which costs one progress refresh. */
    fun showFor(generation: String, change: (BackupState) -> BackupState) {
        state.update { if (it.generation == generation) change(it) else it }
    }

    companion object {
        @Volatile private var instance: Store? = null

        fun get(c: Context): Store =
            instance
                ?: synchronized(this) {
                    instance ?: open(c.applicationContext).also { instance = it }
                }

        private fun open(context: Context) =
            Store(
                { name -> AtomicDurableFile(File(context.noBackupFilesDir, name)) },
                ::keystoreKey,
                { context.noBackupFilesDir.list().orEmpty().toList() },
                displayName = { uri ->
                    var name = "Selected media"
                    context.contentResolver
                        .query(
                            uri,
                            arrayOf(android.provider.OpenableColumns.DISPLAY_NAME),
                            null,
                            null,
                            null,
                        )
                        ?.use { if (it.moveToFirst()) name = it.getString(0) }
                    name
                },
                untitleReplicate =
                    ReplicateStore(context.noBackupFilesDir, context.cacheDir)::untitleLedgers,
            )
    }
}

/** The key every credential file is sealed with; it never leaves the Android Keystore. */
private fun keystoreKey(): SecretKey {
    val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    return (ks.getKey("photos-backup", null) as? SecretKey)
        ?: KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
            .apply {
                init(
                    KeyGenParameterSpec.Builder(
                            "photos-backup",
                            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
                        )
                        .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                        .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                        .build()
                )
            }
            .generateKey()
}
