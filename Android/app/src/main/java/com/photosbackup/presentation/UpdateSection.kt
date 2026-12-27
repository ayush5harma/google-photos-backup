package com.photosbackup.presentation

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import android.text.format.Formatter
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.photosbackup.data.UpdateController
import com.photosbackup.data.UpdateUi
import com.photosbackup.domain.Markdown
import com.photosbackup.domain.UpdateCheck
import com.photosbackup.domain.UpdateSettings

private const val NO_CHECKSUM =
    "its download has no checksum Photos Backup can verify. Open the release page to get it yourself."

/** What the banner and the Settings control share: one download, one install, one set of dialogs. */
internal class Updates(
    val state: UpdateUi,
    val offer: UpdateController.Offer,
    /** Why the last tap did nothing. */
    val refusal: String?,
    val update: (UpdateCheck.Available) -> Unit,
    val openPage: (String) -> Unit,
    val whatsNew: () -> Unit,
) {
    val working =
        state is UpdateUi.Checking || state is UpdateUi.Downloading || state is UpdateUi.Verifying ||
            state is UpdateUi.Verified || state is UpdateUi.Installing
}

/**
 * Held by the screen (2026-12-27), so that a verified download is handed to Android whichever
 * tab is showing. A download or an install starts only from a tap.
 */
@Composable
internal fun rememberUpdates(backingUp: Boolean, replicating: Boolean, signingIn: Boolean): Updates {
    // Installing restarts the app, which would end any of these half way.
    val running =
        when {
            replicating -> UpdateController.REPLICATE_RUNNING
            backingUp -> UpdateController.BACKUP_RUNNING
            signingIn -> UpdateController.SIGN_IN_RUNNING
            else -> null
        }
    val context = LocalContext.current
    val state by UpdateController.state.collectAsStateWithLifecycle()
    val offer by UpdateController.offer.collectAsStateWithLifecycle()
    var askToAllowInstalls by remember { mutableStateOf(false) }
    var showNotes by rememberSaveable { mutableStateOf(false) }
    // A reason the tap was refused locally; any new update state replaces it.
    var refusal by remember(state) { mutableStateOf<String?>(null) }

    fun openPage(url: String) {
        try {
            context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
        } catch (_: ActivityNotFoundException) {
            refusal = "No browser is available to open the release page."
        }
    }

    fun begin(release: UpdateCheck.Available) {
        if (running != null) refusal = running
        else if (!context.packageManager.canRequestPackageInstalls()) askToAllowInstalls = true
        else UpdateController.download(context, UpdateUi.Available(release.version, release.asset, release.releasePage))
    }

    val settings =
        rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) {
            val release =
                UpdateController.offer.value.release as? UpdateCheck.Available
                    ?: return@rememberLauncherForActivityResult
            if (context.packageManager.canRequestPackageInstalls()) begin(release)
            else refusal = "Android is not allowing Photos Backup to install updates. Allow it, then tap Update again."
        }

    // The backup may have started while the file downloaded; the install is the
    // step that restarts the app, so it is checked again here.
    LaunchedEffect(state) {
        if (state is UpdateUi.Verified)
            if (running != null) UpdateController.refuse(context, running) else UpdateController.install(context)
    }

    val updates = Updates(state, offer, refusal, ::begin, ::openPage) { showNotes = true }

    val release = offer.release
    if (showNotes && release != null)
        ReleaseNotesDialog(
            release,
            onClose = { showNotes = false },
            onSkip =
                if (updates.working) null
                else {
                    {
                        showNotes = false
                        UpdateController.skip(context, release.version)
                    }
                },
            onPage = {
                showNotes = false
                openPage(release.releasePage)
            },
        )

    if (askToAllowInstalls)
        AlertDialog(
            onDismissRequest = { askToAllowInstalls = false },
            title = { Text("Allow installing updates") },
            text = {
                Text(
                    "Android asks you to allow each app that installs other apps. Turn it on for Photos Backup on the next screen, then come back. Android still asks you to confirm every update."
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        askToAllowInstalls = false
                        settings.launch(
                            Intent(
                                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                Uri.parse("package:${context.packageName}"),
                            )
                        )
                    }
                ) {
                    Text("Open settings")
                }
            },
            dismissButton = { TextButton(onClick = { askToAllowInstalls = false }) { Text("Cancel") } },
        )

    return updates
}

/** How far a tapped update has got, or why it stopped; null when there is nothing to say. */
private fun progressLine(context: Context, state: UpdateUi): String? =
    when (state) {
        is UpdateUi.Downloading ->
            if (state.total > 0)
                "Downloading ${state.version}: ${Formatter.formatShortFileSize(context, state.bytes)} of ${Formatter.formatShortFileSize(context, state.total)}"
            else "Downloading ${state.version}: ${Formatter.formatShortFileSize(context, state.bytes)}"
        is UpdateUi.Verifying -> "Checking the download…"
        is UpdateUi.Verified -> "Handing the update to Android…"
        is UpdateUi.Installing -> "Waiting for you to confirm the update in Android's installer."
        is UpdateUi.Failed -> state.message
        else -> null
    }

@Composable
private fun StatusLine(message: String) =
    Text(
        message,
        style = MaterialTheme.typography.bodyMedium,
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
    )

@Composable
private fun ProgressBar(state: UpdateUi) {
    if (state is UpdateUi.Downloading && state.total > 0)
        LinearProgressIndicator(
            progress = { (state.bytes.toFloat() / state.total).coerceIn(0f, 1f) },
            modifier = Modifier.fillMaxWidth(),
        )
    else if (state is UpdateUi.Downloading || state is UpdateUi.Verifying || state is UpdateUi.Verified)
        LinearProgressIndicator(Modifier.fillMaxWidth())
}

