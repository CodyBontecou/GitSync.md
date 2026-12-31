package com.bontecou.syncmd.services.git

import com.bontecou.syncmd.services.automation.PullAllTarget
import com.bontecou.syncmd.services.automation.RepositoryAction
import com.bontecou.syncmd.services.automation.RepositoryActionOutcome
import com.bontecou.syncmd.services.automation.RepositoryActionProblem
import com.bontecou.syncmd.services.automation.RepositoryActionRunner
import com.google.common.truth.Truth.assertThat
import kotlinx.coroutines.runBlocking
import org.eclipse.jgit.api.Git
import org.eclipse.jgit.lib.ObjectId
import org.eclipse.jgit.transport.RefSpec
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** The app was killed while a pull was replacing files: old HEAD, some incoming files, JGit's index.lock. */
class InterruptedPullTest {
    @get:Rule val temporary = TemporaryFolder()
    private lateinit var working: File
    private lateinit var head: String
    private lateinit var target: String
    private val marker get() = File(working, ".git/${InterruptedPull.MARKER_FILE}")
    private val lock get() = File(working, ".git/index.lock")

    /** Base: a, b, notes/c, Gone. Incoming: a, b and notes/c changed, new/Added added, Gone deleted. */
    @Before fun setup() {
        val root = temporary.newFolder().canonicalFile
        val remote = File(root, "remote.git"); working = File(root, "working")
        Git.init().setDirectory(remote).setBare(true).setInitialBranch("main").call().close()
        head = Git.init().setDirectory(working).setInitialBranch("main").call().use { git ->
            git.repository.config.apply {
                setString("user", null, "name", "Tests"); setString("user", null, "email", "tests@example.invalid")
                setString("remote", "origin", "url", remote.toURI().toString())
                setStringList("remote", "origin", "fetch", listOf("+refs/heads/*:refs/remotes/origin/*"))
                setString("branch", "main", "remote", "origin"); setString("branch", "main", "merge", "refs/heads/main"); save()
            }
            write("a.md", "base a\n"); write("b.md", "base b\n"); write("notes/c.md", "base c\n"); write("Gone.md", "gone\n")
            git.add().addFilepattern(".").call()
            val commit = git.commit().setMessage("Base").call()
            git.push().setRefSpecs(RefSpec("refs/heads/main:refs/heads/main")).call()
            commit.name
        }
        target = Git.cloneRepository().setURI(remote.toURI().toString()).setDirectory(File(root, "peer")).call().use { peer ->
            val tree = peer.repository.workTree
            listOf("a", "b").forEach { File(tree, "$it.md").writeText("incoming $it\n") }
            File(tree, "notes/c.md").writeText("incoming c\n")
            File(tree, "new").mkdirs(); File(tree, "new/Added.md").writeText("added\n")
            peer.rm().addFilepattern("Gone.md").call(); peer.add().addFilepattern(".").call()
            val commit = peer.commit().setMessage("Incoming").setAuthor("Peer", "p@example.invalid").setCommitter("Peer", "p@example.invalid").call()
            peer.push().setRefSpecs(RefSpec("HEAD:refs/heads/main")).call()
            commit.name
        }
        Git.open(working).use { it.fetch().call() }
    }

    private fun write(path: String, text: String) = File(working, path).run { parentFile.mkdirs(); writeText(text) }
    private fun read(path: String) = File(working, path).readText()
    private fun headNow() = Git.open(working).use { it.repository.resolve("HEAD").name }
    private fun begin(owner: String = "a process that is gone") = Git.open(working).use {
        InterruptedPull.begin(it.repository, ObjectId.fromString(head), ObjectId.fromString(target), owner)
    }
    /** What a kill leaves after JGit deleted Gone.md and replaced a.md and new/Added.md, but not b.md or notes/c.md. */
    private fun interrupt() {
        begin(); lock.writeText("")
        File(working, "Gone.md").delete(); write("a.md", "incoming a\n"); write("new/Added.md", "added\n")
    }
    private fun status() = runBlocking { LocalPullRepository().getStatus(working.path).getOrThrow() }

    @Test fun `next operation takes back the half-applied update and its lock`() {
        interrupt()

        assertThat(status().isClean).isTrue()

        assertThat(read("a.md")).isEqualTo("base a\n")
        assertThat(read("Gone.md")).isEqualTo("gone\n")
        assertThat(File(working, "new/Added.md").exists()).isFalse()
        assertThat(headNow()).isEqualTo(head)
        assertThat(lock.exists()).isFalse(); assertThat(marker.exists()).isFalse()
    }

