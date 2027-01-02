package com.bontecou.syncmd.ui.viewmodels

import androidx.lifecycle.ViewModel
import androidx.annotation.StringRes
import androidx.lifecycle.viewModelScope
import com.bontecou.syncmd.R
import com.bontecou.syncmd.data.models.PushConfig
import com.bontecou.syncmd.data.models.UnifiedDiffResult
import com.bontecou.syncmd.services.git.BranchService
import com.bontecou.syncmd.services.git.DiffService
import com.bontecou.syncmd.services.git.DiscardReview
import com.bontecou.syncmd.services.git.PushService
import com.bontecou.syncmd.services.git.RepositoryOperationCoordinator
import com.bontecou.syncmd.services.git.lfs.LfsExtensionReviewChanged
import com.bontecou.syncmd.services.git.lfs.LfsTracking
import com.bontecou.syncmd.services.git.lfs.LfsTrackingPlan
import com.bontecou.syncmd.services.git.lfs.LfsTrackingReviewRequired
import com.bontecou.syncmd.ui.util.UiText
import dagger.hilt.android.lifecycle.HiltViewModel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import javax.inject.Inject

/**
 * An app-authored failure whose copy resolves in the display locale. [message] keeps the English
 * text for logs and String-typed consumers; screens read [text].
 */
internal class GitOpsFailure(val text: UiText, message: String? = null) : IllegalStateException(message)

/** Throws [GitOpsFailure] for a localized string resource. */
internal fun gitOpsError(@StringRes id: Int, english: String? = null): Nothing = throw GitOpsFailure(UiText.res(id), english)

/** Like `check`, with a localized failure message. */
internal fun gitOpsCheck(condition: Boolean, @StringRes id: Int, english: String? = null) { if (!condition) gitOpsError(id, english) }

/** Display copy for a failure: localized app copy, the exception's own (Git/server) message, or [fallback]. */
internal fun Throwable.gitOpsText(@StringRes fallback: Int): UiText = (this as? GitOpsFailure)?.text ?: UiText.of(this, fallback)

/**
 * "Use Git LFS?" for the files in [plan], which stopped a stage or a commit. [reviewChanged]: it was
 * asked before, but the files or rules changed. [singleFile]: from "Commit this file", before its sheet opens.
 */
class LfsPrompt internal constructor(
    val plan: LfsTrackingPlan, val reviewChanged: Boolean, val singleFile: Boolean, internal val interrupted: InterruptedChange,
)

/** Files the user went to Large files to decide about. [singleFile]: from "Commit this file", so only that flow uses it. */
private class LfsChoice(val files: Set<String>, val singleFile: Boolean)

/** What is left of a stage or commit once its files are tracked and staged. */
internal class InterruptedChange(val push: Boolean, val commit: Boolean, val onComplete: () -> Unit, val finish: suspend (String) -> Unit)

