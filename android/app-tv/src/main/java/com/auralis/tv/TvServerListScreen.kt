// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
package com.auralis.tv

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.auralis.core.data.graph.AuralisGraph
import com.auralis.core.designsystem.AuralisRadius
import com.auralis.core.designsystem.AuralisSpacing
import com.auralis.core.designsystem.LocalAuralisTheme
import com.auralis.core.designsystem.R as AuralisR
import com.auralis.core.domain.ServerAccount
import com.auralis.feature.server.ServerListState
import com.auralis.feature.server.maskedUrl
import com.auralis.feature.server.R as ServerR

/**
 * TV-specific server list (remote/D-pad first).
 *
 * The mobile [com.auralis.feature.server.ServerListScreen] uses touch-only Material buttons with no
 * remote focus, which left a fresh TV install stranded: the first-run "Add server" button could not
 * be selected with the remote. This screen mirrors the mobile list but drives every tappable row
 * and action through [Modifier.tvFocusableClick] so D-pad navigation and OK activation work end to
 * end.
 */
@Composable
fun TvServerListScreen(
    graph: AuralisGraph,
    onAdd: () -> Unit,
    onEdit: (ServerAccount) -> Unit,
    onEnter: () -> Unit,
    onBack: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val colors = LocalAuralisTheme.current.colors
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    val state = remember(graph) {
        ServerListState(context, scope, graph, onAdd, onEdit, onEnter)
    }
    val addFocus = remember { FocusRequester() }
    LaunchedEffect(graph) {
        state.load()
        addFocus.requestFocus()
    }
    LaunchedEffect(state.switching) {
        if (!state.switching) addFocus.requestFocus()
    }

    Column(
        modifier = modifier
            .fillMaxSize()
            .background(colors.background),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .height(82.dp)
                .padding(horizontal = 36.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (onBack != null) {
                IconButton(
                    onClick = onBack,
                    modifier = Modifier.tvFocusVisual(RoundedCornerShape(50)),
                ) {
                    Icon(
                        Icons.AutoMirrored.Filled.ArrowBack,
                        contentDescription = stringResource(AuralisR.string.back),
                        tint = colors.primaryText,
                    )
                }
                Spacer(Modifier.width(18.dp))
            }
            Text(
                text = stringResource(AuralisR.string.servers),
                style = MaterialTheme.typography.headlineMedium,
                fontWeight = FontWeight.SemiBold,
                color = colors.primaryText,
                modifier = Modifier.weight(1f),
            )
            Button(
                onClick = { state.add() },
                modifier = Modifier.focusRequester(addFocus).tvFocusVisual(RoundedCornerShape(22.dp)),
            ) {
                Icon(Icons.Filled.Add, contentDescription = null, modifier = Modifier.size(18.dp))
                Spacer(Modifier.width(AuralisSpacing.small))
                Text(stringResource(ServerR.string.server_add_header_button))
            }
        }
        HorizontalDivider(color = colors.separator)
        state.lastError?.let { error ->
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 36.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(error, color = colors.error, modifier = Modifier.weight(1f))
                TextButton(
                    onClick = { state.load() },
                    modifier = Modifier.tvFocusVisual(RoundedCornerShape(22.dp)),
                ) { Text(stringResource(AuralisR.string.retry)) }
            }
        }

        when {
            state.switching -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                CircularProgressIndicator(color = colors.accent)
            }
            state.lastError != null && state.servers.isEmpty() -> Unit
            !state.loaded -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                CircularProgressIndicator(color = colors.accent)
            }

            state.servers.isEmpty() -> Column(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(AuralisSpacing.xLarge),
                verticalArrangement = Arrangement.Center,
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Text(
                    stringResource(ServerR.string.server_empty_title),
                    style = MaterialTheme.typography.titleMedium,
                    color = colors.primaryText,
                )
                Spacer(Modifier.height(AuralisSpacing.small))
                Text(
                    stringResource(ServerR.string.server_empty_desc_1),
                    style = MaterialTheme.typography.bodyMedium,
                    color = colors.secondaryText,
                )
                Spacer(Modifier.height(AuralisSpacing.medium))
                Text(
                    stringResource(ServerR.string.server_empty_desc_2),
                    style = MaterialTheme.typography.bodyMedium,
                    color = colors.secondaryText,
                )
                Spacer(Modifier.height(AuralisSpacing.xLarge))
                Button(
                    onClick = { state.add() },
                    modifier = Modifier.tvFocusVisual(RoundedCornerShape(22.dp)),
                ) {
                    Icon(Icons.Filled.Add, contentDescription = null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(AuralisSpacing.small))
                    Text(stringResource(AuralisR.string.add_server))
                }
            }

            else -> LazyColumn(Modifier.fillMaxSize()) {
                items(state.servers, key = { it.id.value }) { account ->
                    TvServerRow(
                        account = account,
                        isActive = account.id.value == state.activeServerId,
                        routeLabel = state.routeLabel(account),
                        onClick = { state.switchTo(account) },
                        onEdit = { state.edit(account) },
                        onDelete = { state.requestDelete(account) },
                    )
                }
            }
        }
    }

    val deleteTarget = state.pendingDelete
    if (deleteTarget != null) {
        AlertDialog(
            onDismissRequest = { state.dismissDelete() },
            title = { Text(stringResource(ServerR.string.server_delete_title), color = colors.primaryText) },
            text = {
                Text(
                    stringResource(ServerR.string.server_delete_message),
                    color = colors.secondaryText,
                )
            },
            confirmButton = {
                TextButton(onClick = { state.confirmDelete() }, modifier = Modifier.tvFocusVisual(RoundedCornerShape(22.dp))) {
                    Text(
                        stringResource(AuralisR.string.delete),
                        color = colors.error,
                        fontWeight = FontWeight.SemiBold,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { state.dismissDelete() }, modifier = Modifier.tvFocusVisual(RoundedCornerShape(22.dp))) {
                    Text(stringResource(AuralisR.string.cancel), color = colors.primaryText)
                }
            },
            containerColor = colors.surface,
        )
    }
}

