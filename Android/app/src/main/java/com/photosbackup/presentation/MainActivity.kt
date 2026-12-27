package com.photosbackup.presentation

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.work.WorkManager
import com.photosbackup.BuildConfig
import com.photosbackup.R
import com.photosbackup.data.*
import com.photosbackup.domain.UploadParallelism
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
fun BackupTheme(content: @Composable () -> Unit) {
    MaterialTheme(
        colorScheme =
            if (isSystemInDarkTheme())
                darkColorScheme(
                    primary = Color(0xFFA8CCFF),
                    secondary = Color(0xFFA7D9C1),
                    background = Color(0xFF10151E),
                    surface = Color(0xFF151C27),
                )
            else
                lightColorScheme(
                    primary = Color(0xFF245DAB),
                    secondary = Color(0xFF256C51),
                    background = Color(0xFFF7F9FD),
                    surface = Color.White,
                ),
        content = content,
    )
}

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        // Opening the app is a chance to back up, as on the Mac and iPhone; a rotation is not.
        if (savedInstanceState == null) AutomaticSchedule.triggerLater(this)
        setContent { BackupTheme { App() } }
    }

    override fun onStart() {
        super.onStart()
        // Android counts a day's foreground service time again once the app is opened.
        val store = Store.get(this)
        if (store.state.value.marks.foregroundRefusedAt > 0)
            runCatching { store.mark { it.copy(foregroundRefusedAt = 0) } }
    }

    @Composable
    private fun App() {
        val store = remember { Store.get(this) }
        val state by store.state.collectAsStateWithLifecycle()
        var tab by remember { mutableIntStateOf(0) }
        var advanced by remember { mutableStateOf(false) }
        var secret by remember { mutableStateOf("") }
        var validating by remember { mutableStateOf(false) }
        var folders by remember { mutableStateOf<List<DeviceFolder>>(emptyList()) }
        var showFolders by remember { mutableStateOf(false) }
        var loadingFolders by remember { mutableStateOf(false) }
        var albumRecovery by remember { mutableStateOf<Pair<Account, MediaItem>?>(null) }
        DisposableEffect(advanced) {
            if (advanced) window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
            else window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
            onDispose { window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE) }
        }
        val scope = rememberCoroutineScope()
        val work by
            WorkManager.getInstance(this)
                .getWorkInfosForUniqueWorkLiveData("backup")
                .observeAsStateCompat()
        val backingUp = state.running || work?.any { !it.state.isFinished } == true
        val busy = backingUp || state.working || state.connecting || validating
        val replicate = remember { Replicate.controller(this) }
        val replicating by replicate.screen.collectAsStateWithLifecycle()
        val updates = rememberUpdates(backingUp, state.replicating, state.connecting || validating)
        // A plan made before an account change or a backup is not shown.
        LaunchedEffect(state.generation, state.backupRuns) { withContext(Dispatchers.IO) { replicate.dropStale() } }
        fun signIn(expected: Account? = null) {
            startActivity(
                Intent(this@MainActivity, SignInActivity::class.java)
                    .putExtra(SignInActivity.EXPECTED_EMAIL, expected?.email)
            )
        }
        val notificationPermission =
            rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {}
        fun refreshFolders() {
            loadingFolders = true
            scope.launch(Dispatchers.IO) {
                val result = runCatching { DeviceLibrary(this@MainActivity).folders() }
                withContext(Dispatchers.Main) {
                    loadingFolders = false
                    result.onSuccess { folders = it; showFolders = true }
                        .onFailure { store.update { state -> state.copy(notice = "Could not read accessible device folders.") } }
                }
            }
        }
        /** A run's progress is its notification once the app is left. */
        fun askToNotify() {
            if (
                Build.VERSION.SDK_INT >= 33 &&
                    checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                        PackageManager.PERMISSION_GRANTED
            )
                notificationPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
        val libraryPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { refreshFolders() }
        val mediaAccess = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
            AutomaticSchedule.triggerLater(this@MainActivity, fromPerson = true)
        }
        fun mediaPermissions() =
            when {
                Build.VERSION.SDK_INT >= 34 -> arrayOf(
                    Manifest.permission.READ_MEDIA_IMAGES,
                    Manifest.permission.READ_MEDIA_VIDEO,
                    Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED,
                )
                Build.VERSION.SDK_INT >= 33 -> arrayOf(
                    Manifest.permission.READ_MEDIA_IMAGES,
                    Manifest.permission.READ_MEDIA_VIDEO,
                )
                else -> arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)
            }
        val picker =
            rememberLauncherForActivityResult(
                ActivityResultContracts.PickMultipleVisualMedia(100)
            ) { uris ->
                scope.launch(Dispatchers.IO) {
                    runCatching {
                            uris.forEach {
                                contentResolver.takePersistableUriPermission(
                                    it,
                                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
                                )
                            }
                            store.add(uris)
                        }
                        .onFailure {
                            store.update {
                                it.copy(
                                    notice =
                                        "Could not keep access to those items. Select them again."
                                )
                            }
                        }
                }
            }
        Scaffold(
            modifier = Modifier.imePadding(),
            contentWindowInsets = WindowInsets.safeDrawing,
            containerColor = MaterialTheme.colorScheme.background,
            topBar = { UpdateBanner(updates, state.updates) },
            bottomBar = {
                // The page runs behind the pill, and scrolling a focused field into view
                // stops at the page's edge, which is under it. With the keyboard up the pill
                // goes, so the field being typed in (the sign-in data, for one) stays in sight.
                val typing = WindowInsets.ime.getBottom(LocalDensity.current) > 0
                if (!typing) {
                    PillNavigation(
                        listOf(
                            PillTab("Backup", Icons.Rounded.CloudUpload),
                            PillTab("Activity", Icons.Rounded.History),
                            PillTab("Replicate", Icons.Rounded.SyncAlt),
                            PillTab("Settings", Icons.Rounded.Settings),
                        ),
                        selected = tab,
                        onSelect = { tab = it },
                    )
                }
            },
        ) { padding ->
            // The pill floats: the page scrolls behind it, and the room it takes is left at
            // the end of the content instead of being cut off the list.
            val direction = LocalLayoutDirection.current
            LazyColumn(
                Modifier.fillMaxSize()
                    .padding(
                        start = padding.calculateStartPadding(direction),
                        top = padding.calculateTopPadding(),
                        end = padding.calculateEndPadding(direction),
                    )
                    .consumeWindowInsets(padding),
                contentPadding =
                    PaddingValues(
                        start = 24.dp,
                        top = 24.dp,
                        end = 24.dp,
                        bottom = 24.dp + padding.calculateBottomPadding(),
                    ),
                verticalArrangement = Arrangement.spacedBy(18.dp),
            ) {
                item {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        Image(painterResource(R.drawable.app_icon), null, Modifier.size(48.dp))
                        Column(Modifier.weight(1f)) {
                            Text(
                                "PHOTOS BACKUP",
                                style = MaterialTheme.typography.labelMedium,
                                color = MaterialTheme.colorScheme.primary,
                            )
                            Text(
                                listOf(
                                    "Your moments, preserved.",
                                    "Backup activity",
                                    "Match your accounts",
                                    "Your preferences",
                                )[tab],
                                style = MaterialTheme.typography.headlineSmall,
                                fontWeight = FontWeight.SemiBold,
                            )
                        }
                    }
                }
                if (tab == 0) {
                    item {
                        Card(
                            modifier = Modifier.fillMaxWidth(),
                            shape = RoundedCornerShape(28.dp),
                            colors =
                                CardDefaults.cardColors(
                                    containerColor = MaterialTheme.colorScheme.primaryContainer
                                ),
                        ) {
                            Column(
                                Modifier.padding(24.dp),
                                verticalArrangement = Arrangement.spacedBy(14.dp),
                            ) {
                                Icon(Icons.Rounded.CloudDone, null, Modifier.size(40.dp))
                                Text(
                                    if (state.accounts.isEmpty()) "A home for every memory"
                                    else "Ready when you are",
                                    style = MaterialTheme.typography.headlineMedium,
                                )
                                Text(
                                    if (state.accounts.isEmpty())
                                        "Connect Google Photos, then choose the photos and videos you want to preserve."
                                    else
                                        "${state.items.count(state::isPending)} selected for backup · ${state.items.count { !state.isPending(it) }} confirmed",
                                    style = MaterialTheme.typography.bodyLarge,
                                )
                                if (state.accounts.isEmpty())
                                    Button(onClick = { signIn() }) {
                                        Text("Connect Google Photos")
                                    }
                                else if (state.accounts.size == 1 && state.included.size == 1)
                                    Text(state.accounts.single().email, style = MaterialTheme.typography.labelLarge)
                                else
                                    state.accounts.forEach {
                                        Text(
                                            "${it.email} · ${accountLine(state, it)}",
                                            style = MaterialTheme.typography.labelLarge,
                                        )
                                    }
                            }
                        }
                    }
                    item {
                        Text(
                            "Select. Review. Back up.",
                            style = MaterialTheme.typography.titleLarge,
                        )
                        Spacer(Modifier.height(8.dp))
                        Text(
                            if (state.automatic.enabled)
                                "Only the items and folders you choose are shared. Automatic backups send them without asking."
                            else "Only the items you choose are shared. You control when backup begins.",
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                    item {
                        BackupActions(
                            busy = busy,
                            backingUp = backingUp,
                            loadingFolders = loadingFolders,
                            canStart = state.included.isNotEmpty() && state.items.any(state::isPending),
                            onSelect = {
                                picker.launch(
                                    PickVisualMediaRequest(
                                        ActivityResultContracts.PickVisualMedia.ImageAndVideo
                                    )
                                )
                            },
                            onFolders = { libraryPermission.launch(mediaPermissions()) },
                            onStart = {
                                askToNotify()
                                BackupWorker.start(this@MainActivity)
                            },
                        )
                    }
                    item {
                        Text(
                            "${DeviceLibrary.permissionState(this@MainActivity)} · Folder access lists only media Android makes available to this app. " +
                                if (state.automatic.enabled) "Automatic backups look in your folders for new items."
                                else "Refresh is manual.",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                    if (state.automatic.enabled)
                        item { Text(automaticLine(phoneState(state.automatic)), style = MaterialTheme.typography.bodyMedium) }
                    if (state.replicating)
                        item { Text("Replicate is running. A backup can start when it ends.") }
                    if (backingUp)
                        item { BackupProgress { BackupWorker.cancel(this@MainActivity) } }
                    if (state.notice.isNotBlank())
                        item { Text(state.notice, color = MaterialTheme.colorScheme.primary) }
                    items(state.heldAlbums(), key = { "held-${it.account}-${it.folderId}" }) { held ->
                        HeldAlbumCard(
                            held = held,
                            account = state.account(held.account)?.email.takeIf { state.accounts.size > 1 },
                            busy = busy,
                            onAdd = {
                                store.addHeld(held.account, held.folderId)
                                if (state.automatic.enabled)
                                    AutomaticSchedule.triggerLater(this@MainActivity, fromPerson = true)
                                // A timed schedule may not run for hours.
                                if (!state.automatic.enabled || state.automatic.schedule.timed)
                                    store.update { it.copy(notice = "They go into the album with your next backup.") }
                            },
                            onSkip = { store.skipHeld(held.account, held.folderId) },
                        )
                    }
                    if (state.items.isEmpty())
                        item {
                            Empty(
                                "Your selection starts here",
                                "Choose photos and videos with Android's private photo picker.",
                            )
                        }
                    items(state.items.filter(state::isPending), key = { it.id }) {
                        MediaRow(it, state.accounts, !busy, {
                            store.removeItem(it.id)
                            runCatching {
                                contentResolver.releasePersistableUriPermission(
                                    android.net.Uri.parse(it.uri),
                                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
                                )
                            }
                        }, onTryAgain = { account -> store.retryRefused(account.id, it.id) }) { account ->
                            albumRecovery = account to it
                        }
                    }
                }
                if (tab == 1) {
                    item {
                        Text("Confirmed by Google", style = MaterialTheme.typography.titleLarge)
                        Text(
                            "An item appears as backed up only after Google returns its media key.",
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                    if (state.items.isEmpty())
                        item {
                            Empty(
                                "No activity yet",
                                "Your selected items and confirmed backups will appear here.",
                            )
                        }
                    items(state.items, key = { it.id }) {
                        MediaRow(
                            it, state.accounts, false, {},
                            onTryAgain = { account -> store.retryRefused(account.id, it.id) },
                        ) { account -> albumRecovery = account to it }
                    }
                }
                if (tab == 2) {
                    item {
                        ReplicateSection(
                            state = state,
                            screen = replicating,
                            controller = replicate,
                            busy = backingUp || state.connecting || validating || (state.working && !state.replicating),
                            onPreview = {
                                askToNotify()
                                ReplicateWorker.preview(this@MainActivity)
                            },
                            onReplicate = {
                                askToNotify()
                                ReplicateWorker.apply(this@MainActivity)
                            },
                            onSettings = { tab = 3 },
                        )
                    }
                }
                if (tab == 3) {
                    item {
                        SettingsCard("Google Photos") {
                            AccountsSettings(
                                state = state,
                                busy = busy,
                                onInclude = { account, included ->
                                    scope.launch(Dispatchers.IO) {
                                        runCatching { store.include(account.id, included) }
                                    }
                                },
                                onSignInAgain = { signIn(it) },
                                onRemove = { account ->
                                    BackupWorker.cancel(this@MainActivity)
                                    scope.launch(Dispatchers.IO) {
                                        runCatching { store.remove(account.id) }
                                    }
                                },
                                onAdd = { signIn() },
                            )
                        }
                    }
                    item {
                        SettingsCard("Automatic backups") {
                            AutomaticSettingsContent(
                                state = state,
                                onChange = { changed ->
                                    if (changed.enabled && !state.automatic.enabled) askToNotify()
                                    val rescheduled = changed.schedule != state.automatic.schedule
                                    // Refused, with a notice, over a queue that could not be read.
                                    if (runCatching { store.chooseAutomatic(changed) }.isSuccess)
                                        AutomaticSchedule.changedLater(this@MainActivity, rescheduled)
                                },
                                onStopWatching = { store.stopWatching(it.id) },
                                onAllowMedia = { mediaAccess.launch(mediaPermissions()) },
                            )
                        }
                    }
                    item {
                        SettingsCard("Upload quality") {
                            Text(
                                "Choose how the unofficial gpmc client sends your media. Google controls quota and availability.",
                                style = MaterialTheme.typography.bodyMedium,
                            )
                            listOf(
                                    "original" to "Original · Pixel XL profile",
                                    "saver" to "Storage saver · Pixel 2 profile",
                                    "quota" to "Original · uses account storage",
                                )
                                .forEach { (value, label) ->
                                    Row(
                                        modifier = Modifier.fillMaxWidth().selectable(
                                            selected = state.quality == value,
                                            onClick = { store.update { it.copy(quality = value) } },
                                            enabled = !busy,
                                            role = Role.RadioButton,
                                        ),
                                        verticalAlignment = Alignment.CenterVertically,
                                    ) {
                                        RadioButton(
                                            selected = state.quality == value,
                                            onClick = null,
                                            enabled = !busy,
                                        )
                                        Text(label, modifier = Modifier.weight(1f).padding(vertical = 12.dp))
                                    }
                                }
                        }
                    }
                    item {
                        SettingsCard("Uploads at once") {
                            Text(
                                "Several uploads at once fill a fast connection. Never more than ${UploadParallelism.UNMETERED_CAP} on Wi-Fi or ${UploadParallelism.METERED_CAP} on mobile data, for battery and heat.",
                                style = MaterialTheme.typography.bodyMedium,
                            )
                            val automatic = state.parallelUploads == UploadParallelism.AUTOMATIC
                            listOf(
                                    true to "Automatic · starts at ${UploadParallelism.INITIAL}, adds more while it gets faster",
                                    false to "Choose a number",
                                )
                                .forEach { (value, label) ->
                                    Row(
                                        modifier = Modifier.fillMaxWidth().selectable(
                                            selected = automatic == value,
                                            onClick = {
                                                store.update {
                                                    it.copy(parallelUploads = if (value) UploadParallelism.AUTOMATIC else UploadParallelism.INITIAL)
                                                }
                                            },
                                            enabled = !busy,
                                            role = Role.RadioButton,
                                        ),
                                        verticalAlignment = Alignment.CenterVertically,
                                    ) {
                                        RadioButton(selected = automatic == value, onClick = null, enabled = !busy)
                                        Text(label, modifier = Modifier.weight(1f).padding(vertical = 12.dp))
                                    }
                                }
                            if (!automatic) {
                                var chosen by remember(state.parallelUploads) { mutableFloatStateOf(state.parallelUploads.toFloat()) }
                                Text("${Math.round(chosen)} at a time")
                                Slider(
                                    value = chosen,
                                    onValueChange = { chosen = it },
                                    onValueChangeFinished = { store.update { it.copy(parallelUploads = Math.round(chosen)) } },
                                    valueRange = 1f..UploadParallelism.UNMETERED_CAP.toFloat(),
                                    steps = UploadParallelism.UNMETERED_CAP - 2,
                                    enabled = !busy,
                                )
                            }
                        }
                    }
                    item {
                        SettingsCard("About your connection") {
                            Text(
                                "Uses gpmc 0.9.0 and unofficial Google authentication. This is an independent app, not a supported Google OAuth integration. Google can change or block this connection."
                            )
                            Text(
                                "Credentials are encrypted with Android Keystore. Android app backups are disabled. Selected media is staged privately only while uploading.",
                                style = MaterialTheme.typography.bodyMedium,
                            )
                            TextButton(onClick = { advanced = !advanced }, enabled = !busy) {
                                Text("Advanced credentials")
                            }
                            if (advanced) {
                                OutlinedTextField(
                                    value = secret,
                                    onValueChange = { secret = it },
                                    label = { Text("auth_data") },
                                    visualTransformation = PasswordVisualTransformation(),
                                    singleLine = true,
                                    keyboardOptions =
                                        androidx.compose.foundation.text.KeyboardOptions(
                                            keyboardType =
                                                androidx.compose.ui.text.input.KeyboardType
                                                    .Password,
                                            autoCorrectEnabled = false,
                                        ),
                                    modifier = Modifier.fillMaxWidth(),
                                    enabled = !validating,
                                )
                                Button(
                                    onClick = {
                                        validating = true
                                        val auth = secret
                                        secret = ""
                                        scope.launch(
                                            start = kotlinx.coroutines.CoroutineStart.UNDISPATCHED
                                        ) {
                                            try {
                                                store.connectValidated(auth) { value ->
                                                    withContext(Dispatchers.IO) {
                                                        GoogleAuth.validate(value)
                                                    }
                                                }
                                                advanced = false
                                                AutomaticSchedule.triggerLater(this@MainActivity, fromPerson = true)
                                            } catch (
                                                cancelled:
                                                    kotlinx.coroutines.CancellationException) {
                                                throw cancelled
                                            } catch (error: Exception) {
                                                runCatching {
                                                    store.update {
                                                        it.copy(
                                                            notice =
                                                                "Credentials were not accepted by Google Photos."
                                                        )
                                                    }
                                                }
                                            } finally {
                                                validating = false
                                            }
                                        }
                                    },
                                    enabled = secret.isNotBlank() && !busy,
                                ) {
                                    Text(if (validating) "Checking…" else "Check & add account")
                                }
                            }
                            Text(
                                "Version ${BuildConfig.VERSION_NAME}",
                                style = MaterialTheme.typography.labelMedium,
                            )
                            UpdateSection(updates, state.updates.automatic) { on ->
                                runCatching { store.checkUpdatesAutomatically(on) }
                            }
                        }
                    }
                    if (state.notice.isNotBlank()) item { Text(state.notice) }
                }
            }
        }
        if (showFolders) {
            AlertDialog(
                onDismissRequest = { showFolders = false },
                title = { Text("Accessible device folders") },
                text = {
                    LazyColumn(Modifier.fillMaxWidth().heightIn(max = 360.dp)) {
                        if (folders.isEmpty()) item { Text("No accessible photos or videos were found.") }
                        items(folders, key = { it.id }) { folder ->
                            ListItem(
                                headlineContent = { Text(folder.name, maxLines = 2, overflow = TextOverflow.Ellipsis) },
                                supportingContent = { Text("${folder.count} currently accessible items") },
                                modifier = Modifier.fillMaxWidth().clickable {
                                    showFolders = false
                                    val generation = state.generation
                                    scope.launch(Dispatchers.IO) {
                                        val library = DeviceLibrary(this@MainActivity)
                                        // Before the folder: a renumbering between the two then leaves
                                        // its rows waiting, instead of stamping old numbers as current.
                                        val version = library.version()
                                        val result = runCatching { library.media(folder) }
                                        result.onSuccess { media ->
                                            store.replaceFolderFor(generation, folder, media, version = version)
                                            AutomaticSchedule.triggerLater(this@MainActivity, fromPerson = true)
                                        }
                                            .onFailure { store.updateFor(generation) { state -> state.copy(notice = "Could not read ${folder.name}.") } }
                                    }
                                },
                            )
                            HorizontalDivider()
                        }
                    }
                },
                confirmButton = { TextButton(onClick = { showFolders = false }) { Text("Close") } },
                dismissButton = { TextButton(onClick = { refreshFolders() }) { Text("Refresh") } },
            )
        }
        albumRecovery?.let { (account, item) ->
            val refused = state.album(account.id, item.albumFolder)?.gone == true
            fun makeNew() {
                store.confirmAlbumCreateRetry(account.id, item.albumFolder)
                albumRecovery = null
            }
            AlertDialog(
                onDismissRequest = { albumRecovery = null },
                title = { Text(if (refused) "Check this album first" else "Retry album creation?") },
                text = {
                    Text(
                        if (refused)
                            "Google Photos refused to add to the album ${item.albumName} of ${account.email}. Look for it there first. If it still exists, try the same album again. Make a new album only if it does not, or you may end up with two of this name: that uses another album this folder already has there, or else creates one, and photos that were in the old album are not added again."
                        else "Check Google Photos for ${account.email} first for an album named ${item.albumName}. The earlier request may have reached Google. Retrying can create another album with the same name; confirmed media will not be uploaded again.",
                        modifier = Modifier.verticalScroll(rememberScrollState()),
                    )
                },
                confirmButton = {
                    if (refused)
                        TextButton(onClick = {
                            store.tryAlbumAgain(account.id, item.albumFolder)
                            albumRecovery = null
                        }) { Text("Try the same album again") }
                    else TextButton(onClick = ::makeNew) { Text("Retry") }
                },
                dismissButton = {
                    if (refused) TextButton(onClick = ::makeNew) { Text("Make a new album") }
                    TextButton(onClick = { albumRecovery = null }) { Text("Cancel") }
                },
            )
        }
    }
}

@Composable
private fun Empty(title: String, description: String) {
    Column(
        Modifier.fillMaxWidth().padding(vertical = 30.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Icon(
            Icons.Rounded.PhotoLibrary,
            null,
            Modifier.size(48.dp),
            tint = MaterialTheme.colorScheme.outline,
        )
        Text(title, style = MaterialTheme.typography.titleMedium, textAlign = TextAlign.Center)
        Text(description, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)
    }
}

/**
 * One queued item with what each account has of it. With several accounts every line names
 * its account; a left-out account shows only if it has something recorded for the item.
 */
@Composable
internal fun MediaRow(
    item: MediaItem,
    accounts: List<Account>,
    removable: Boolean,
    onRemove: () -> Unit,
    onTryAgain: (Account) -> Unit = {},
    onRecoverAlbum: (Account) -> Unit = {},
) {
    val shown = accounts.filter { it.included || it.id in item.records }
    val confirmed =
        shown.isNotEmpty() && shown.all { item.record(it.id).let { r -> r.key.isNotBlank() && !r.notAccepted } }
    Card(modifier = Modifier.fillMaxWidth(), colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surface)) {
        Row(
            Modifier.fillMaxWidth().padding(16.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            Icon(
                if (confirmed) Icons.Rounded.CheckCircle else Icons.Rounded.Image,
                null,
                tint =
                    if (confirmed) MaterialTheme.colorScheme.secondary
                    else MaterialTheme.colorScheme.primary,
            )
            Column(Modifier.weight(1f)) {
                Text(item.name, maxLines = 2, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.titleSmall)
                if (shown.isEmpty()) RecordLines(item, null, onRecoverAlbum, onTryAgain)
                else shown.forEach {
                    RecordLines(item, it, onRecoverAlbum, onTryAgain, named = accounts.size > 1)
                }
            }
            if (removable)
                IconButton(onClick = onRemove) { Icon(Icons.Rounded.Close, "Remove ${item.name}") }
        }
    }
}

@Composable
private fun ColumnScope.RecordLines(
    item: MediaItem,
    account: Account?,
    onRecoverAlbum: (Account) -> Unit,
    onTryAgain: (Account) -> Unit,
    named: Boolean = false,
) {
    val record = account?.let { item.record(it.id) } ?: ItemRecord()
    val prefix = if (named && account != null) "${account.email} · " else ""
    Text(
        prefix + (account?.let { item.status(it.id) } ?: record.status),
        style = MaterialTheme.typography.bodySmall,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )
    if (item.albumName.isNotBlank())
        Text(
            "${prefix}Google album: ${item.albumName} · ${record.membership.ifBlank { "Pending album" }}",
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    if (account != null && record.albumNeedsReview && item.albumName.isNotBlank())
        TextButton(onClick = { onRecoverAlbum(account) }) { Text("Review & retry album") }
    if (account != null && record.notAccepted)
        TextButton(onClick = { onTryAgain(account) }) { Text("Try adding to the album again") }
    if (record.status == "Uploading")
        LinearProgressIndicator(
            progress = { record.progress },
            modifier = Modifier.fillMaxWidth().padding(top = 8.dp),
        )
}

@Composable
private fun SettingsCard(title: String, content: @Composable ColumnScope.() -> Unit) {
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.fillMaxWidth().padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(title, style = MaterialTheme.typography.titleLarge)
            content()
        }
    }
}

@Composable
private fun <T> androidx.lifecycle.LiveData<T>.observeAsStateCompat(): State<T?> {
    val result = remember { mutableStateOf(value) }
    val owner = androidx.lifecycle.compose.LocalLifecycleOwner.current
    DisposableEffect(this, owner) {
        val observer = androidx.lifecycle.Observer<T> { result.value = it }
        observe(owner, observer)
        onDispose { removeObserver(observer) }
    }
    return result
}
