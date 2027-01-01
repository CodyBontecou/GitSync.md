package com.bontecou.syncmd.ui.viewmodels

import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.bontecou.syncmd.automation.*
import com.bontecou.syncmd.services.automation.*
import dagger.hilt.android.lifecycle.HiltViewModel
import dagger.hilt.android.qualifiers.ApplicationContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import javax.inject.Inject

/** Review and approval for Sync all outside Home. Runs go to [SyncAllRunService], so leaving the screen doesn't stop them. */
@HiltViewModel
class SyncAllViewModel(private val review: suspend () -> SyncAllReview, private val approvals: SyncAllApprovalStore,
    private val startRun: (SyncAllJob) -> String, private val stopRun: (String) -> Unit,
    private val copyLink: (String) -> Unit, private val deliver: (String) -> Unit) : ViewModel() {
    @Inject constructor(@ApplicationContext context: Context, runner: SyncAllRunner, approvals: SyncAllApprovalStore) : this(runner::review, approvals,
        { SyncAllRuns.start(context, it) }, { context.startService(SyncAllRunService.stopIntent(context, it)) },
        { link ->
            val clip = android.content.ClipData.newPlainText("GitSync.md authorized link", link)
            clip.description.extras = android.os.PersistableBundle().apply { putBoolean("android.content.extra.IS_SENSITIVE", true) }
            (context.getSystemService(Context.CLIPBOARD_SERVICE) as android.content.ClipboardManager).setPrimaryClip(clip)
        },
        { url -> context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addCategory(Intent.CATEGORY_BROWSABLE).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) })

    data class State(
        /** What another app asked for; null when a person opened this screen. */
        val request: RepositoryCallbackRequest? = null,
        val message: String = RepositoryCallbackProtocol.DEFAULT_MESSAGE,
        val loading: Boolean = false,
        val review: SyncAllReview? = null,
        val run: SyncAllRun? = null,
        /** The run started for [request]; its result is what goes back to the caller. */
        val requestRun: String? = null,
        val response: RepositoryCallbackResponse? = null,
        val returned: Boolean = false, val deliveryFailed: Boolean = false, val rejectedIncoming: Boolean = false,
        val launcher: SyncAllApproval? = null, val links: List<SyncAllApproval> = emptyList(),
        val copiedLink: String? = null, val failed: Boolean = false, val busy: Boolean = false,
    ) {
        val running get() = run?.busy == true
        /** The run to show. A request's review never shows an earlier run's results as if they were its own. */
        val shownRun get() = run?.takeIf { it.busy || request == null || it.id == requestRun }
        val messageValid get() = message.isNotBlank() && message.length <= 65536 && '\u0000' !in message
        val canApprove get() = !loading && !running && messageValid && !review?.vaults.isNullOrEmpty()
        /** A request is answered once: after that its run can't be repeated from here. */
        val canRun get() = canApprove && response == null
        val launcherOutdated get() = launcher != null && review != null && launcher.vaults.toSet() != review.vaults.toSet()
        val destination get() = if (request != null && response != null) RepositoryCallbackProtocol.destination(request, response) else null
    }
    private val mutable = MutableStateFlow(State())
    val state = mutable.asStateFlow()
    private var job: Job? = null

    init {
        viewModelScope.launch { SyncAllRuns.latest.collect { run ->
            val before = mutable.value
            val response = if (run != null && !run.busy && run.id == before.requestRun && before.response == null) before.request?.let(run::response) else before.response
            mutable.value = before.copy(run = run, response = response)
        } }
    }

    /** Opened by a person: the launcher shortcut, Widget & shortcuts, or a notification. Keeps an unanswered request. */
    fun open() {
        if (mutable.value.request == null || mutable.value.response != null) mutable.value = State(run = mutable.value.run)
        reload()
    }
    fun accept(incoming: RepositoryCallbackIncoming) {
        val request = incoming.request?.takeIf { it.allVaults } ?: return
        val before = mutable.value
        if (before.request != null && before.response == null) { mutable.value = before.copy(rejectedIncoming = true); return }
        mutable.value = State(request = request, message = request.message, run = before.run,
            response = request.problem?.let { RepositoryCallbackProtocol.failure(request, it) })
        reload()
    }
    fun reload() {
        job?.cancel()
        mutable.value = mutable.value.copy(loading = true, failed = false)
        job = viewModelScope.launch {
            val review = try { withContext(Dispatchers.IO) { review.invoke() } } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { null }
            mutable.value = mutable.value.copy(loading = false, review = review, failed = review == null)
            refreshApprovals()
        }
    }
    fun message(value: String) { if (mutable.value.request == null) mutable.value = mutable.value.copy(message = value) }

    /** [reviewed] is what the person saw when they confirmed; vaults that changed since are skipped by the run. */
    fun run(reviewed: SyncAllReview) {
        val before = mutable.value
        if (!before.canRun || before.review != reviewed) return
        try {
            val request = request()
            // start() publishes the run at once, so link it to the request in the same main-thread turn.
            val id = startRun(SyncAllJob(reviewed.vaults, request))
            mutable.value = mutable.value.copy(requestRun = id.takeIf { before.request != null }, failed = false, busy = false)
        } catch (_: PullAllBusy) { mutable.value = mutable.value.copy(busy = true)
        } catch (_: Exception) { mutable.value = mutable.value.copy(failed = true) }
    }
    fun stop() { mutable.value.run?.takeIf { it.busy }?.let { stopRun(it.id) } }
    fun cancelRequest() {
        val before = mutable.value; val request = before.request ?: return
        if (before.requestRun == null && before.response == null) mutable.value = before.copy(response = RepositoryCallbackProtocol.failure(request, CallbackProblem.CANCELLED))
    }
    /** Leaving drops an unanswered request, but not a run that already started. */
    fun close() { mutable.value = State(run = mutable.value.run) }
    fun returnToCaller() {
        val before = mutable.value; val destination = before.destination ?: return
        if (before.returned) return
        mutable.value = before.copy(returned = true, deliveryFailed = false)
        try { deliver(destination) } catch (_: Exception) { mutable.value = mutable.value.copy(returned = false, deliveryFailed = true) }
    }

    fun approveLauncher(reviewed: SyncAllReview) = change(reviewed) { approvals.approveLauncher(reviewed.vaults, request()); null }
    fun createLink(reviewed: SyncAllReview) = change(reviewed) {
        val issued = approvals.issueLink(reviewed.vaults, request())
        try { withContext(Dispatchers.Main.immediate) { copyLink(issued.link) } } catch (failure: Exception) { approvals.revoke(issued.approval.id); throw failure }
        issued.approval.id
    }
    fun revoke(id: String) { viewModelScope.launch {
        val revoked = withContext(Dispatchers.IO) { runCatching { approvals.revoke(id) }.isSuccess }
        mutable.value = mutable.value.copy(failed = !revoked, copiedLink = mutable.value.copiedLink?.takeIf { it != id })
        refreshApprovals()
    } }

    private fun change(reviewed: SyncAllReview, action: suspend () -> String?) {
        val before = mutable.value
        if (!before.canApprove || before.review != reviewed) return
        viewModelScope.launch {
            val result = withContext(Dispatchers.IO) { runCatching { action() } }
            mutable.value = mutable.value.copy(failed = result.isFailure, copiedLink = result.getOrNull() ?: mutable.value.copiedLink)
            refreshApprovals()
        }
    }
    private suspend fun refreshApprovals() {
        val (launcher, links) = withContext(Dispatchers.IO) { approvals.launcher() to approvals.links() }
        mutable.value = mutable.value.copy(launcher = launcher, links = links)
    }
    private fun request() = mutable.value.let { state -> state.request ?: RepositoryCallbackRequest(RepositoryCallbackProtocol.SYNC_ALL, RepositoryAction.SYNC, null, state.message, null, null) }
}
