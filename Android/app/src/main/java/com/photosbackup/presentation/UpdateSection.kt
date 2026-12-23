package com.photosbackup.presentation

import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import android.text.format.Formatter
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.photosbackup.data.UpdateController
import com.photosbackup.data.UpdateUi

/** The manual "Check for updates" control for Settings. Nothing here runs unless the person taps. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun UpdateSection(backingUp: Boolean, replicating: Boolean = false) {
    // Installing restarts the app, which would end either kind of run half way.
    val running =
        when {
            replicating -> UpdateController.REPLICATE_RUNNING
            backingUp -> UpdateController.BACKUP_RUNNING
            else -> null
        }
    val context = LocalContext.current
    val state by UpdateController.state.collectAsStateWithLifecycle()
    var askToAllowInstalls by remember { mutableStateOf(false) }
    // A reason the tap was refused locally; any new update state replaces it.
    var refusal by remember(state) { mutableStateOf<String?>(null) }

    fun openPage(url: String) {
        try {
            context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
        } catch (_: ActivityNotFoundException) {
            refusal = "No browser is available to open the release page."
        }
    }

    fun begin(update: UpdateUi.Available) {
        if (running != null) refusal = running
        else if (!context.packageManager.canRequestPackageInstalls()) askToAllowInstalls = true
        else UpdateController.download(context, update)
    }

    val settings =
        rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) {
            val update = state as? UpdateUi.Available ?: return@rememberLauncherForActivityResult
            if (context.packageManager.canRequestPackageInstalls()) begin(update)
            else refusal = "Android is not allowing Photos Backup to install updates. Allow it, then tap Update again."
        }

    // The backup may have started while the file downloaded; the install is the
    // step that restarts the app, so it is checked again here.
    LaunchedEffect(state) {
        if (state is UpdateUi.Verified)
            if (running != null) UpdateController.refuse(context, running) else UpdateController.install(context)
    }

    val working =
        state is UpdateUi.Checking || state is UpdateUi.Downloading || state is UpdateUi.Verifying ||
            state is UpdateUi.Verified || state is UpdateUi.Installing

    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        OutlinedButton(onClick = { UpdateController.check(context) }, enabled = !working) {
            Text("Check for updates")
        }
        val message =
            refusal
                ?: when (val s = state) {
                    UpdateUi.Idle -> null
                    UpdateUi.Checking -> "Checking for updates…"
                    is UpdateUi.UpToDate -> "Photos Backup ${s.version} is the newest version."
                    is UpdateUi.Available -> "Photos Backup ${s.version} is available."
                    is UpdateUi.NotCheckable ->
                        "Photos Backup ${s.version} is available, but its download has no checksum Photos Backup can verify. Open the release page to get it yourself."
                    is UpdateUi.Downloading ->
                        if (s.total > 0)
                            "Downloading ${s.version}: ${Formatter.formatShortFileSize(context, s.bytes)} of ${Formatter.formatShortFileSize(context, s.total)}"
                        else "Downloading ${s.version}: ${Formatter.formatShortFileSize(context, s.bytes)}"
                    is UpdateUi.Verifying -> "Checking the download…"
                    is UpdateUi.Verified -> "Handing the update to Android…"
                    is UpdateUi.Installing -> "Waiting for you to confirm the update in Android's installer."
                    is UpdateUi.Failed -> s.message
                }
        if (message != null)
            Text(
                message,
                style = MaterialTheme.typography.bodyMedium,
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
            )
        (state as? UpdateUi.Downloading)?.let { s ->
            if (s.total > 0)
                LinearProgressIndicator(
                    progress = { (s.bytes.toFloat() / s.total).coerceIn(0f, 1f) },
                    modifier = Modifier.fillMaxWidth(),
                )
            else LinearProgressIndicator(Modifier.fillMaxWidth())
        }
        if (state is UpdateUi.Verifying || state is UpdateUi.Verified)
            LinearProgressIndicator(Modifier.fillMaxWidth())
        FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            (state as? UpdateUi.Available)?.let { s ->
                Button(onClick = { begin(s) }) { Text("Update") }
                TextButton(onClick = { openPage(s.releasePage) }) { Text("What's new") }
            }
            (state as? UpdateUi.NotCheckable)?.let { s ->
                TextButton(onClick = { openPage(s.releasePage) }) { Text("Open release page") }
            }
        }
    }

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
}