    @Test fun `a later background pull finishes instead of reporting local changes`() = runBlocking {
        interrupt()
        val runner = RepositoryActionRunner(LocalDiffRepository(), LocalPullRepository(), LocalRemoteRepository(), { "Tests" to "tests@example.invalid" })
        val result = runner.run(runner.review(PullAllTarget(working.path, "working", "")), RepositoryAction.PULL)

        assertThat(result.outcome).isEqualTo(RepositoryActionOutcome.PULLED)
        assertThat(headNow()).isEqualTo(target)
        assertThat(read("a.md")).isEqualTo("incoming a\n"); assertThat(read("b.md")).isEqualTo("incoming b\n")
        assertThat(File(working, "Gone.md").exists()).isFalse()
        assertThat(status().isClean).isTrue(); assertThat(marker.exists()).isFalse()
    }

    @Test fun `edits made after the kill are kept and still block the pull`() = runBlocking {
        interrupt()
        write("a.md", "incoming a\nmy line\n"); write("b.md", "my b\n"); write("Mine.md", "mine\n")

        assertThat(status().allChanges.map { it.filePath }).containsExactly("a.md", "b.md", "Mine.md")
        assertThat(read("a.md")).isEqualTo("incoming a\nmy line\n"); assertThat(read("b.md")).isEqualTo("my b\n"); assertThat(read("Mine.md")).isEqualTo("mine\n")
        assertThat(read("Gone.md")).isEqualTo("gone\n")
        val runner = RepositoryActionRunner(LocalDiffRepository(), LocalPullRepository(), LocalRemoteRepository(), { "Tests" to "tests@example.invalid" })
        val result = runner.run(runner.review(PullAllTarget(working.path, "working", "")), RepositoryAction.PULL)
        assertThat(result.problem).isEqualTo(RepositoryActionProblem.LOCAL_CHANGES)
        assertThat(headNow()).isEqualTo(head)
    }

    @Test fun `a kill after the index was written but before the branch moved is taken back too`() {
        begin()
        Git.open(working).use { git ->
            git.checkout().setStartPoint(target).setAllPaths(true).call(); git.rm().addFilepattern("Gone.md").call()
        }
        File(working, ".git/refs/heads/main.lock").writeText("")

        assertThat(status().isClean).isTrue()
        assertThat(headNow()).isEqualTo(head); assertThat(read("a.md")).isEqualTo("base a\n")
        assertThat(File(working, ".git/refs/heads/main.lock").exists()).isFalse(); assertThat(marker.exists()).isFalse()
    }

    @Test fun `a lock that may belong to another Git app is left alone until it is old`() {
        begin(); lock.writeText("another app")
        InterruptedPull.recover(working.path)
        assertThat(lock.readText()).isEqualTo("another app"); assertThat(marker.exists()).isTrue()

        InterruptedPull.recover(working.path, System.currentTimeMillis() + InterruptedPull.UNPROVEN_LOCK_AGE_MS + 5_000)
        assertThat(lock.exists()).isFalse(); assertThat(marker.exists()).isFalse()
    }

    @Test fun `a lock older than the update is never removed`() {
        lock.writeText("older"); lock.setLastModified(System.currentTimeMillis() - 3_600_000); begin(); write("a.md", "incoming a\n")
        InterruptedPull.recover(working.path, System.currentTimeMillis() + 3_600_000)
        assertThat(lock.readText()).isEqualTo("older"); assertThat(read("a.md")).isEqualTo("incoming a\n")
    }

    @Test fun `locks held by this process are not removed`() {
        Git.open(working).use { InterruptedPull.begin(it.repository, ObjectId.fromString(head), ObjectId.fromString(target)) }
        write("a.md", "incoming a\n"); lock.writeText("")
        InterruptedPull.recover(working.path)
        assertThat(lock.exists()).isTrue()
    }

    @Test fun `files are untouched when the branch has moved since`() {
        interrupt(); lock.delete()
        val committed = Git.open(working).use { git -> git.add().addFilepattern("a.md").call(); git.commit().setMessage("By another app").call().name }
        status()
        assertThat(headNow()).isEqualTo(committed); assertThat(read("a.md")).isEqualTo("incoming a\n")
        assertThat(File(working, "Gone.md").exists()).isFalse(); assertThat(marker.exists()).isFalse()
    }

    @Test fun `only JGit's own temporary files are removed`() {
        interrupt()
        write("notes/._c.md123456789.tmp", "incom"); write("notes/._other.md123456789.tmp", "keep"); write("notes/c.md.tmp", "keep")
        assertThat(status().allChanges.map { it.filePath }).containsExactly("notes/._other.md123456789.tmp", "notes/c.md.tmp")
    }

    @Test fun `a completed pull leaves no record`() = runBlocking {
        assertThat(LocalPullRepository().executePull(working.path).getOrThrow().success).isTrue()
        assertThat(headNow()).isEqualTo(target); assertThat(marker.exists()).isFalse()
    }
}