/** The offer at the top of the screen (2026-12-27). It blocks nothing and draws nothing without one. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun UpdateBanner(updates: Updates, settings: UpdateSettings) {
    val release = updates.offer.release ?: return
    if (!settings.offers(release.version, updates.offer.asked, updates.offer.later)) return
    Surface(color = MaterialTheme.colorScheme.secondaryContainer, modifier = Modifier.fillMaxWidth()) {
        Column(
            Modifier
                .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal))
                .padding(horizontal = 24.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text("Photos Backup ${release.version} is available", style = MaterialTheme.typography.titleSmall)
            val message =
                updates.refusal
                    ?: progressLine(LocalContext.current, updates.state)
                    ?: NO_CHECKSUM.replaceFirstChar { it.uppercase() }.takeIf { release is UpdateCheck.NotCheckable }
            if (message != null) StatusLine(message)
            ProgressBar(updates.state)
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                TextButton(onClick = updates.whatsNew) { Text("What's new") }
                if (!updates.working) {
                    when (release) {
                        is UpdateCheck.Available -> Button(onClick = { updates.update(release) }) { Text("Update") }
                        is UpdateCheck.NotCheckable ->
                            TextButton(onClick = { updates.openPage(release.releasePage) }) { Text("Open release page") }
                    }
                    TextButton(onClick = UpdateController::later) { Text("Later") }
                }
            }
        }
    }
}

/** "Check for updates" and its switch, for Settings. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun UpdateSection(updates: Updates, automatic: Boolean, onAutomatic: (Boolean) -> Unit) {
    val context = LocalContext.current
    val state = updates.state
    val release = updates.offer.release

    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Toggle("Check for updates automatically", automatic, onAutomatic)
        Note("When on, Photos Backup asks GitHub about a newer version when you open it: once a day, and at each start while an update is waiting.")
        OutlinedButton(onClick = { UpdateController.check(context) }, enabled = !updates.working) {
            Text("Check for updates")
        }
        val message =
            updates.refusal
                ?: when (state) {
                    UpdateUi.Checking -> "Checking for updates…"
                    is UpdateUi.UpToDate -> "Photos Backup ${state.version} is the newest version."
                    is UpdateUi.Available -> "Photos Backup ${state.version} is available."
                    is UpdateUi.NotCheckable -> "Photos Backup ${state.version} is available, but $NO_CHECKSUM"
                    else -> progressLine(context, state)
                }
        if (message != null) StatusLine(message)
        ProgressBar(state)
        FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            if (state is UpdateUi.Available) {
                (release as? UpdateCheck.Available)?.let {
                    Button(onClick = { updates.update(it) }) { Text("Update") }
                }
                TextButton(onClick = updates.whatsNew) { Text("What's new") }
            }
            if (state is UpdateUi.NotCheckable) {
                TextButton(onClick = updates.whatsNew) { Text("What's new") }
                TextButton(onClick = { updates.openPage(state.releasePage) }) { Text("Open release page") }
            }
        }
    }
}

/** The notes of every release the update brings. They are remote text: drawn, never followed. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun ReleaseNotesDialog(
    release: UpdateCheck.Newer,
    onClose: () -> Unit,
    onSkip: (() -> Unit)?,
    onPage: () -> Unit,
) {
    val notes = release.notes
    val releases = remember(notes) { notes.releases.map { it to Markdown.blocks(it.text) } }
    AlertDialog(
        onDismissRequest = onClose,
        title = { Text("What's new") },
        text = {
            LazyColumn(
                Modifier.fillMaxWidth().heightIn(max = 420.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                releases.forEach { (note, blocks) ->
                    item {
                        Text(
                            if (note.date.isEmpty()) note.version else "${note.version} · ${note.date}",
                            style = MaterialTheme.typography.titleMedium,
                            modifier = Modifier.semantics { heading() },
                        )
                    }
                    if (blocks.isEmpty()) item { Text("No notes for this release.") }
                    items(blocks) { NoteBlock(it) }
                }
                if (notes.cut) item { Text("The notes are cut here. Open the release page for the rest.") }
            }
        },
        confirmButton = { TextButton(onClick = onClose) { Text("Close") } },
        dismissButton = {
            FlowRow {
                if (onSkip != null) TextButton(onClick = onSkip) { Text("Skip this version") }
                TextButton(onClick = onPage) { Text("Open release page") }
            }
        },
    )
}

@Composable
private fun NoteBlock(block: Markdown.Block) {
    val text: AnnotatedString = buildAnnotatedString {
        block.spans.forEach {
            val style =
                SpanStyle(
                    fontWeight = if (it.bold) FontWeight.Bold else null,
                    fontFamily = if (it.code) FontFamily.Monospace else null,
                )
            withStyle(style) { append(it.text) }
        }
    }
    when (block.kind) {
        Markdown.Kind.HEADING ->
            Text(text, style = MaterialTheme.typography.titleSmall, modifier = Modifier.semantics { heading() })
        Markdown.Kind.BULLET ->
            Row(
                Modifier.padding(start = (block.depth * 16).dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text("•", style = MaterialTheme.typography.bodyMedium)
                Text(text, style = MaterialTheme.typography.bodyMedium)
            }
        Markdown.Kind.TEXT, Markdown.Kind.CODE -> Text(text, style = MaterialTheme.typography.bodyMedium)
    }
}
