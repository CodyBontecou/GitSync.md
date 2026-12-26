package com.bontecou.syncmd.sync

import com.bontecou.syncmd.R
import com.bontecou.syncmd.data.models.Commit
import com.bontecou.syncmd.services.git.HistoryService
import com.bontecou.syncmd.services.git.LocalHistoryRepository
import com.bontecou.syncmd.ui.util.UiText
import com.bontecou.syncmd.ui.util.UiTextFailure
import com.google.common.truth.Truth.assertThat
import kotlinx.coroutines.test.runTest
import org.eclipse.jgit.api.Git
import org.eclipse.jgit.transport.RefSpec
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** Push, Undo, and the remote gains a revert commit: a real vault with a local bare remote. */
class PushUndoFlowTest {
    @get:Rule val temporary = TemporaryFolder()

    private fun commit(git: Git, dir: File, name: String, text: String): String {
        File(dir, name).writeText(text)
        git.add().addFilepattern(".").call()
        return git.commit().setMessage("add $name").setAuthor("t", "t@t").setCommitter("t", "t@t").setSign(false).call().name
    }

    private fun push(git: Git) { git.push().setRemote("origin").setRefSpecs(RefSpec("main:refs/heads/main")).call() }

    private fun setup(): Triple<File, File, String> {
        val remote = temporary.newFolder("remote.git")
        Git.init().setBare(true).setInitialBranch("main").setDirectory(remote).call().close()
        val vault = temporary.newFolder("vault")
        val pushed = Git.init().setInitialBranch("main").setDirectory(vault).call().use { git ->
            git.remoteAdd().setName("origin").setUri(org.eclipse.jgit.transport.URIish(remote.toURI().toString())).call()
            commit(git, vault, "base.md", "base\n"); push(git)
            commit(git, vault, "new.md", "new\n").also { push(git) }
        }
        return Triple(remote, vault, pushed)
    }

    @Test fun undoRevertsThePushedCommitAndPublishesTheRevert() = runTest {
        val (remote, vault, sha) = setup()
        val history = HistoryService(LocalHistoryRepository())
        var pushes = 0
        val result = PushedCommitUndo(history) { Git.open(vault).use { push(it) }; pushes++; VaultSyncResult.Done(UiText.Raw("pushed")) }.undo(vault.path, sha)
        assertThat(result.exceptionOrNull()).isNull()
        assertThat(pushes).isEqualTo(1)
        Git.open(remote).use { git ->
            val log = git.log().call().toList()
            assertThat(log.map { it.shortMessage }.first()).startsWith("Revert")
            assertThat(log.first().getParent(0).name).isEqualTo(sha)
        }
        assertThat(File(vault, "new.md").exists()).isFalse()
    }

    @Test fun aConflictingRevertIsNotPushed() = runTest {
        val (remote, vault, sha) = setup()
        // A later commit edits the same file, so reverting `sha` conflicts.
        Git.open(vault).use { git -> File(vault, "new.md").writeText("changed\n"); git.add().addFilepattern(".").call()
            git.commit().setMessage("edit new").setAuthor("t", "t@t").setCommitter("t", "t@t").setSign(false).call(); push(git) }
        val before = Git.open(remote).use { it.repository.resolve("main").name }
        var pushes = 0
        val result = PushedCommitUndo(HistoryService(LocalHistoryRepository())) { pushes++; VaultSyncResult.Done(UiText.Raw("pushed")) }.undo(vault.path, sha)
        assertThat((result.exceptionOrNull() as UiTextFailure).text).isEqualTo(UiText.res(R.string.push_undo_error_conflicts))
        assertThat(pushes).isEqualTo(0)
        assertThat(Git.open(remote).use { it.repository.resolve("main").name }).isEqualTo(before)
    }

    /** A file left out of the commit: a revert error, not the "local edits block this pull" result (DirtyRepoException). */
    @Test fun localEditsStopUndoWithARevertErrorAndStayUntouched() = runTest {
        val (remote, vault, sha) = setup()
        File(vault, "base.md").writeText("my edit\n")
        var pushes = 0
        val result = PushedCommitUndo(HistoryService(LocalHistoryRepository())) { pushes++; VaultSyncResult.Done(UiText.Raw("pushed")) }.undo(vault.path, sha)
        assertThat((result.exceptionOrNull() as UiTextFailure).text).isEqualTo(UiText.res(R.string.push_undo_error_local_changes))
        assertThat(pushes).isEqualTo(0)
        assertThat(File(vault, "base.md").readText()).isEqualTo("my edit\n")
        Git.open(vault).use { git ->
            assertThat(git.repository.resolve("HEAD").name).isEqualTo(sha)
            assertThat(git.status().call().modified).containsExactly("base.md")
        }
        assertThat(Git.open(remote).use { it.repository.resolve("main").name }).isEqualTo(sha)
    }

    /** The remote moved on, so the revert's push is a real non-fast-forward rejection: never "Push undone". */
    @Test fun aRejectedPushOfTheRevertIsNotReportedAsUndone() = runTest {
        val (remote, vault, sha) = setup()
        val peer = temporary.newFolder("peer")
        Git.cloneRepository().setURI(remote.toURI().toString()).setDirectory(peer).call().use { git ->
            commit(git, peer, "other.md", "other\n")
            git.push().setRemote("origin").call()
        }
        val rejected = VaultSyncResult.Rejected(null, "rejected")
        val undone = VaultSyncResult.Done(UiText.Raw("Push undone"))
        val remoteBefore = Git.open(remote).use { it.repository.resolve("main").name }
        val outcome = PushedCommitUndo(HistoryService(LocalHistoryRepository())) {
            val status = Git.open(vault).use { git ->
                git.push().setRemote("origin").setRefSpecs(RefSpec("main:refs/heads/main")).call().flatMap { it.remoteUpdates }.first().status
            }
            if (status == org.eclipse.jgit.transport.RemoteRefUpdate.Status.OK) undone else rejected
        }.undo(vault.path, sha).getOrThrow()
        assertThat(outcome).isEqualTo(rejected)
        assertThat(pushUndoOutcome(outcome, undone)).isEqualTo(rejected)
        assertThat(Git.open(remote).use { it.repository.resolve("main").name }).isEqualTo(remoteBefore)
    }

    @Test fun onlyAPublishedPushIsPushUndone() {
        val undone = VaultSyncResult.Done(UiText.Raw("Push undone"))
        assertThat(pushUndoOutcome(VaultSyncResult.Done(UiText.Raw("p")), undone)).isEqualTo(undone)
        val queued = VaultSyncResult.Done(UiText.Raw("q"), queued = true)
        assertThat(pushUndoOutcome(queued, undone)).isEqualTo(queued)
        val failed = VaultSyncResult.Failed(UiText.Raw("no"))
        assertThat(pushUndoOutcome(failed, undone)).isEqualTo(failed)
    }
}
