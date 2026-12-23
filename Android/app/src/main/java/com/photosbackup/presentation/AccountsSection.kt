package com.photosbackup.presentation

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.photosbackup.data.Account
import com.photosbackup.data.BackupState

/** "person@example.com · 3 to back up", or why nothing goes to the account. */
internal fun accountLine(state: BackupState, account: Account): String {
    if (!account.included) return "Not included in backups"
    if (account.signInNeeded)
        return if (state.automatic.enabled) "Sign in again. Automatic backups skip this account until then."
        else "Sign in again"
    val waiting = state.items.count { it.needsWork(account.id) }
    return when {
        waiting > 0 -> "$waiting to back up"
        state.items.isEmpty() -> "Nothing selected yet"
        else -> "Selection backed up"
    }
}

/** Every account, its "Include in backups" switch, and what can be done to it. */
@Composable
internal fun ColumnScope.AccountsSettings(
    state: BackupState,
    busy: Boolean,
    onInclude: (Account, Boolean) -> Unit,
    onSignInAgain: (Account) -> Unit,
    onRemove: (Account) -> Unit,
    onAdd: () -> Unit,
) {
    var removing by remember { mutableStateOf<Account?>(null) }
    if (state.accounts.isEmpty()) Text("No account connected")
    state.accounts.forEach { account ->
        AccountEntry(state, account, busy, onInclude, onSignInAgain) { removing = account }
        HorizontalDivider()
    }
    if (state.accounts.isEmpty())
        Button(onClick = onAdd, enabled = !busy) { Text("Connect Google Photos") }
    else {
        Text(
            "Each backup goes to every included account, one after another. An added account starts switched off: check its storage first if your uploads count against it (a free Google account has 15 GB, shared with Gmail and Drive).",
            style = MaterialTheme.typography.bodyMedium,
        )
        OutlinedButton(onClick = onAdd, enabled = !busy) { Text("Add account") }
    }
    removing?.let { account ->
        AlertDialog(
            onDismissRequest = { removing = null },
            title = { Text("Remove this account?") },
            text = {
                Text(
                    "${account.email}: its sign-in and its backup history on this phone are deleted. Replicate keeps its record of what it paired, without album titles, for if you add it again: content hashes, album ids and a short hash of each address. A record whose titles cannot be removed is deleted instead. Photos already in Google Photos stay there, and your selection and other accounts are not touched. Adding it again checks each item with Google instead of sending it twice, but creates new albums for device folders.",
                )
            },
            confirmButton = {
                TextButton(onClick = { removing = null; onRemove(account) }) { Text("Remove") }
            },
            dismissButton = { TextButton(onClick = { removing = null }) { Text("Cancel") } },
        )
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun AccountEntry(
    state: BackupState,
    account: Account,
    busy: Boolean,
    onInclude: (Account, Boolean) -> Unit,
    onSignInAgain: (Account) -> Unit,
    onRemove: () -> Unit,
) {
    Column(Modifier.fillMaxWidth()) {
        Text(
            account.email,
            style = MaterialTheme.typography.titleSmall,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
        Text(
            accountLine(state, account),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Row(
            Modifier.fillMaxWidth().toggleable(
                value = account.included,
                enabled = !busy,
                role = Role.Switch,
                onValueChange = { onInclude(account, it) },
            ).padding(vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text("Include in backups", Modifier.weight(1f))
            Switch(checked = account.included, onCheckedChange = null, enabled = !busy)
        }
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            TextButton(onClick = { onSignInAgain(account) }, enabled = !busy) { Text("Sign in again") }
            TextButton(onClick = onRemove, enabled = !busy) { Text("Remove account") }
        }
    }
}