/** Owns one repository's draft and prevents stale reads or duplicate mutation submissions. */
@HiltViewModel
class DiffViewModel @Inject constructor(
    private val diffService: DiffService,
    private val pushService: PushService,
    private val branchService: BranchService,
    private val authors: com.bontecou.syncmd.security.RepositoryAuthors,
) : ViewModel() {
    private val _diff = MutableStateFlow<UnifiedDiffResult?>(null)
    val diff = _diff.asStateFlow()
    private val _selectedFilePath = MutableStateFlow<String?>(null)
    val selectedFilePath = _selectedFilePath.asStateFlow()
    private val _selectedFileDiff = MutableStateFlow<UnifiedDiffResult?>(null)
    val selectedFileDiff = _selectedFileDiff.asStateFlow()
    private val _commitMessage = MutableStateFlow("")
    val commitMessage = _commitMessage.asStateFlow()
    private val _isLoading = MutableStateFlow(false)
    val isLoading = _isLoading.asStateFlow()
    private val _isPushing = MutableStateFlow(false)
    val isPushing = _isPushing.asStateFlow()
    private val _isCommitting = MutableStateFlow(false)
    val isCommitting = _isCommitting.asStateFlow()
    private val _errorMessage = MutableStateFlow<UiText?>(null)
    val errorMessage = _errorMessage.asStateFlow()
    private val _lockedPaths = MutableStateFlow<List<String>?>(null)
    val lockedPaths = _lockedPaths.asStateFlow()
    private val _operationMessage = MutableStateFlow<UiText?>(null)
    val operationMessage = _operationMessage.asStateFlow()
    private val _currentRepoPath = MutableStateFlow<String?>(null)
    val currentRepoPath = _currentRepoPath.asStateFlow()
    @Volatile private var generation = 0L
    private val _operationRevision = MutableStateFlow(0L)
    val operationRevision = _operationRevision.asStateFlow()
    private var readVersion = 0L
    private var loadJob: Job? = null
    private var fileJob: Job? = null
    private var selectedStage: Boolean? = null
    private var mutationRunning = false
    private val _discardReview = MutableStateFlow<DiscardReview?>(null)
    val discardReview = _discardReview.asStateFlow()
    private val _isReviewingDiscard = MutableStateFlow(false)
    val isReviewingDiscard = _isReviewingDiscard.asStateFlow()
    private val _isDiscarding = MutableStateFlow(false)
    val isDiscarding = _isDiscarding.asStateFlow()
    private val tracking = LfsTracking()
    private val _lfsPrompt = MutableStateFlow<LfsPrompt?>(null)
    val lfsPrompt = _lfsPrompt.asStateFlow()
    private var choosingLfs: LfsChoice? = null
    private var discardRequest = 0L
    private var discardJob: Job? = null

    fun setRepositoryPath(repoPath: String) {
        // Re-entering the same repository also changes the visible request owner.
        generation++
        dismissDiscard()
        if (_currentRepoPath.value != repoPath) {
            fileJob?.cancel()
            _currentRepoPath.value = repoPath
            _commitMessage.value = ""
            _diff.value = null
            clearSelection()
            _errorMessage.value = null
            _lockedPaths.value = null
            _operationMessage.value = null
            choosingLfs = null
        }
        _lfsPrompt.value = null
        loadDiff()
    }

    fun loadDiff() {
        if (mutationRunning) return
        val path = _currentRepoPath.value ?: return
        val version = ++readVersion
        val requestGeneration = generation
        loadJob?.cancel()
        loadJob = viewModelScope.launch {
            _isLoading.value = true
            try {
                val result = diffService.getDiff(path)
                if (generation == requestGeneration && readVersion == version) {
                    result.onSuccess { _diff.value = it }.onFailure { _lockedPaths.value = null; _errorMessage.value = it.gitOpsText(R.string.gitops_changes_load_failed) }
                }
            } catch (e: CancellationException) { throw e
            } finally {
                if (readVersion == version && !mutationRunning) _isLoading.value = false
            }
        }
    }

    /** Periodic observation reads preserve the frozen review and never replace an active mutation's owner. */
    fun refreshRepositoryPath(repoPath: String) {
        if (_currentRepoPath.value != repoPath) setRepositoryPath(repoPath)
        else if (!mutationRunning) loadDiff()
    }

    fun selectFile(filePath: String, staged: Boolean? = null) {
        val path = _currentRepoPath.value ?: return
        val requestGeneration = generation
        fileJob?.cancel()
        _selectedFilePath.value = filePath
        selectedStage = staged
        _selectedFileDiff.value = null
        fileJob = viewModelScope.launch {
            val result = diffService.getFileDiff(path, filePath, staged)
            if (generation == requestGeneration && _selectedFilePath.value == filePath) {
                result.onSuccess { _selectedFileDiff.value = it }.onFailure { _errorMessage.value = it.gitOpsText(R.string.gitops_file_diff_load_failed) }
            }
        }
    }

    private fun clearSelection() {
        fileJob?.cancel()
        _selectedFilePath.value = null
        _selectedFileDiff.value = null
        selectedStage = null
    }

    /**
     * Gate is set synchronously, before launch, so rapid taps cannot enqueue duplicate commits.
     * When [action] stops on files that need a Git LFS choice, [lfsPrompt] asks; accepting stages
     * them, then runs [finish] and [onComplete].
     */
    private fun mutate(push: Boolean = false, commit: Boolean = false, discard: Boolean = false, onComplete: () -> Unit = {},
        singleFile: Boolean = false, finish: suspend (String) -> Unit = {}, action: suspend (String) -> Unit) {
        val path = _currentRepoPath.value ?: return
        if (mutationRunning) return
        dismissDiscard()
        mutationRunning = true
        val requestGeneration = generation
        val selectedPath = _selectedFilePath.value
        val selectedLayer = selectedStage
        readVersion++
        loadJob?.cancel()
        fileJob?.cancel()
        _isLoading.value = true
        _isPushing.value = push
        _isCommitting.value = commit
        _isDiscarding.value = discard
        _errorMessage.value = null
        _lockedPaths.value = null
        _operationMessage.value = null
        _lfsPrompt.value = null
        viewModelScope.launch {
            var prompt: LfsPrompt? = null
            var refreshed: Result<UnifiedDiffResult>? = null
            var refreshedFile: Result<UnifiedDiffResult>? = null
            try {
                try {
                    RepositoryOperationCoordinator.withRepository(path) {
                        gitOpsCheck(generation == requestGeneration && _currentRepoPath.value == path, R.string.gitops_repository_changed_review)
                        try { action(path) } catch (e: LfsTrackingReviewRequired) {
                            val plan = tracking.plan(path, e.paths)
                            if (plan.candidates.isEmpty()) throw e
                            prompt = LfsPrompt(plan, e.reviewChanged, singleFile, InterruptedChange(push, commit, onComplete, finish))
                        } finally {
                            // Keep the refresh under the same lease, including failed pushes.
                            refreshed = diffService.getDiff(path)
                            if (selectedPath != null) refreshedFile = diffService.getFileDiff(path, selectedPath, selectedLayer)
                        }
                    }
                } finally {
                    // Publish on the ViewModel's main context, after returning from repository I/O.
                    if (generation == requestGeneration) {
                        refreshed?.onSuccess { _diff.value = it }
                        if (_selectedFilePath.value == selectedPath && selectedStage == selectedLayer) {
                            refreshedFile?.onSuccess { _selectedFileDiff.value = it }
                        }
                    }
                }
                if (generation == requestGeneration) { if (prompt != null) _lfsPrompt.value = prompt else { clearSelection(); onComplete() } }
            } catch (e: CancellationException) { throw e
            } catch (e: Exception) {
                if (generation == requestGeneration) {
                    _errorMessage.value = e.gitOpsText(R.string.gitops_operation_failed)
                    _lockedPaths.value = (e as? com.bontecou.syncmd.services.git.lfs.LfsLockedFilesException)?.paths?.toList()
                }
            } finally {
                mutationRunning = false
                _isLoading.value = false
                _isPushing.value = false
                _isCommitting.value = false
                _isDiscarding.value = false
                if (generation != requestGeneration) loadDiff()
                else _operationRevision.value++
            }
        }
    }

    fun stageFile(filePath: String) = mutate { diffService.stageFile(it, filePath).getOrThrow() }
    fun unstageFile(filePath: String) = mutate { diffService.unstageFile(it, filePath).getOrThrow() }
    /** Stages every change. Files that need a Git LFS choice are asked about once the others are staged. */
    fun stageAll() = mutate { stageDecided(it, null) }
    private suspend fun stageDecided(path: String, only: Set<String>?) {
        val undecided = diffService.stageDecided(path, only).getOrThrow()
        if (undecided.isNotEmpty()) throw LfsTrackingReviewRequired(undecided)
    }

    fun dismissLfsPrompt() { _lfsPrompt.value = null }

    /** "Use Git LFS": writes the rules, stages the files with `.gitattributes`, then finishes what was interrupted. */
    fun useLfs(prompt: LfsPrompt) {
        if (mutationRunning || _lfsPrompt.value !== prompt) return
        val interrupted = prompt.interrupted
        mutate(push = interrupted.push, commit = interrupted.commit, onComplete = interrupted.onComplete,
            singleFile = prompt.singleFile, finish = interrupted.finish) { path ->
            try { diffService.trackWithLfs(path, prompt.plan).getOrThrow() }
            catch (_: LfsExtensionReviewChanged) {
                val files = prompt.plan.candidates.map { it.path }.toSet()
                val undecided = tracking.undecided(path, files)
                if (undecided.isNotEmpty()) throw LfsTrackingReviewRequired(undecided, reviewChanged = true)
                // Decided elsewhere in the meantime: follow those rules.
                stageDecided(path, files + ".gitattributes")
            }
            interrupted.finish(path)
        }
    }

    /** "Choose files": the user decides in Large files; [stageLfsChoice] or the next [stageOnly] picks the files up afterwards. */
    fun chooseLfsFiles(prompt: LfsPrompt) {
        if (_lfsPrompt.value !== prompt) return
        choosingLfs = LfsChoice(prompt.plan.candidates.map { it.path }.toSet(), prompt.singleFile)
        _lfsPrompt.value = null
    }

    /** Stages the files a commit form sent to Large files with their rules, if there are any. */
    fun stageLfsChoice() {
        val files = choosingLfs?.takeUnless { it.singleFile }?.files ?: return
        if (mutationRunning) return
        choosingLfs = null
        mutate { stageDecided(it, files + ".gitattributes") }
    }

    /**
     * Runs [commit] once no staged file needs a Git LFS choice, for a commit that runs outside this
     * view model (the vault sync). [commit] gets the number of staged files.
     */
    fun withLfsReviewed(commit: (Int) -> Unit) {
        if (mutationRunning) return
        val path = _currentRepoPath.value ?: return
        val owner = generation
        val done = { commit(_diff.value?.files.orEmpty().filter { it.isStaged }.distinctBy { it.filePath }.size) }
        val staged = _diff.value?.files.orEmpty().filter { it.isStaged }.map { it.filePath }
        mutationRunning = true
        readVersion++
        loadJob?.cancel()
        _isLoading.value = true
        _errorMessage.value = null
        _lfsPrompt.value = null
        viewModelScope.launch {
            try {
                val plan = RepositoryOperationCoordinator.withRepository(path) {
                    tracking.undecided(path, staged).takeIf { it.isNotEmpty() }?.let { tracking.plan(path, it) }
                }
                if (generation != owner) return@launch
                if (plan == null) done() else _lfsPrompt.value = LfsPrompt(plan, false, false, InterruptedChange(false, false, done) {})
            } catch (e: CancellationException) { throw e
            } catch (e: Exception) {
                if (generation == owner) _errorMessage.value = e.gitOpsText(R.string.gitops_operation_failed)
            } finally {
                mutationRunning = false
                _isLoading.value = false
                if (generation != owner) loadDiff()
            }
        }
    }
    fun unstageAll() = mutate { diffService.unstageAll(it).getOrThrow() }
    /**
     * Stages [filePath] alone ("Commit this file" on tablets), then runs [onDone]. After a decision in
     * Large files its rules go along. A choice pending for other files never joins this commit.
     */
    fun stageOnly(filePath: String, onDone: () -> Unit = {}) {
        val decided = choosingLfs?.files.orEmpty().contains(filePath)
        mutate(onComplete = {
            // Another file's own "Commit this file" choice waits for that file.
            if (decided || choosingLfs?.singleFile == false) choosingLfs = null
            onDone()
        }, singleFile = true, finish = { path ->
            // The choice staged this file and its rules; take the rest out of the commit.
            diffService.getDiff(path).getOrThrow().files.filter { it.isStaged && it.filePath != filePath && it.oldPath != filePath && it.filePath != ".gitattributes" }
                .distinctBy { it.filePath }.forEach { diffService.unstageFile(path, it.filePath).getOrThrow() }
        }) {
            // Ask before touching what is staged now.
            tracking.undecided(it, setOf(filePath)).let { undecided -> if (undecided.isNotEmpty()) throw LfsTrackingReviewRequired(undecided) }
            diffService.unstageAll(it).getOrThrow(); diffService.stageFile(it, filePath).getOrThrow()
            if (decided) diffService.stageFile(it, ".gitattributes").getOrThrow()
        }
    }
    fun setCommitMessage(message: String) { _commitMessage.value = message }

    private fun commit(push: Boolean, branch: String = "", remote: String = "origin", onComplete: () -> Unit = {}) {
        if (mutationRunning) return
        val message = _commitMessage.value
        if (message.isBlank()) { _errorMessage.value = UiText.res(R.string.gitops_commit_message_empty); return }
        val requestGeneration = generation
        val action: suspend (String) -> Unit = { path ->
            if (push) gitOpsCheck(branchService.getCurrentBranch(path).getOrThrow().name == branch, R.string.gitops_branch_changed_commit_push)
            val author = authors.resolve(path)
            diffService.commit(path, message, author.first, author.second).getOrThrow()
            withContext(Dispatchers.Main.immediate) {
                if (generation == requestGeneration) {
                    if (_commitMessage.value == message) _commitMessage.value = ""
                    _operationMessage.value = UiText.res(if (push) R.string.gitops_committed_pushing else R.string.gitops_committed_ready)
                }
            }
            if (push) {
                try { pushService.push(path, PushConfig(branch = branch, remote = remote)).getOrThrow() }
                catch (e: CancellationException) { throw e }
                catch (e: Exception) {
                    withContext(Dispatchers.Main.immediate) {
                        if (generation == requestGeneration) _operationMessage.value = UiText.res(R.string.gitops_committed_push_stopped)
                    }
                    throw e
                }
                com.bontecou.syncmd.review.ReviewPrompts.shared?.userSyncSucceeded(path)
                withContext(Dispatchers.Main.immediate) { if (generation == requestGeneration) _operationMessage.value = UiText.res(R.string.gitops_committed_pushed) }
            }
        }
        mutate(push = push, commit = true, onComplete = onComplete, finish = action, action = action)
    }

    /** [onComplete] runs after a commit that finished cleanly, also when it first had to ask about Git LFS. */
    fun commitOnly(onComplete: () -> Unit = {}) = commit(push = false, onComplete = onComplete)
    fun commitAndPush(branch: String, remote: String = "origin", onComplete: () -> Unit = {}) =
        commit(push = true, branch = branch, remote = remote, onComplete = onComplete)
    fun pushCurrentBranch(branch: String, remote: String = "origin") {
        val requestGeneration = generation
        mutate(push = true) { path ->
            gitOpsCheck(branchService.getCurrentBranch(path).getOrThrow().name == branch, R.string.gitops_branch_changed_push)
            pushService.push(path, PushConfig(branch = branch, remote = remote)).getOrThrow()
            // The Remote and Rebase screens' Push button (after a finished rebase this is the conflict-resolved moment).
            com.bontecou.syncmd.review.ReviewPrompts.shared?.userSyncSucceeded(path)
            withContext(Dispatchers.Main.immediate) { if (generation == requestGeneration) _operationMessage.value = UiText.res(R.string.gitops_branch_pushed) }
        }
    }
    fun requestDiscard(filePath: String? = null) {
        if (mutationRunning) return
        val path = _currentRepoPath.value ?: return
        dismissDiscard()
        val request = discardRequest
        val owner = generation
        _isReviewingDiscard.value = true
        _errorMessage.value = null
        discardJob = viewModelScope.launch {
            try {
                val result = diffService.reviewDiscard(path, filePath)
                if (discardRequest == request && generation == owner && _currentRepoPath.value == path && !mutationRunning) {
                    result.onSuccess { _discardReview.value = it }.onFailure { _errorMessage.value = it.gitOpsText(R.string.gitops_review_local_changes_failed) }
                }
            } catch (cancelled: CancellationException) { throw cancelled
            } catch (failure: Exception) {
                if (discardRequest == request && generation == owner) _errorMessage.value = failure.gitOpsText(R.string.gitops_review_local_changes_failed)
            } finally {
                if (discardRequest == request) _isReviewingDiscard.value = false
            }
        }
    }

    fun dismissDiscard(expected: DiscardReview? = null) {
        if (expected != null && _discardReview.value !== expected) return
        discardRequest++
        discardJob?.cancel(); discardJob = null
        _discardReview.value = null
        _isReviewingDiscard.value = false
    }

    fun confirmDiscard(review: DiscardReview, onComplete: () -> Unit = {}) {
        if (mutationRunning || _discardReview.value !== review) return
        mutate(discard = true, onComplete = onComplete) { diffService.discardReviewed(it, review).getOrThrow() }
    }
    /**
     * Confirms a reviewed discard; with [stashFirst] every local change is first saved as a stash
     * entry ([stashMessage]), so the discarded edits can be applied again from Stashes.
     */
    fun confirmDiscard(review: DiscardReview, stashFirst: Boolean, stashMessage: String = "Copy saved before discarding", onComplete: () -> Unit = {}) {
        if (!stashFirst) return confirmDiscard(review, onComplete)
        if (mutationRunning || _discardReview.value !== review) return
        mutate(discard = true, onComplete = onComplete) { path ->
            val author = runCatching { authors.resolve(path) }.getOrNull()
            diffService.stashThenDiscard(path, review, stashMessage, author).getOrThrow()
        }
    }
    fun clearError() { _errorMessage.value = null; _lockedPaths.value = null }
}
