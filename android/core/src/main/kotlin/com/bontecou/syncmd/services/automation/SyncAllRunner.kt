package com.bontecou.syncmd.services.automation

import com.bontecou.syncmd.services.git.RepositoryOperationCoordinator
import com.bontecou.syncmd.services.git.lfs.GitLfs
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File

/** One vault a person approved for Sync all: its folder, branch, endpoints and credential, without HEAD. */
data class SyncAllVault(val plan: RepositoryActionPlan, val account: String)
/** What Sync all would run on now. [unavailable] vaults could not be read, so they can't be approved. */
data class SyncAllReview(val vaults: List<SyncAllVault>, val unavailable: List<PullAllTarget> = emptyList())
enum class SyncAllOutcome { SYNCED, UNCHANGED, ATTENTION }
/** [approved] is false when the vault was added or changed since the approval, so nothing ran on it.
 * [action] is null when the vault had nothing to sync with, could not be read or took too long. */
data class SyncAllResult(val target: PullAllTarget, val outcome: SyncAllOutcome, val action: RepositoryActionResult? = null, val approved: Boolean = true)

/**
 * Sync all without the home screen: pull, commit local changes, then push, one vault at a time, through the same
 * [RepositoryActionRunner] sync as a single vault. Only vaults that still match an approved [SyncAllVault] are
 * touched. A vault that conflicts or fails is reported and the others continue.
 */
class SyncAllRunner(private val actions: RepositoryActionRunner, private val catalog: () -> List<PullAllTarget>,
    private val account: (String) -> String, private val vaultTimeoutMillis: Long = 120_000) {
    /** Read-only. */
    suspend fun review(): SyncAllReview {
        val vaults = mutableListOf<SyncAllVault>(); val unavailable = mutableListOf<PullAllTarget>()
        for (target in catalog()) {
            currentCoroutineContext().ensureActive()
            try { vaults += SyncAllVault(actions.review(target).copy(head = null), account(target.path)) }
            catch (cancelled: CancellationException) { throw cancelled
            } catch (_: Exception) { unavailable += target }
        }
        return SyncAllReview(vaults, unavailable)
    }

    /** [authorize] throws once the approval is revoked. It is checked before every vault and again before each write. */
    suspend fun run(approved: List<SyncAllVault>, message: String, authorize: () -> Unit = {},
        onStart: suspend (PullAllTarget, Int) -> Unit = { _, _ -> }, onResult: suspend (SyncAllResult) -> Unit = {}): List<SyncAllResult> {
        if (!PullAllRunner.active.tryLock()) throw PullAllBusy()
        try {
            val targets = catalog()
            val approvals = approved.associateBy { it.plan.target.path }
            val results = mutableListOf<SyncAllResult>()
            for (target in targets) {
                currentCoroutineContext().ensureActive()
                onStart(target, targets.size)
                val result = try {
                    withTimeoutOrNull(vaultTimeoutMillis) { sync(target, approvals[target.path], message, authorize) }
                        ?: SyncAllResult(target, SyncAllOutcome.ATTENTION)
                } catch (_: Exception) {
                    currentCoroutineContext().ensureActive() // Stopping ends the run; anything else is this vault's problem.
                    SyncAllResult(target, SyncAllOutcome.ATTENTION)
                }
                results += result
                onResult(result)
            }
            return results
        } finally { PullAllRunner.active.unlock() }
    }

    private suspend fun sync(target: PullAllTarget, approval: SyncAllVault?, message: String, authorize: () -> Unit): SyncAllResult =
        RepositoryOperationCoordinator.withRepository(target.path) {
            val fresh = actions.review(target)
            if (fresh.remote == null && GitLfs.open(File(target.path)).use { it.repository.remoteNames.isEmpty() })
                return@withRepository SyncAllResult(target, SyncAllOutcome.UNCHANGED)
            val unapproved = SyncAllResult(target, SyncAllOutcome.ATTENTION, approved = false)
            fun matches() = approval != null && account(target.path) == approval.account &&
                fresh.copy(head = null, target = fresh.target.copy(name = approval.plan.target.name)) == approval.plan
            if (runCatching { authorize(); matches() }.getOrDefault(false).not()) return@withRepository unapproved
            val result = actions.run(fresh, RepositoryAction.SYNC, message) {
                authorize()
                require(matches()) { "The approved repository changed" }
            }
            SyncAllResult(target, when (result.outcome) {
                RepositoryActionOutcome.PULLED, RepositoryActionOutcome.PUSHED, RepositoryActionOutcome.PULLED_AND_PUSHED -> SyncAllOutcome.SYNCED
                RepositoryActionOutcome.UP_TO_DATE, RepositoryActionOutcome.NO_CHANGES -> SyncAllOutcome.UNCHANGED
                else -> SyncAllOutcome.ATTENTION
            }, result)
        }
}
