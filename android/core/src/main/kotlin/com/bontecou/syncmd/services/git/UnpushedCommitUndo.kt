package com.bontecou.syncmd.services.git

import org.eclipse.jgit.api.ResetCommand
import org.eclipse.jgit.revwalk.RevWalk
import java.io.File

/** Why [UnpushedCommitUndo] refused; the app shows its own localized text for each. */
enum class UndoRefusal { NO_HEAD, MOVED, ON_REMOTE, SINGLE_PARENT }

class UndoRefusedException(val reason: UndoRefusal) : IllegalStateException("Undo refused: $reason")

/**
 * Undo for a commit that is not on the remote yet (iOS `undoUnpushedCommit`): `git reset --soft HEAD~1`,
 * so the commit's changes stay staged. Runs under the repository lease and refuses unless HEAD is still
 * exactly [expectedHeadSha] and the remote-tracking branch is not at or past it; published history is
 * never rewritten.
 */
class UnpushedCommitUndo {
    suspend fun undo(repoPath: String, expectedHeadSha: String, remote: String = "origin"): Result<Unit> =
        RepositoryOperationCoordinator.withRepository(repoPath) {
            runCatching {
                com.bontecou.syncmd.services.git.lfs.GitLfs.open(File(repoPath)).use { git ->
                    val repo = git.repository
                    val head = repo.resolve("HEAD") ?: throw UndoRefusedException(UndoRefusal.NO_HEAD)
                    if (head.name != expectedHeadSha) throw UndoRefusedException(UndoRefusal.MOVED)
                    val branch = repo.branch
                    val upstream = repo.resolve("refs/remotes/$remote/$branch")
                    RevWalk(repo).use { walk ->
                        val commit = walk.parseCommit(head)
                        // Equal to HEAD, or a descendant of it: the commit has reached the remote.
                        if (upstream != null && walk.isMergedInto(commit, walk.parseCommit(upstream))) {
                            throw UndoRefusedException(UndoRefusal.ON_REMOTE)
                        }
                        if (commit.parentCount != 1) throw UndoRefusedException(UndoRefusal.SINGLE_PARENT)
                        git.reset().setMode(ResetCommand.ResetType.SOFT).setRef(commit.getParent(0).name).call()
                    }
                }
                Unit
            }
        }
}
