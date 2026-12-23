package com.photosbackup.presentation

import android.text.format.Formatter
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.ExpandLess
import androidx.compose.material.icons.rounded.ExpandMore
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.photosbackup.data.*
import com.photosbackup.domain.*
import com.photosbackup.domain.ReplicateEligibility.Blocked
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch

/** Past this many a list says "and N more": a plan can hold hundreds of albums. */
private const val LIST_LIMIT = 500
private const val OPEN_LIMIT = 12

/**
 * Replicate: choose a reference account, preview what the other accounts lack, and bring them in
 * line (docs/REPLICATE.md). The Mac's ReplicateView for a narrow screen.
 */
@Composable
internal fun ReplicateSection(
    state: BackupState,
    screen: ReplicateScreen,
    controller: ReplicateController,
    /** A backup or an account change has the accounts. */
    busy: Boolean,
    onPreview: () -> Unit,
    onReplicate: () -> Unit,
    onSettings: () -> Unit,
) {
    // Reads each credential, so only when something it depends on changes.
    val eligibility =
        remember(state.accounts, state.generation, state.replicateReference, state.replicateOff) {
            controller.eligibility(state)
        }
    val emails = state.accounts.associate { it.id to it.email }
    fun email(id: String) = emails[id] ?: "Google account"
    var reviewing by remember { mutableStateOf<String?>(null) }
    var reviewingAlbums by remember { mutableStateOf<String?>(null) }
    val running = screen.run.isRunning
    // A sheet's confirming action is heard only while the previewed plan is on screen.
    val planned = screen.run.phase == ReplicatePhase.PLANNED

    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(14.dp)) {
        Text(ReplicateText.INTRODUCTION, color = MaterialTheme.colorScheme.onSurfaceVariant)
        if (eligibility.blocked == Blocked.NEEDS_TWO_ACCOUNTS) {
            Panel("Two Accounts Needed") {
                Text("Replicate copies from one Google account to another. Sign in a second account in Settings, then come back.")
                Button(onClick = onSettings) { Text("Open Account Settings") }
            }
        } else {
            AccountsPanel(state, screen, eligibility, ::email, running, controller)
            if (busy && !running) Banner(ReplicateController.BUSY_NOTICE)
            Controls(screen, eligibility, busy, onPreview, onReplicate, controller)
            screen.notice?.let { Banner(it) }
            screen.reading?.let { ReadingPanel(it, ::email) }
            screen.applying?.let { ApplyingPanel(it, ::email) }
            eligibility.targets.forEach { id ->
                val result = screen.results[id]
                val plan = screen.plans[id]
                if (result != null) ResultPanel(email(id), result)
                else if (plan != null)
                    PlanPanel(
                        email(id), plan, screen.reads[id], screen.run, id, planned, controller,
                        onReviewRemovals = { reviewing = id },
                        onReviewAlbums = { reviewingAlbums = id },
                    )
            }
        }
        Panel("What Replicate does and does not do") {
            Text(ReplicateText.MATCHED_BY_CONTENT)
            Quiet(ReplicateText.ONLY_ADDS)
            Quiet(ReplicateText.ALBUMS_RULE)
            Quiet(ReplicateText.NEVER_TOGETHER)
        }
    }

    reviewing?.takeIf { planned }?.let { id ->
        screen.plans[id]?.let { plan ->
            RemovalWarning(
                email(id), plan,
                onConfirm = { controller.confirmRemovals(id); reviewing = null },
                onCancel = { reviewing = null },
            )
        }
    }
    reviewingAlbums?.takeIf { planned }?.let { id ->
        screen.plans[id]?.let { plan ->
            TitleFillWarning(
                email(id), plan,
                onConfirm = { controller.confirmTitleFills(id); reviewingAlbums = null },
                onCancel = { reviewingAlbums = null },
            )
        }
    }
}

