package com.bontecou.syncmd.sync

import com.bontecou.syncmd.data.models.Commit
import com.bontecou.syncmd.services.git.HistoryService
import com.bontecou.syncmd.services.git.LocalHistoryRepository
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
        val result = PushedCommitUndo(history) { Git.open(vault).use { push(it) }; pushes++ }.undo(vault.path, sha)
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
        val result = PushedCommitUndo(HistoryService(LocalHistoryRepository())) { pushes++ }.undo(vault.path, sha)
        assertThat(result.isFailure).isTrue()
        assertThat(pushes).isEqualTo(0)
        assertThat(Git.open(remote).use { it.repository.resolve("main").name }).isEqualTo(before)
    }
}
