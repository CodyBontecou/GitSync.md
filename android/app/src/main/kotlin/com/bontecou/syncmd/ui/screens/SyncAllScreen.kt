package com.bontecou.syncmd.ui.screens

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import com.bontecou.syncmd.R
import com.bontecou.syncmd.automation.SyncAllRun
import com.bontecou.syncmd.automation.SyncAllRunState
import com.bontecou.syncmd.automation.syncAllResultLabel
import com.bontecou.syncmd.services.automation.*
import com.bontecou.syncmd.ui.components.SettingsCard
import com.bontecou.syncmd.ui.theme.*
import com.bontecou.syncmd.ui.viewmodels.SyncAllViewModel

/**
 * Sync all for the launcher shortcut and automation apps: shows every vault and what will happen, runs only after
 * a tap, and holds the approvals that let the shortcut or a link run without asking again.
 */
@Composable
fun SyncAllScreen(model: SyncAllViewModel, onBack: () -> Unit, onOpenVault: (String) -> Unit) {
    val state by model.state.collectAsState()
    val context = LocalContext.current
    var approveLauncher by remember { mutableStateOf<SyncAllReview?>(null) }
    var createLink by remember { mutableStateOf<SyncAllReview?>(null) }
    var revoke by remember { mutableStateOf<String?>(null) }
    // Silent runs report only through a notification, so ask for that permission with the approval.
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { }
    fun askForNotifications() {
        if (Build.VERSION.SDK_INT >= 33 && ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
            permission.launch(Manifest.permission.POST_NOTIFICATIONS)
    }
    fun close() { model.close(); onBack() }
    BackHandler { close() }
    val c = M3.colors
    val side = Modifier.padding(start = 16.dp, end = 16.dp, top = 12.dp)
    Column(Modifier.fillMaxSize().background(c.surface).testTag("sync-all-screen")) {
        M3TopBar(stringResource(R.string.sync_all_title), onBack = ::close, backLabel = stringResource(R.string.pull_all_back))
        LazyColumn(Modifier.weight(1f).testTag("sync-all-list"), contentPadding = PaddingValues(bottom = 24.dp)) {
            item { Text(stringResource(if (state.request != null) R.string.sync_all_request_scope else R.string.sync_all_scope),
                Modifier.padding(start = 20.dp, end = 20.dp, top = 4.dp), style = M3Type.body, color = c.onVar) }
            if (state.rejectedIncoming) item { M3Note(stringResource(R.string.callback_busy), side, tone = M3NoteTone.Warn) }
            if (state.request?.problem != null) item { M3Note(stringResource(R.string.sync_all_request_invalid), side, tone = M3NoteTone.Warn) }
            if (state.busy) item { M3Note(stringResource(R.string.sync_all_busy), side, tone = M3NoteTone.Warn) }
            if (state.failed) item { M3Note(stringResource(R.string.sync_all_failed), side, tone = M3NoteTone.Warn) }
            state.shownRun?.takeIf { !it.busy }?.let { run -> item { Summary(run, side) } }
            if (state.deliveryFailed) item { M3Note(stringResource(R.string.callback_delivery_failed), side, tone = M3NoteTone.Warn) }
            if (state.returned) item { M3Note(stringResource(R.string.callback_returned), side, tone = M3NoteTone.Ok) }
            item { M3Note(stringResource(R.string.settings_m3_sc_writes), side, tone = M3NoteTone.Ahead, icon = R.drawable.ic_m3_warning) }
            item {
                if (state.request == null) M3TextField(state.message, model::message, stringResource(R.string.repository_actions_message),
                    side.testTag("sync-all-message"), enabled = !state.running)
                else Text(stringResource(R.string.sync_all_message_used, state.message), Modifier.padding(start = 20.dp, end = 20.dp, top = 12.dp).testTag("sync-all-request-message"),
                    style = M3Type.body, color = c.on)
            }
            state.request?.let { request -> item {
                Column(Modifier.padding(start = 20.dp, end = 20.dp, top = 12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    request.success?.let { Text(stringResource(R.string.callback_success_destination, RepositoryCallbackProtocol.displayDestination(it)), style = M3Type.meta, color = c.onVar) }
                    (request.error ?: request.success)?.let { Text(stringResource(R.string.callback_error_destination, RepositoryCallbackProtocol.displayDestination(it)), style = M3Type.meta, color = c.onVar) }
                    if (request.success == null && request.error == null) Text(stringResource(R.string.callback_no_destination), style = M3Type.bodySmall, color = c.onVar)
                }
            } }
            item { M3SectionLabel(stringResource(R.string.sync_all_vaults)) }
            val review = state.review
            if (review == null) item { if (state.loading) M3IndeterminateProgressBar(Modifier.padding(horizontal = 20.dp)) }
            else {
                val vaults = review.vaults.map { it.plan.target to it.plan } + review.unavailable.map { it to null }
                if (vaults.isEmpty()) item { M3Note(stringResource(R.string.sync_all_none), side, tone = M3NoteTone.Muted) }
                itemsIndexed(vaults, key = { _, it -> it.first.path }) { index, (target, plan) ->
                    val result = state.shownRun?.results?.firstOrNull { it.target.path == target.path }
                    VaultRow(target, plan, result, state.shownRun?.current?.path == target.path, { onOpenVault(target.path) },
                        Modifier.padding(horizontal = 16.dp).m3GroupedItem(index, vaults.size, c.cLow).m3TopDivider(index > 0, c.outlineVar))
                }
            }
            item { M3SectionLabel(stringResource(R.string.sync_all_without_asking)) }
            item {
                SettingsCard {
                    M3SettingsRow(stringResource(R.string.sync_all_launcher), Modifier.testTag("sync-all-launcher"), subtitle = stringResource(R.string.sync_all_launcher_sub),
                        checked = state.launcher != null, enabled = state.launcher != null || state.canApprove,
                        onCheckedChange = { on -> if (on) approveLauncher = state.review else state.launcher?.let { model.revoke(it.id) } })
                    M3SettingsRow(stringResource(R.string.sync_all_link_create), Modifier.testTag("sync-all-link-create"), divider = true, chevron = true,
                        enabled = state.canApprove, onClick = { createLink = state.review })
                }
            }
            if (state.launcherOutdated) item { M3Note(stringResource(R.string.sync_all_launcher_changed), side, tone = M3NoteTone.Ahead, action = {
                M3Button(stringResource(R.string.sync_all_approve_again), { approveLauncher = state.review }, Modifier.testTag("sync-all-approve-again"),
                    style = M3ButtonStyle.Outlined, size = M3ButtonSize.Small, enabled = state.canApprove)
            }) }
            state.copiedLink?.let { id -> item { M3Note(stringResource(R.string.callback_link_copied, id.take(8)), side, tone = M3NoteTone.Ok) } }
            if (state.links.isNotEmpty()) item { M3SectionLabel(stringResource(R.string.settings_m3_sc_links)) }
            itemsIndexed(state.links, key = { _, it -> it.id }) { _, link ->
                SettingsCard(top = 8.dp) {
                    M3ListRow(stringResource(R.string.settings_m3_sc_link_identity, link.id.take(8),
                        java.text.DateFormat.getDateTimeInstance(java.text.DateFormat.MEDIUM, java.text.DateFormat.SHORT).format(java.util.Date(link.created))),
                        meta = stringResource(R.string.sync_all_message_used, link.request.message), metaMono = false, trailing = {
                            M3Button(stringResource(R.string.settings_m3_sc_revoke_link), { revoke = link.id }, Modifier.testTag("sync-all-link-revoke"), style = M3ButtonStyle.Text, destructive = true)
                        })
                }
            }
        }
        M3BottomActionBar {
            val run = state.run
            when {
                run?.busy == true -> {
                    M3ProgressBar(if (run.total == 0) 0f else run.results.size.toFloat() / run.total, Modifier.padding(bottom = 12.dp), description = stringResource(R.string.sync_all_running))
                    M3Button(stringResource(R.string.sync_all_stop), model::stop, Modifier.fillMaxWidth().testTag("sync-all-stop"), style = M3ButtonStyle.Outlined,
                        size = M3ButtonSize.Large, icon = R.drawable.ic_m3_stop)
                }
                state.request != null && state.response != null -> {
                    if (state.destination != null && !state.returned) M3Button(stringResource(R.string.callback_return), model::returnToCaller,
                        Modifier.fillMaxWidth().testTag("sync-all-return"), size = M3ButtonSize.Large)
                    M3Button(stringResource(R.string.callback_close), ::close, Modifier.fillMaxWidth().testTag("sync-all-close"), style = M3ButtonStyle.Text)
                }
                else -> {
                    M3Button(stringResource(if (state.request != null) R.string.callback_run else R.string.sync_all_run), { state.review?.let(model::run) },
                        Modifier.fillMaxWidth().testTag("sync-all-run"), size = M3ButtonSize.Large, icon = R.drawable.ic_m3_sync, enabled = state.canRun)
                    if (state.request != null) M3Button(stringResource(R.string.callback_cancel), model::cancelRequest,
                        Modifier.fillMaxWidth().testTag("sync-all-cancel"), style = M3ButtonStyle.Text)
                }
            }
        }
    }
    approveLauncher?.let { reviewed -> Consent(R.string.sync_all_launcher, R.string.sync_all_launcher_consent, reviewed, state.message, R.string.sync_all_approve,
        "sync-all-launcher-confirm", { approveLauncher = null }) { askForNotifications(); model.approveLauncher(reviewed) } }
    createLink?.let { reviewed -> Consent(R.string.sync_all_link_create, R.string.sync_all_link_consent, reviewed, state.message, R.string.callback_copy_authorized,
        "sync-all-link-confirm", { createLink = null }) { askForNotifications(); model.createLink(reviewed) } }
    revoke?.let { id ->
        M3Dialog(onDismissRequest = { revoke = null }, title = stringResource(R.string.callback_grant_revoke), icon = R.drawable.ic_m3_warning, iconTint = c.error,
            text = stringResource(R.string.callback_grant_revoke_scope)) {
            M3DialogAction(stringResource(R.string.repository_actions_cancel), { revoke = null })
            M3DialogAction(stringResource(R.string.settings_m3_sc_revoke_link), { revoke = null; model.revoke(id) }, Modifier.testTag("sync-all-link-revoke-confirm"), destructive = true)
        }
    }
}

@Composable
private fun Consent(title: Int, body: Int, reviewed: SyncAllReview, message: String, confirm: Int, tag: String, onDismiss: () -> Unit, onConfirm: () -> Unit) {
    M3Dialog(onDismissRequest = onDismiss, title = stringResource(title), content = {
        Text(reviewed.vaults.joinToString(", ") { it.plan.target.name }, style = M3Type.bodyStrong, color = M3.colors.on)
        Text(stringResource(R.string.sync_all_message_used, message), Modifier.padding(top = 4.dp), style = M3Type.bodySmall, color = M3.colors.onVar)
        Text(stringResource(body), Modifier.padding(top = 12.dp))
    }) {
        M3DialogAction(stringResource(R.string.repository_actions_cancel), onDismiss)
        M3DialogAction(stringResource(confirm), { onDismiss(); onConfirm() }, Modifier.testTag(tag), filled = true)
    }
}

@Composable
private fun Summary(run: SyncAllRun, modifier: Modifier) {
    val attention = run.count(SyncAllOutcome.ATTENTION)
    val counts = stringResource(R.string.sync_all_counts, run.count(SyncAllOutcome.SYNCED), run.count(SyncAllOutcome.UNCHANGED), attention)
    val (text, tone) = when (run.state) {
        SyncAllRunState.COMPLETE -> counts to if (attention > 0) M3NoteTone.Ahead else M3NoteTone.Ok
        SyncAllRunState.STOPPED -> "${stringResource(R.string.sync_all_stopped)}\n$counts" to M3NoteTone.Ahead
        SyncAllRunState.BUSY -> stringResource(R.string.sync_all_busy) to M3NoteTone.Warn
        else -> stringResource(R.string.sync_all_failed) to M3NoteTone.Warn
    }
    M3Note(text, modifier.testTag("sync-all-summary").semantics { liveRegion = LiveRegionMode.Polite }, tone = tone)
}

/** Name and the branch it pushes to, then this run's result. Opens the vault. */
@Composable
private fun VaultRow(target: PullAllTarget, plan: RepositoryActionPlan?, result: SyncAllResult?, running: Boolean, onOpen: () -> Unit, modifier: Modifier) {
    val c = M3.colors
    Column(modifier) {
        M3ListRow(target.name, Modifier.testTag("sync-all-vault-${target.name}"), meta = when {
            plan == null -> stringResource(R.string.sync_all_unreadable)
            plan.remote == null -> upstreamLabel(R.string.settings_m3_sc_upstream, null, null)
            else -> "${plan.branch ?: "HEAD"} → ${plan.remote}/${plan.remoteBranch ?: "—"}"
        }, metaMono = plan?.remote != null, trailing = { M3Chevron() }, onClick = onOpen)
        val label = when { running -> R.string.sync_all_running; result == null -> null
            result.outcome == SyncAllOutcome.SYNCED -> resultLabel(result.action!!.outcome); else -> syncAllResultLabel(result) }
        if (label != null) Text(stringResource(label), Modifier.padding(start = 16.dp, end = 16.dp, bottom = 12.dp).testTag("sync-all-result-${target.name}"), style = M3Type.bodySmall,
            color = when (result?.outcome) { SyncAllOutcome.SYNCED -> c.ok; SyncAllOutcome.ATTENTION -> c.tertiary; else -> c.onVar })
    }
}
