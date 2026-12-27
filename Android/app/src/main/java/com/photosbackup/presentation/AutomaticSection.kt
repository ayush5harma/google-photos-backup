package com.photosbackup.presentation

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import android.text.format.DateFormat
import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.photosbackup.data.*
import com.photosbackup.domain.ALBUM_ADD_LIMIT
import com.photosbackup.domain.AutomaticPolicy
import com.photosbackup.domain.AutomaticSettings
import com.photosbackup.domain.BackupSchedule
import com.photosbackup.domain.Every
import com.photosbackup.domain.HeldAlbumText
import com.photosbackup.domain.WaitReason
import java.util.Calendar
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/** What Android lets an automatic run do on this phone right now. */
internal data class PhoneState(
    val waiting: WaitReason? = null,
    val restricted: Boolean = false,
    val unrestricted: Boolean = false,
    val mayReadMedia: Boolean = true,
)

private fun read(context: Context, settings: AutomaticSettings) =
    PhoneState(
        waiting = PhoneDevice(context).let { AutomaticPolicy.shown(settings, it.conditions(), it.updating()) },
        restricted = context.backgroundRestricted(),
        unrestricted = context.batteryOptimizationIgnored(),
        mayReadMedia = context.mayReadMedia(),
    )

/** Looked at again every few seconds while the screen shows: Android announces little of it. */
@Composable
internal fun phoneState(settings: AutomaticSettings): PhoneState {
    val context = LocalContext.current.applicationContext
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val state by
        produceState(PhoneState(), settings, lifecycle) {
            lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                while (true) {
                    value = withContext(Dispatchers.IO) { read(context, settings) }
                    delay(3_000)
                }
            }
        }
    return state
}

/** The line on the Backup tab while automatic backups are on. */
internal fun automaticLine(phone: PhoneState): String =
    when {
        phone.restricted -> "Automatic backups are stopped: Android restricts this app in the background."
        phone.waiting != null -> "Automatic backups: ${phone.waiting.title}. Start backup runs anyway."
        else -> "Automatic backups are on."
    }

/** Photos an automatic run did not add, for the person to decide: the Mac's banner. */
@Composable
internal fun HeldAlbumCard(held: HeldAlbum, account: String?, busy: Boolean, onAdd: () -> Unit, onSkip: () -> Unit) {
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(HeldAlbumText.title(held.count, held.albumName), style = MaterialTheme.typography.titleSmall)
            Note(HeldAlbumText.body(account))
            Row(Modifier.align(Alignment.End), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                TextButton(onClick = onSkip, enabled = !busy) { Text("Skip") }
                Button(onClick = onAdd, enabled = !busy) { Text("Add Them") }
            }
        }
    }
}

/** The switch, its conditions, what it covers and what Android may hold it back with. */
@Composable
internal fun ColumnScope.AutomaticSettingsContent(
    state: BackupState,
    onChange: (AutomaticSettings) -> Unit,
    onStopWatching: (WatchedFolder) -> Unit,
    onAllowMedia: () -> Unit,
) {
    val settings = state.automatic
    val phone = phoneState(settings)
    val activity = LocalActivity.current
    fun openAppSettings() {
        activity?.startActivity(
            Intent(
                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.fromParts("package", activity.packageName, null),
            )
        )
    }

    Toggle("Back up automatically", settings.enabled) { onChange(settings.copy(enabled = it)) }
    Note("Switching this off does not stop a backup that is already uploading; Cancel backup on the Backup tab does.")
    val checks =
        if (settings.schedule.timed) "Checks at the times chosen under When; new photos and videos wait for them."
        else "Checks about once an hour, and when new photos or videos appear."
    Note(
        "$checks It backs up what is listed on the Backup tab, and new items in the folders below, to the included accounts, without asking again.",
    )
    Note(
        "New items in a watched folder go into its Google Photos album, including for anyone that album is shared with. When more than $ALBUM_ADD_LIMIT would go at once into an album that already exists, an automatic backup adds none and waits for you.",
    )
    if (!settings.enabled) return

    ScheduleChoice(settings.schedule) { onChange(settings.copy(schedule = it)) }
    Toggle("Wi-Fi only", settings.wifiOnly) { onChange(settings.copy(wifiOnly = it)) }
    Note("Any unmetered network counts. A Wi-Fi network you marked as metered does not.")
    Toggle("Only while charging", settings.onlyWhileCharging) { onChange(settings.copy(onlyWhileCharging = it)) }
    Toggle("Pause when the battery is low", settings.notWhenBatteryLow) { onChange(settings.copy(notWhenBatteryLow = it)) }
    Note(
        "Automatic backups wait while one of these holds and continue by themselves when it clears. Start backup runs anyway.",
    )
    Text(
        phone.waiting?.title ?: "Nothing holds automatic backups",
        style = MaterialTheme.typography.titleSmall,
    )
    HorizontalDivider()

    Text("Folders checked for new items", style = MaterialTheme.typography.titleSmall)
    if (state.folders.isEmpty())
        Note("None. Add one with Device folders on the Backup tab. Items picked with Select media are backed up, but nothing new is looked for.")
    state.folders.forEach { folder ->
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(folder.name, Modifier.weight(1f))
            TextButton(onClick = { onStopWatching(folder) }) { Text("Stop watching") }
        }
    }
    if (state.folders.isNotEmpty() && !phone.mayReadMedia) {
        Note("Without access to photos and videos, new items in these folders are not found.")
        OutlinedButton(onClick = onAllowMedia) { Text("Allow access") }
    }
    if (state.folders.isNotEmpty())
        Note("With access to selected photos only, Android does not show the app new ones.")
    HorizontalDivider()

    Text("Running in the background", style = MaterialTheme.typography.titleSmall)
    Note(
        when {
            phone.restricted ->
                "Android restricts this app in the background, so automatic backups do not run. Change its battery use to Optimised or Unrestricted."
            phone.unrestricted ->
                "Battery use is unrestricted: a long automatic backup can keep running with a notification."
            else ->
                "Android decides when automatic backups run, and ends each after about ten minutes; the rest continues later. For longer runs, set this app's battery use to Unrestricted."
        },
    )
    if (phone.restricted || !phone.unrestricted)
        OutlinedButton(onClick = ::openAppSettings) { Text("Open app settings") }
}

