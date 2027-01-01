package com.bontecou.syncmd.automation

import android.app.*
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import com.bontecou.syncmd.R
import com.bontecou.syncmd.services.automation.*
import dagger.hilt.android.AndroidEntryPoint
import kotlinx.coroutines.*
import javax.inject.Inject

/** Runs one admitted Sync all with a progress notification, then a summary. Never sticky, scheduled or retried. */
@AndroidEntryPoint
class SyncAllRunService : Service() {
    @Inject lateinit var runner: SyncAllRunner
    @Inject lateinit var approvals: SyncAllApprovalStore
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var active: String? = null
    private var job: Job? = null
    private val manager get() = getSystemService(NotificationManager::class.java)

    override fun onBind(intent: Intent?): IBinder? = null
    override fun onCreate() {
        super.onCreate()
        manager.createNotificationChannel(NotificationChannel(CHANNEL, getString(R.string.sync_all_title), NotificationManager.IMPORTANCE_LOW))
    }
    @OptIn(ExperimentalCoroutinesApi::class, DelicateCoroutinesApi::class)
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val id = intent?.getStringExtra(RUN_ID)
        if (intent?.action == STOP) {
            if (id == active) job?.cancel()
            if (active == null) stopSelf()
            return START_NOT_STICKY
        }
        if (active != null) return START_NOT_STICKY
        val requested = id?.let(SyncAllRuns::take)
        try {
            val notice = progress(SyncAllRun(id.orEmpty(), SyncAllRunState.QUEUED))
            if (Build.VERSION.SDK_INT >= 29) startForeground(NOTIFICATION, notice, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            else startForeground(NOTIFICATION, notice)
        } catch (_: Exception) {
            if (id != null) SyncAllRuns.update(id) { it.copy(state = SyncAllRunState.FAILED) }
            stopSelf(); return START_NOT_STICKY
        }
        if (id == null || requested == null) { stopForeground(STOP_FOREGROUND_REMOVE); stopSelf(); return START_NOT_STICKY }
        active = id
        // ATOMIC: the run is always finished below, even when Stop arrives before its first step.
        job = scope.launch(start = CoroutineStart.ATOMIC) {
            val state = try { ensureActive(); run(id, requested); SyncAllRunState.COMPLETE }
                catch (_: PullAllBusy) { SyncAllRunState.BUSY }
                catch (_: CancellationException) { SyncAllRunState.STOPPED }
                catch (_: Exception) { SyncAllRunState.FAILED }
            withContext(NonCancellable + Dispatchers.Main.immediate) {
                SyncAllRuns.update(id) { it.copy(state = state, current = null) }
                val finished = requireNotNull(SyncAllRuns.latest.value)
                if (finished.results.any { it.action?.outcome in com.bontecou.syncmd.review.syncedOutcomes })
                    com.bontecou.syncmd.review.ReviewPrompts.shared?.countSuccess()
                active = null
                stopForeground(STOP_FOREGROUND_REMOVE)
                runCatching {
                    val returns = requested.approval?.let {
                        BackgroundCallbackDelivery.complete(this@SyncAllRunService, id, it, finished.response(it.request))
                    } == true
                    if (returns) manager.notify(BackgroundCallbackDelivery.notificationTag(id), 0, summary(finished, true))
                    else manager.notify(NOTIFICATION, summary(finished, false))
                }
                VaultWidgets.refresh(this@SyncAllRunService)
                stopSelf()
            }
        }
        return START_NOT_STICKY
    }
    private suspend fun run(id: String, requested: SyncAllJob) {
        SyncAllRuns.update(id) { it.copy(state = SyncAllRunState.RUNNING) }
        runner.run(requested.vaults, requested.request.message,
            authorize = { require(requested.approval?.let(approvals::isCurrent) != false) },
            onStart = { target, total ->
                SyncAllRuns.update(id) { it.copy(total = total, current = target) }
                SyncAllRuns.latest.value?.let { manager.notify(NOTIFICATION, progress(it)) }
            },
            onResult = { result -> SyncAllRuns.update(id) { it.copy(results = it.results + result, current = null) } })
    }
    override fun onTimeout(startId: Int, fgsType: Int) { job?.cancel(); stopSelf() }
    override fun onDestroy() { scope.cancel(); super.onDestroy() }