@Composable
private fun AccountsPanel(
    state: BackupState,
    screen: ReplicateScreen,
    eligibility: ReplicateEligibility.Result,
    email: (String) -> String,
    running: Boolean,
    controller: ReplicateController,
) {
    // Off the main thread: each choice writes the queue and reads it back.
    val scope = rememberCoroutineScope()
    Panel("Accounts") {
        Text("Reference account", style = MaterialTheme.typography.titleSmall)
        state.accounts.forEach { account ->
            val selected = account.id == eligibility.reference
            Row(
                Modifier.fillMaxWidth().selectable(
                    selected = selected,
                    enabled = !running,
                    role = Role.RadioButton,
                    onClick = { scope.launch(Dispatchers.IO) { controller.chooseReference(account.id) } },
                ),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                RadioButton(selected = selected, onClick = null, enabled = !running)
                Text(account.email, Modifier.weight(1f).padding(start = 8.dp, top = 12.dp, bottom = 12.dp))
            }
        }
        Quiet(ReplicateText.READ_ONLY)
        eligibility.blocked?.let { Banner(it.text) }
        eligibility.reference?.let { screen.reads[it] }?.let { read ->
            Text("Read of the reference: ${ReplicateText.number(read.items)} photos, ${ReplicateText.number(read.albums)} albums")
            if (!read.complete) Banner(ReplicateText.INCOMPLETE_READ, title = "Incomplete read", alarm = true)
            if (read.sharedAlbums > 0) Quiet(ReplicateText.sharedAlbums(read.sharedAlbums))
            ReplicateText.readFacts(read, isReference = true).forEach { Warning(it) }
        }
        if (eligibility.eligible.isNotEmpty()) {
            HorizontalDivider()
            Text("Brought in line with the reference", style = MaterialTheme.typography.titleSmall)
            eligibility.eligible.forEach { id ->
                val on = id !in state.replicateOff
                Row(
                    Modifier.fillMaxWidth().toggleable(
                        value = on,
                        enabled = !running,
                        role = Role.Switch,
                        onValueChange = { checked -> scope.launch(Dispatchers.IO) { controller.setTarget(id, checked) } },
                    ).padding(vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Column(Modifier.weight(1f)) {
                        Text(email(id))
                        if (!on) Quiet("Replicate to this account is off")
                        else screen.reads[id]?.let {
                            Quiet("${ReplicateText.number(it.items)} photos, ${ReplicateText.number(it.albums)} albums")
                        }
                    }
                    Switch(checked = on, onCheckedChange = null, enabled = !running)
                }
            }
        }
        if (eligibility.excluded.isNotEmpty()) {
            HorizontalDivider()
            Text("Not a target", style = MaterialTheme.typography.titleSmall)
            eligibility.excluded.forEach { (id, reason) ->
                Column {
                    Text(email(id))
                    Quiet(reason.text)
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun Controls(
    screen: ReplicateScreen,
    eligibility: ReplicateEligibility.Result,
    busy: Boolean,
    onPreview: () -> Unit,
    onReplicate: () -> Unit,
    controller: ReplicateController,
) {
    val anyWork = screen.plans.values.any { it.hasWork }
    FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        if (screen.run.isRunning) OutlinedButton(onClick = { controller.stop() }) { Text("Stop") }
        else {
            Button(onClick = onPreview, enabled = !busy && eligibility.blocked == null) {
                Text(if (screen.run.phase == ReplicatePhase.IDLE) "Preview" else "Preview Again")
            }
            Button(
                onClick = onReplicate,
                enabled =
                    !busy && screen.run.phase == ReplicatePhase.PLANNED &&
                        eligibility.targets.any { screen.plans[it]?.hasWork == true },
            ) {
                Text("Replicate")
            }
        }
    }
    if (screen.run.phase == ReplicatePhase.PLANNED && !anyWork) Quiet("Every account is already in line.")
}

@Composable
private fun ReadingPanel(progress: ReadProgress, email: (String) -> String) {
    val account = email(progress.account)
    Panel(
        when {
            progress.planning -> "Planning $account"
            progress.isReference -> "Reading the reference account"
            else -> "Reading $account"
        }
    ) {
        LinearProgressIndicator(
            progress = { (progress.index - 1f) / progress.count },
            modifier = Modifier.fillMaxWidth(),
        )
        progress.hold?.let { HoldBanner(it) }
        Quiet(
            if (progress.planning) "Target ${progress.index} of ${progress.count}"
            else
                (if (progress.isReference) "$account, " else "") +
                    "account ${progress.index} of ${progress.count}: ${ReplicateText.number(progress.pages)} pages, ${ReplicateText.number(progress.items)} items read"
        )
    }
}

@Composable
private fun ApplyingPanel(progress: ApplyProgress, email: (String) -> String) {
    val context = LocalContext.current
    fun moved(bytes: Long, rate: Double?) =
        Formatter.formatShortFileSize(context, bytes) + " so far" +
            rate?.let { ", " + ThroughputMeter.speed(it) }.orEmpty()
    val account = email(progress.account)
    Panel(if (progress.verifying) "Checking $account" else "Replicating to $account") {
        if (progress.verifying) {
            LinearProgressIndicator(Modifier.fillMaxWidth())
            progress.hold?.let { HoldBanner(it) }
            Quiet("Reading the account again to see what is left and what the copies cost in storage.")
        } else {
            Text("${replicatePhaseLabel(progress.phase)}: ${ReplicateText.number(progress.done)} of ${ReplicateText.number(progress.total)}")
            LinearProgressIndicator(
                progress = { progress.done.toFloat() / maxOf(progress.total, 1) },
                modifier = Modifier.fillMaxWidth(),
            )
            val hold = progress.hold
            if (hold != null) HoldBanner(hold)
            else {
                Quiet("Download: ${moved(progress.bytesDown, progress.rateDown)}")
                Quiet("Upload: ${moved(progress.bytesUp, progress.rateUp)}")
            }
            Quiet(
                "Account ${progress.index} of ${progress.count}" +
                    if (progress.threads > 0) ", ${progress.threads} at a time" else ""
            )
        }
    }
}

@Composable
private fun HoldBanner(hold: RateHold) {
    val next = if (hold.threads > 0) "then trying again with ${hold.threads} at a time" else "then reading again"
    Banner(
        "Waiting ${hold.seconds / 60} min, $next (retry ${hold.retry} of ${hold.of}).",
        title = "Google asked the app to slow down",
    )
}

@Composable
private fun PlanPanel(
    email: String,
    plan: TargetPlan,
    read: SnapshotReport?,
    run: ReplicateRunState,
    id: String,
    planned: Boolean,
    controller: ReplicateController,
    onReviewRemovals: () -> Unit,
    onReviewAlbums: () -> Unit,
) {
    val context = LocalContext.current
    val summary = plan.summary
    Panel(email, trailing = if (plan.hasWork) "Ready to replicate" else "In line") {
        if (plan.alarm) Banner(ReplicateText.ALARM, title = "Look closely at this one", alarm = true)
        read?.let { ReplicateText.readFacts(it, isReference = false) }?.forEach { Warning(it) }
        if (plan.hasWork) {
            Figure(
                "Photos to copy",
                if (summary.copy == 0) "None"
                else "${ReplicateText.number(summary.copy)}, ${Formatter.formatShortFileSize(context, summary.copyBytes)}",
            )
            Figure("Albums to create", ReplicateText.number(summary.albumsCreate))
            Figure(
                "Albums to fill",
                "${ReplicateText.number(summary.albumsFill)}, ${ReplicateText.number(summary.albumAdds)} items to add",
            )
            Figure("Archive changes", ReplicateText.number(summary.archive))
            Figure("Favourite changes", ReplicateText.number(summary.favourite))
            if (summary.copy > 0) Quiet(ReplicateText.DATA_USE)
        } else Quiet("Nothing to copy or change.")
        AlbumNotes(plan, run, id, planned, controller, onReviewAlbums)
        Removals(plan, run, id, planned, controller, onReviewRemovals)
        val skipped = plan.skipped
        if (skipped.targetTrashed + skipped.untitledAlbums + skipped.unhashed + skipped.unreadable > 0) {
            HorizontalDivider()
            if (skipped.targetTrashed > 0)
                Quiet("${ReplicateText.number(skipped.targetTrashed)} already in this account's trash, not restored")
            if (skipped.untitledAlbums > 0)
                Quiet("${ReplicateText.number(skipped.untitledAlbums)} albums without a title, skipped")
            if (skipped.unhashed > 0)
                Quiet("${ReplicateText.number(skipped.unhashed)} items Replicate cannot match by content, skipped")
            if (skipped.unreadable > 0) Quiet(ReplicateText.unreadable(skipped.unreadable))
        }
    }
}

/** Why no album is created, and the titles the run would create or fill: read before running. */
@Composable
private fun AlbumNotes(
    plan: TargetPlan,
    run: ReplicateRunState,
    id: String,
    planned: Boolean,
    controller: ReplicateController,
    onReview: () -> Unit,
) {
    plan.held.albumCreate?.let { Warning(ReplicateText.albumCreateHeld(it)) }
    if (plan.titlesUnread)
        Quiet("The list of album titles could not be read.")
    if (plan.albumsUnlisted && plan.summary.titleFills > 0)
        Quiet(ReplicateText.titleFillsUnlisted(plan.summary.titleFills))
    val create = plan.albumsToCreate
    val paired = plan.albumsPaired
    val byTitle = plan.albumsTitleMatched
    val shared = plan.albumsHeld(AlbumHold.TARGET_SHARED)
    val untitled = plan.albumsHeld(AlbumHold.TARGET_UNTITLED)
    val unknown = plan.albumsHeld(AlbumHold.OTHER)
    val sharedCount = plan.heldSharedCount
    if (create.isEmpty() && paired.isEmpty() && byTitle.isEmpty() && sharedCount == 0 && !plan.holdsUntitled && unknown.isEmpty())
        return
    HorizontalDivider()
    if (create.isNotEmpty()) AlbumList("Albums to create", create, open = false)
    if (paired.isNotEmpty()) {
        AlbumList("Paired by an earlier Replicate", paired)
        Quiet(ReplicateText.PAIRED_ALBUMS)
    }
    if (byTitle.isNotEmpty()) {
        AlbumList("Matched by title", byTitle)
        if (run.confirmsTitleFills(id))
            Confirmed(
                "${ReplicateText.count(byTitle.size, "album")} will get the photos added",
                enabled = planned,
                onUndo = { controller.withdrawTitleFills(id) },
            )
        else {
            Quiet(ReplicateText.TITLE_FILLS_UNCONFIRMED)
            // Nothing to review in a list that does not match the plan's count.
            OutlinedButton(onClick = onReview, enabled = planned && !plan.albumsUnlisted) { Text("Review albums…") }
        }
    }
    if (sharedCount > 0) {
        Warning(ReplicateText.heldShared(sharedCount))
        if (shared.isNotEmpty()) AlbumList("Left alone", shared)
    }
    if (plan.holdsUntitled) {
        Warning(ReplicateText.HELD_UNTITLED)
        if (untitled.isNotEmpty()) AlbumList("Not created", untitled)
    }
    if (unknown.isNotEmpty()) {
        Warning(ReplicateText.heldUnknown(unknown.size))
        AlbumList("Held back", unknown)
    }
}

@Composable
private fun AlbumList(title: String, albums: List<PlanAlbum>, open: Boolean = albums.size <= OPEN_LIMIT) {
    Disclosure("$title (${ReplicateText.number(albums.size)})", open) {
        albums.take(LIST_LIMIT).forEach { album ->
            // A held album adds nothing; what it would have received is what the owner weighs.
            val count = if (album.held == null) album.adds else album.wouldAdd
            Figure(
                album.title.ifEmpty { "Untitled" },
                ReplicateText.count(count, "item") + if (album.held == null) "" else " not added",
            )
        }
        More(albums.size - LIST_LIMIT)
    }
}

@Composable
private fun Removals(
    plan: TargetPlan,
    run: ReplicateRunState,
    id: String,
    planned: Boolean,
    controller: ReplicateController,
    onReview: () -> Unit,
) {
    val summary = plan.summary
    if (summary.trash == 0 && summary.albumRemovals == 0 && plan.held.removals == null) return
    HorizontalDivider()
    Text("Removals", style = MaterialTheme.typography.titleSmall)
    if (plan.held.removals != null) Warning(ReplicateText.REMOVALS_HELD)
    if (summary.trash > 0) {
        when {
            run.confirmsRemovals(id) ->
                Confirmed(
                    "${ReplicateText.count(plan.removalCount, "item")} will be moved to the trash",
                    enabled = planned,
                    onUndo = { controller.withdrawRemovals(id) },
                )
            plan.removalsUnlisted -> Quiet(ReplicateText.removalsUnlisted(summary.trash))
            else -> {
                Quiet(ReplicateText.removalsPlanned(summary.trash))
                OutlinedButton(onClick = onReview, enabled = planned) { Text("Review removals…") }
            }
        }
    }
    if (summary.albumRemovals > 0) Quiet(ReplicateText.albumRemovals(summary.albumRemovals))
}

@Composable
private fun ResultPanel(email: String, result: TargetResult) {
    val context = LocalContext.current
    val size = { bytes: Long -> Formatter.formatShortFileSize(context, bytes) }
    val totals = result.totals
    Panel(email, trailing = ReplicateText.status(result.left)) {
        Figure("Photos copied", ReplicateText.number(totals.copied))
        if (totals.existing > 0) Figure("Already there", ReplicateText.number(totals.existing))
        Figure("Failed", ReplicateText.number(totals.failed))
        Figure(
            "Albums created, filled",
            "${ReplicateText.number(totals.albumsCreated)}, ${ReplicateText.number(totals.albumsFilled)}",
        )
        if (totals.albumsFailed > 0) Figure("Albums that failed", ReplicateText.number(totals.albumsFailed))
        Figure(
            "Archive, favourites changed",
            ReplicateText.flagsChanged(
                totals.archived + totals.unarchived,
                totals.favourited + totals.unfavourited,
                result.flagsUnknown,
            ),
        )
        if (result.removalsConfirmed || result.trashUnknown || totals.trashed > 0)
            Figure("Moved to the trash", ReplicateText.trashed(totals.trashed, result.trashUnknown))
        ReplicateText.resultNotes(totals, result.confirmationLapsed, result.titleFillsLapsed, result.countsAreLowerBound)
            .forEach { if (it.warning) Warning(it.text) else Quiet(it.text) }
        HorizontalDivider()
        val charged = result.charge
        if (charged != null && charged.bytes == 0L && charged.found >= charged.copied)
            Text(ReplicateText.storage(charged, size))
        else Warning(ReplicateText.storage(charged, size))
        result.left?.let { Quiet(ReplicateText.leftReading(it)) }
        if (result.failedAlbums.isNotEmpty())
            Disclosure("Albums that failed", open = false) {
                result.failedAlbums.forEach { Quiet("${it.title}: ${it.message}") }
                More(totals.albumsFailed - result.failedAlbums.size)
                Quiet("A new preview shows whether they still need filling.")
            }
        if (result.failures.isNotEmpty())
            Disclosure("Files that failed", open = false) {
                result.failures.forEach { Quiet("${it.name}: ${it.message}") }
                More(totals.failed - result.failures.size)
            }
    }
}

/** Lists, by file name, what would be moved to the trash. Confirming is the one way it happens. */
@Composable
private fun RemovalWarning(email: String, plan: TargetPlan, onConfirm: () -> Unit, onCancel: () -> Unit) {
    val trash = plan.removals.trash
    val byHand = plan.removals.album
    AlertDialog(
        onDismissRequest = onCancel,
        title = { Text(ReplicateText.removalTitle(trash.size)) },
        text = {
            LazyColumn(Modifier.fillMaxWidth().heightIn(max = 420.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                item { Quiet(email) }
                item { Text(ReplicateText.REMOVAL_BODY) }
                if (plan.alarm) item { Banner(ReplicateText.REMOVAL_ALARM, title = "Look closely", alarm = true) }
                item { Text("To the trash (${ReplicateText.number(trash.size)})", fontWeight = FontWeight.SemiBold) }
                items(trash) { Text(it.name.ifEmpty { "Unnamed file" }) }
                if (byHand.isNotEmpty()) {
                    item {
                        Text(
                            "Not applied: take out of albums by hand (${ReplicateText.number(byHand.size)})",
                            fontWeight = FontWeight.SemiBold,
                        )
                    }
                    items(byHand) { Text("${it.name.ifEmpty { "Unnamed file" }}, in ${it.title}") }
                }
            }
        },
        confirmButton = {
            TextButton(
                onClick = onConfirm,
                enabled = trash.isNotEmpty(),
                colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
            ) {
                Text(ReplicateText.confirmRemovals(trash.size, email))
            }
        },
        dismissButton = { TextButton(onClick = onCancel) { Text("Keep Everything") } },
    )
}

/** Lists, by title, the albums that would get photos added because their title matched. */
@Composable
private fun TitleFillWarning(email: String, plan: TargetPlan, onConfirm: () -> Unit, onCancel: () -> Unit) {
    val albums = plan.albumsTitleMatched
    AlertDialog(
        onDismissRequest = onCancel,
        title = { Text(ReplicateText.titleFillsTitle(albums.size)) },
        text = {
            LazyColumn(Modifier.fillMaxWidth().heightIn(max = 420.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                item { Quiet(email) }
                item { Text(ReplicateText.TITLE_SHEET_INTRO) }
                item { Text(ReplicateText.SHARED_ALBUMS) }
                item {
                    Text("Albums that get photos added (${ReplicateText.number(albums.size)})", fontWeight = FontWeight.SemiBold)
                }
                items(albums) { Figure(it.title.ifEmpty { "Untitled" }, ReplicateText.count(it.adds, "item")) }
            }
        },
        confirmButton = {
            TextButton(onClick = onConfirm, enabled = albums.isNotEmpty()) {
                Text(ReplicateText.confirmTitleFills(albums.size, email))
            }
        },
        dismissButton = { TextButton(onClick = onCancel) { Text("Not Now") } },
    )
}

@Composable
private fun Panel(title: String, trailing: String = "", content: @Composable ColumnScope.() -> Unit) {
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.fillMaxWidth().padding(20.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text(title, style = MaterialTheme.typography.titleMedium)
            if (trailing.isNotEmpty()) Quiet(trailing)
            content()
        }
    }
}

@Composable
private fun Banner(text: String, title: String = "", alarm: Boolean = false) {
    Surface(
        Modifier.fillMaxWidth(),
        color =
            if (alarm) MaterialTheme.colorScheme.errorContainer else MaterialTheme.colorScheme.surfaceVariant,
        contentColor =
            if (alarm) MaterialTheme.colorScheme.onErrorContainer else MaterialTheme.colorScheme.onSurfaceVariant,
        shape = MaterialTheme.shapes.medium,
    ) {
        Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            if (title.isNotEmpty()) Text(title, fontWeight = FontWeight.SemiBold)
            Text(text, style = MaterialTheme.typography.bodyMedium)
        }
    }
}

@Composable
private fun Quiet(text: String) {
    Text(text, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
}

@Composable
private fun Warning(text: String) {
    Text(text, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
}

@Composable
private fun Figure(label: String, value: String) {
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(label, Modifier.weight(1f))
        Text(value, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun Confirmed(text: String, enabled: Boolean, onUndo: () -> Unit) {
    Warning(text)
    TextButton(onClick = onUndo, enabled = enabled) { Text("Undo") }
}

@Composable
private fun Disclosure(title: String, open: Boolean, content: @Composable ColumnScope.() -> Unit) {
    var shown by remember(title) { mutableStateOf(open) }
    Row(
        Modifier.fillMaxWidth()
            .clickable(role = Role.Button) { shown = !shown }
            // A screen reader says whether the list is open; the arrow is for the eye.
            .semantics { stateDescription = if (shown) "Expanded" else "Collapsed" }
            .padding(vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Icon(if (shown) Icons.Rounded.ExpandLess else Icons.Rounded.ExpandMore, null)
        Text(title, Modifier.weight(1f), style = MaterialTheme.typography.titleSmall)
    }
    if (shown) Column(verticalArrangement = Arrangement.spacedBy(4.dp), content = content)
}

@Composable
private fun More(rest: Int) {
    if (rest > 0) Quiet("and ${ReplicateText.number(rest)} more")
}