/** "When": the choices of [Every], with a time of day for the last. */
@Composable
private fun ScheduleChoice(schedule: BackupSchedule, onChange: (BackupSchedule) -> Unit) {
    val context = LocalContext.current
    var picking by rememberSaveable { mutableStateOf(false) }
    Text("When", style = MaterialTheme.typography.titleSmall)
    Column(Modifier.selectableGroup()) {
        Every.entries.forEach { every ->
            Row(
                Modifier.fillMaxWidth().selectable(
                    selected = schedule.every == every,
                    role = Role.RadioButton,
                    // Once a day is saved only with a picked time: Cancel keeps the choice.
                    onClick = {
                        if (every == Every.DAILY) picking = true else onChange(schedule.copy(every = every))
                    },
                ),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                RadioButton(selected = schedule.every == every, onClick = null)
                Text(every.title, Modifier.weight(1f).padding(start = 8.dp, top = 12.dp, bottom = 12.dp))
                if (every == Every.DAILY)
                    TextButton(onClick = { picking = true }) { Text(timeOfDay(context, schedule.minuteOfDay)) }
            }
        }
    }
    Note("Android picks the exact moment and may run later, especially in battery saver.")
    if (schedule.timed) {
        Note("A backup Android cuts off continues at the next scheduled time.")
        Note("If a run would add more than $ALBUM_ADD_LIMIT new items to a folder's existing album, it backs them up but adds none of them to the album until you choose Add Them or Skip.")
    }
    if (picking)
        TimeChoice(schedule.minuteOfDay, onDismiss = { picking = false }) {
            picking = false
            onChange(BackupSchedule(Every.DAILY, it))
        }
}

/** In the system's 12 or 24 hour form; on a fixed date, so no clock change moves it. */
private fun timeOfDay(context: Context, minuteOfDay: Int): String =
    DateFormat.getTimeFormat(context).format(
        Calendar.getInstance()
            .apply { set(2000, Calendar.JANUARY, 1, minuteOfDay / 60, minuteOfDay % 60) }
            .time
    )

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun TimeChoice(minuteOfDay: Int, onDismiss: () -> Unit, onChoose: (Int) -> Unit) {
    val picker =
        rememberTimePickerState(
            initialHour = minuteOfDay / 60,
            initialMinute = minuteOfDay % 60,
            is24Hour = DateFormat.is24HourFormat(LocalContext.current),
        )
    AlertDialog(
        onDismissRequest = onDismiss,
        confirmButton = { TextButton(onClick = { onChoose(picker.hour * 60 + picker.minute) }) { Text("OK") } },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), horizontalAlignment = Alignment.CenterHorizontally) {
                TimePicker(picker)
            }
        },
    )
}

@Composable
internal fun Toggle(label: String, checked: Boolean, onChange: (Boolean) -> Unit) {
    Row(
        Modifier.fillMaxWidth()
            .toggleable(value = checked, role = Role.Switch, onValueChange = onChange)
            .padding(vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(label, Modifier.weight(1f))
        Switch(checked = checked, onCheckedChange = null)
    }
}

@Composable
internal fun Note(text: String) =
    Text(text, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
