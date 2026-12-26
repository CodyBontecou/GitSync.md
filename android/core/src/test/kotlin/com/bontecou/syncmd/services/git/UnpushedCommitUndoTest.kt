package com.bontecou.syncmd.services.git

import com.google.common.truth.Truth.assertThat
import kotlinx.coroutines.runBlocking
import org.eclipse.jgit.api.Git
import org.eclipse.jgit.api.ResetCommand
import org.eclipse.jgit.transport.RefSpec
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** The soft reset's guards, against real JGit repositories with a local bare remote. */
class UnpushedCommitUndoTest {
    @get:Rule val temporary = TemporaryFolder()

    private class Fixture(val remote: File, val vault: File)

    private fun commit(git: Git, dir: File, name: String, text: String): String {
        File(dir, name).writeText(text)
        git.add().addFilepattern(".").call()
        return git.commit().setMessage("add $name").setAuthor("t", "t@t").setCommitter("t", "t@t").setSign(false).call().name
    }

    private fun fixture(): Fixture {
        val remote = temporary.newFolder("remote.git")
        Git.init().setBare(true).setInitialBranch("main").setDirectory(remote).call().close()
        val vault = temporary.newFolder("vault")
        Git.init().setInitialBranch("main").setDirectory(vault).call().use { git ->
            git.remoteAdd().setName("origin").setUri(org.eclipse.jgit.transport.URIish(remote.toURI().toString())).call()
            commit(git, vault, "base.md", "base\n")
            git.push().setRemote("origin").setRefSpecs(RefSpec("main:refs/heads/main")).call()
            git.fetch().setRemote("origin").setRefSpecs(RefSpec("+refs/heads/main:refs/remotes/origin/main")).call()
        }
        return Fixture(remote, vault)
    }

    private fun undo(vault: File, sha: String) = runBlocking { UnpushedCommitUndo().undo(vault.path, sha) }

    @Test fun softResetsAnUnpushedCommitAndKeepsItsChangesStaged() {
        val f = fixture()
        val (head, parent) = Git.open(f.vault).use { git ->
            val parent = git.repository.resolve("HEAD").name
            commit(git, f.vault, "new.md", "new\n") to parent
        }
        assertThat(undo(f.vault, head).isSuccess).isTrue()
        Git.open(f.vault).use { git ->
            assertThat(git.repository.resolve("HEAD").name).isEqualTo(parent)
            assertThat(git.status().call().added).containsExactly("new.md")
        }
        assertThat(File(f.vault, "new.md").readText()).isEqualTo("new\n")
    }

    @Test fun refusesWhenHeadMovedSinceTheCommit() {
        val f = fixture()
        val first = Git.open(f.vault).use { git -> commit(git, f.vault, "a.md", "a\n").also { commit(git, f.vault, "b.md", "b\n") } }
        val result = undo(f.vault, first)
        assertThat((result.exceptionOrNull() as UndoRefusedException).reason).isEqualTo(UndoRefusal.MOVED)
    }

    @Test fun refusesWhenTheRemoteIsAtTheCommitOrPastIt() {
        val f = fixture()
        val head = Git.open(f.vault).use { git ->
            commit(git, f.vault, "a.md", "a\n").also {
                git.push().setRemote("origin").setRefSpecs(RefSpec("main:refs/heads/main")).call()
                git.fetch().setRemote("origin").setRefSpecs(RefSpec("+refs/heads/main:refs/remotes/origin/main")).call()
            }
        }
        assertThat((undo(f.vault, head).exceptionOrNull() as UndoRefusedException).reason).isEqualTo(UndoRefusal.ON_REMOTE)
        // Past it: the remote-tracking branch is a descendant of HEAD.
        Git.open(f.vault).use { git ->
            val ahead = commit(git, f.vault, "b.md", "b\n")
            git.push().setRemote("origin").setRefSpecs(RefSpec("main:refs/heads/main")).call()
            git.fetch().setRemote("origin").setRefSpecs(RefSpec("+refs/heads/main:refs/remotes/origin/main")).call()
            git.reset().setMode(ResetCommand.ResetType.SOFT).setRef(head).call()
            assertThat(ahead).isNotEqualTo(head)
        }
        assertThat((undo(f.vault, head).exceptionOrNull() as UndoRefusedException).reason).isEqualTo(UndoRefusal.ON_REMOTE)
    }
}