    private fun builder(open: PendingIntent) = NotificationCompat.Builder(this, CHANNEL).setSmallIcon(R.drawable.ic_m3_sync)
        .setContentTitle(getString(R.string.sync_all_title)).setContentIntent(open).setOnlyAlertOnce(true)
        .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)

    private fun progress(run: SyncAllRun): Notification =
        builder(VaultShortcutActivity.pendingIntent(this, VaultShortcutActivity.SYNC_ALL_REVIEW, null)).setOngoing(true)
            .setContentText(run.current?.let { getString(R.string.sync_all_progress, run.results.size + 1, run.total, it.name) } ?: getString(R.string.sync_all_starting))
            .setProgress(run.total, run.results.size, run.total == 0)
            .addAction(0, getString(R.string.sync_all_stop), stopPendingIntent(this, run.id)).build()

    /** Opens the vault that needs attention (else the one that synced). An unapproved vault opens the approval screen. */
    private fun summary(run: SyncAllRun, returns: Boolean): Notification {
        val attention = run.results.filter { it.outcome == SyncAllOutcome.ATTENTION }
        val subject = attention.firstOrNull() ?: run.results.firstOrNull { it.outcome == SyncAllOutcome.SYNCED }
        val counts = getString(R.string.sync_all_counts, run.count(SyncAllOutcome.SYNCED), run.count(SyncAllOutcome.UNCHANGED), attention.size)
        val text = when (run.state) {
            SyncAllRunState.BUSY -> getString(R.string.sync_all_busy)
            SyncAllRunState.FAILED -> getString(R.string.sync_all_failed)
            SyncAllRunState.STOPPED -> getString(R.string.sync_all_stopped) + "\n" + counts
            else -> counts
        }
        val details = attention.take(5).map { getString(R.string.sync_all_vault_problem, it.target.name, getString(syncAllResultLabel(it))) }
        val builder = builder(open(subject)).setAutoCancel(true).setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText((listOf(text) + details).joinToString("\n")))
        // Android shows three actions at most; the first vault is already the tap target.
        attention.drop(1).take(if (returns) 2 else 3).forEach { builder.addAction(0, it.target.name, open(it)) }
        if (returns) builder.addAction(0, getString(R.string.callback_return), PendingIntent.getActivity(this, run.id.hashCode(),
            BackgroundCallbackDelivery.resultIntent(this, run.id), PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
        return builder.build()
    }
    private fun open(result: SyncAllResult?) = when {
        result == null || !result.approved -> VaultShortcutActivity.pendingIntent(this, VaultShortcutActivity.SYNC_ALL_REVIEW, null)
        else -> VaultShortcutActivity.pendingIntent(this, VaultShortcutActivity.OPEN, result.target.path)
    }

    companion object {
        const val RUN_ID = "run_id"; const val NOTIFICATION = 441
        private const val CHANNEL = "sync-all-actions"; private const val STOP = "com.bontecou.syncmd.STOP_SYNC_ALL"
        fun stopIntent(context: Context, id: String): Intent = Intent(context, SyncAllRunService::class.java).setAction(STOP)
            .setData(android.net.Uri.parse("gitsync-internal://sync-all-stop/$id")).putExtra(RUN_ID, id)
        private fun stopPendingIntent(context: Context, id: String) = PendingIntent.getService(context, 442, stopIntent(context, id),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
    }
}

/** One vault's result in words, shared by the notification and the Sync all screen. */
internal fun syncAllResultLabel(result: SyncAllResult): Int {
    val action = result.action
    return when {
        !result.approved -> R.string.sync_all_not_approved
        result.outcome == SyncAllOutcome.UNCHANGED -> R.string.sync_all_unchanged
        action == null -> R.string.sync_all_unreadable
        action.outcome == RepositoryActionOutcome.LOCAL_COMMIT_SAVED -> R.string.repository_actions_local_saved
        action.problem != null -> com.bontecou.syncmd.ui.screens.problemLabel(action.problem!!)
        else -> com.bontecou.syncmd.ui.screens.resultLabel(action.outcome)
    }
}
