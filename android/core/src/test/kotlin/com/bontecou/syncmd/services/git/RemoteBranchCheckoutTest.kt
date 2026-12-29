package com.bontecou.syncmd.services.git

import kotlinx.coroutines.runBlocking
import org.eclipse.jgit.api.Git
import org.eclipse.jgit.api.ResetCommand
import org.eclipse.jgit.transport.RefSpec
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** Checking out a remote-only branch against a real bare remote. */
class RemoteBranchCheckoutTest {
    @get:Rule val temporary = TemporaryFolder()

    /** A workspace whose bare remote has `feature/x` (one extra commit) that was fetched but has no local branch. */
    private fun fixture(): File {
        val workspace = temporary.newFolder()
        val root = SampleRepository.openOrCreate(workspace)
        val remote = File(workspace, "sample-remote.git")
        Git.open(root).use { it.reset().setMode(ResetCommand.ResetType.HARD).call() }
        Git.cloneRepository().setURI(remote.toURI().toString()).setDirectory(temporary.newFolder()).call().use { other ->
            other.checkout().setCreateBranch(true).setName("feature/x").call()
            File(other.repository.workTree, "feature.md").writeText("From the remote branch\n")
            other.add().addFilepattern(".").call()
            other.commit().setMessage("Remote only").setAuthor("A", "a@example.invalid").setCommitter("A", "a@example.invalid").call()
            other.push().setRefSpecs(RefSpec("refs/heads/feature/x:refs/heads/feature/x")).call()
        }
        Git.open(root).use { it.fetch().setRemote("origin").call() }
        return root
    }

    @Test fun `creates a tracking branch at the remote tip and switches to it`() = runBlocking {
        val root = fixture()
        Git.open(root).use { assertNull(it.repository.resolve("refs/heads/feature/x")) }
        LocalBranchRepository().checkoutRemoteBranch(root.path, "origin/feature/x").getOrThrow()
        Git.open(root).use { git ->
            assertEquals("feature/x", git.repository.branch)
            assertEquals(git.repository.resolve("refs/remotes/origin/feature/x"), git.repository.resolve("HEAD"))
            val config = git.repository.config
            assertEquals("origin", config.getString("branch", "feature/x", "remote"))
            assertEquals("refs/heads/feature/x", config.getString("branch", "feature/x", "merge"))
        }
        assertEquals("From the remote branch\n", File(root, "feature.md").readText())
        val summary = GitWorkspaceDetails.summary(root.path)
        assertEquals("origin/feature/x", summary.locals.first { it.isHead }.upstream)
        assertTrue(summary.remoteOnly.none { it.name == "origin/feature/x" })
    }

    @Test fun `reuses an existing local branch of the same name`() = runBlocking {
        val root = fixture()
        val localTip = Git.open(root).use { git ->
            git.branchCreate().setName("feature/x").setStartPoint("main").call()
            git.repository.resolve("refs/heads/feature/x")
        }
        LocalBranchRepository().checkoutRemoteBranch(root.path, "origin/feature/x").getOrThrow()
        Git.open(root).use { git ->
            assertEquals("feature/x", git.repository.branch)
            assertEquals(localTip, git.repository.resolve("refs/heads/feature/x"))
            assertNull(git.repository.config.getString("branch", "feature/x", "remote"))
        }
        assertFalse(File(root, "feature.md").exists())
    }

    @Test fun `a dirty tree blocks the checkout and creates nothing`() = runBlocking {
        val root = fixture()
        File(root, "README.md").appendText("local edit\n")
        val result = LocalBranchRepository().checkoutRemoteBranch(root.path, "origin/feature/x")
        assertTrue(result.isFailure)
        Git.open(root).use { git ->
            assertEquals("main", git.repository.branch)
            assertNull(git.repository.resolve("refs/heads/feature/x"))
        }
        assertTrue(File(root, "README.md").readText().endsWith("local edit\n"))
    }

    @Test fun `an unknown remote branch fails without changes`() = runBlocking {
        val root = fixture()
        assertTrue(LocalBranchRepository().checkoutRemoteBranch(root.path, "origin/missing").isFailure)
        Git.open(root).use { assertEquals("main", it.repository.branch) }
    }
}