@Composable
private fun TvServerRow(
    account: ServerAccount,
    isActive: Boolean,
    routeLabel: String?,
    onClick: () -> Unit,
    onEdit: () -> Unit,
    onDelete: () -> Unit,
) {
    val colors = LocalAuralisTheme.current.colors
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = 36.dp, top = AuralisSpacing.medium, bottom = AuralisSpacing.medium),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f).tvFocusableClick(shape = RoundedCornerShape(AuralisRadius.medium), onClick = onClick).padding(AuralisSpacing.small)) {
            Text(
                account.displayName,
                style = MaterialTheme.typography.bodyLarge,
                fontWeight = if (isActive) FontWeight.SemiBold else FontWeight.Normal,
                color = colors.primaryText,
                maxLines = 1,
            )
            Text(
                buildString {
                    append(maskedUrl(account.baseUrl))
                    if (routeLabel != null) append(" · $routeLabel")
                },
                style = MaterialTheme.typography.bodySmall,
                color = colors.secondaryText,
                maxLines = 1,
            )
        }
        if (isActive) {
            Spacer(Modifier.width(AuralisSpacing.small))
            Icon(
                Icons.Filled.CheckCircle,
                contentDescription = stringResource(ServerR.string.server_active_icon),
                tint = colors.accent,
                modifier = Modifier.size(18.dp),
            )
        }
        IconButton(
            onClick = onEdit,
            modifier = Modifier.tvFocusVisual(RoundedCornerShape(50)),
        ) {
            Icon(
                Icons.Filled.Edit,
                contentDescription = stringResource(ServerR.string.server_edit_icon),
                tint = colors.secondaryText,
            )
        }
        IconButton(
            onClick = onDelete,
            modifier = Modifier.tvFocusVisual(RoundedCornerShape(50)),
        ) {
            Icon(
                Icons.Filled.Delete,
                contentDescription = stringResource(ServerR.string.server_delete_icon),
                tint = colors.error,
            )
        }
    }
    HorizontalDivider(color = colors.separator)
}
