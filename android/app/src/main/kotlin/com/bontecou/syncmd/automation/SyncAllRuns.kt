package com.bontecou.syncmd.automation

import android.content.Context
import android.content.Intent
import android.widget.Toast
import com.bontecou.syncmd.R
import com.bontecou.syncmd.services.automation.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.UUID

enum class SyncAllRunState { QUEUED, RUNNING, COMPLETE, STOPPED, BUSY, FAILED }
/** What one admitted run may touch. [approval] is the saved permission, or null for a run a person just confirmed. */
data class SyncAllJob(val vaults: List<SyncAllVault>, val request: RepositoryCallbackRequest, val approval: SyncAllApproval? = null) {
    override fun toString() = "SyncAllJob(vaults=${vaults.size})"
}
data class SyncAllRun(val id: String, val state: SyncAllRunState, val total: Int = 0, val current: PullAllTarget? = null,
    val results: List<SyncAllResult> = emptyList()) {
    val busy get() = state == SyncAllRunState.QUEUED || state == SyncAllRunState.RUNNING
    fun count(outcome: SyncAllOutcome) = results.count { it.outcome == outcome }
    fun response(request: RepositoryCallbackRequest): RepositoryCallbackResponse = when (state) {
        SyncAllRunState.COMPLETE -> RepositoryCallbackProtocol.response(request, results)
        SyncAllRunState.BUSY -> RepositoryCallbackProtocol.failure(request, CallbackProblem.BUSY)
        SyncAllRunState.STOPPED -> RepositoryCallbackProtocol.failure(request, CallbackProblem.INTERRUPTED)
        else -> RepositoryCallbackProtocol.failure(request, CallbackProblem.FAILED)
    }
}

/** Process memory only: a run is admitted once, and restarting the app can never repeat it. */
object SyncAllRuns {
    private val mutable = MutableStateFlow<SyncAllRun?>(null)
    /** The running or latest run of this process. */
    val latest = mutable.asStateFlow()
    private var job: SyncAllJob? = null

    /** Admits and starts a run, or throws [PullAllBusy] when one is already going. */
    fun start(context: Context, requested: SyncAllJob, dispatch: (Intent) -> Unit = { checkNotNull(context.startForegroundService(it)) }): String {
        val run = synchronized(this) {
            if (mutable.value?.busy == true) throw PullAllBusy()
            SyncAllRun(UUID.randomUUID().toString(), SyncAllRunState.QUEUED).also { mutable.value = it; job = requested }
        }
        try { dispatch(Intent(context, SyncAllRunService::class.java).putExtra(SyncAllRunService.RUN_ID, run.id)) }
        catch (failure: Exception) { take(run.id); update(run.id) { it.copy(state = SyncAllRunState.FAILED) }; throw failure }
        return run.id
    }
    @Synchronized internal fun take(id: String): SyncAllJob? = if (mutable.value?.id == id) job.also { job = null } else null
    @Synchronized internal fun update(id: String, change: (SyncAllRun) -> SyncAllRun) { mutable.value?.takeIf { it.id == id }?.let { mutable.value = change(it) } }

    /** The launcher shortcut. Returns false when it isn't approved for silent runs, so the app has to ask first. */
    fun fromLauncher(context: Context): Boolean {
        val approval = runCatching { SyncAllApprovalStore(context).launcher() }.getOrNull() ?: return false
        try { start(context, SyncAllJob(approval.vaults, approval.request, approval)) }
        catch (failure: Exception) { toast(context, failure) }
        return true
    }
    /** An authorized `sync-all` link. A run that can't start still reports back to the calling app. */
    fun fromLink(context: Context, approval: SyncAllApproval) {
        try { start(context, SyncAllJob(approval.vaults, approval.request, approval)) }
        catch (failure: Exception) {
            val problem = if (failure is PullAllBusy) CallbackProblem.BUSY else CallbackProblem.FAILED
            val id = UUID.randomUUID().toString()
            val returns = BackgroundCallbackDelivery.complete(context, id, approval, RepositoryCallbackProtocol.failure(approval.request, problem))
            BackgroundCallbackDelivery.notifyFailure(context, id, returns, problem)
            toast(context, failure)
        }
    }
    private fun toast(context: Context, failure: Exception) =
        Toast.makeText(context, if (failure is PullAllBusy) R.string.sync_all_busy else R.string.sync_all_failed, Toast.LENGTH_LONG).show()
}
