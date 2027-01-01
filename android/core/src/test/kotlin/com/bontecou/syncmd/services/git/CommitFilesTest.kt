package com.bontecou.syncmd.services.git

import com.bontecou.syncmd.data.models.CommitFileChange
import com.bontecou.syncmd.data.models.DiffStatus
import com.google.common.truth.Truth.assertThat
import kotlinx.coroutines.test.runTest
import org.eclipse.jgit.api.Git
import org.eclipse.jgit.api.MergeCommand
import org.eclipse.jgit.lib.ObjectId
import org.junit.After
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** Issue #573: the files listed under an expanded commit. */
class CommitFilesTest {
    @get:Rule val temporary = TemporaryFolder()
    private lateinit var root: File
    private lateinit var git: Git
    private val service = HistoryService(LocalHistoryRepository())
    private val longText = (1..30).joinToString("\n") { "Line $it" }

    @Before fun setup() {
        root = temporary.newFolder("vault")
        git = Git.init().setInitialBranch("main").setDirectory(root).call()
    }
    @After fun cleanup() = git.close()

    private fun write(path: String, text: String) = File(root, path).apply { parentFile!!.mkdirs() }.writeText(text)
    private fun commit(message: String): String {
        git.add().addFilepattern(".").call()
        git.add().setUpdate(true).addFilepattern(".").call()
        return git.commit().setMessage(message).setAuthor("t", "t@t").setCommitter("t", "t@t").setSign(false).call().name
    }
    private suspend fun files(hash: String) = service.getCommitFiles(root.path, hash).getOrThrow()

    @Test fun `root commit lists every file as added`() = runTest {
        write("b.md", "b\n"); write("a/note.md", "a\n")
        assertThat(files(commit("root"))).containsExactly(
            CommitFileChange("a/note.md", DiffStatus.ADDED), CommitFileChange("b.md", DiffStatus.ADDED)).inOrder()
    }

    @Test fun `edit and delete`() = runTest {
        write("edit.md", "one\n"); write("gone.md", "gone\n"); write("same.md", "same\n"); commit("base")
        write("edit.md", "two\n"); File(root, "gone.md").delete()
        assertThat(files(commit("change"))).containsExactly(
            CommitFileChange("edit.md", DiffStatus.MODIFIED), CommitFileChange("gone.md", DiffStatus.DELETED)).inOrder()
    }

    @Test fun `a rename with an edit is one row with its old path, whatever the repository config says`() = runTest {
        write("ideas/draft.md", longText); commit("base")
        git.repository.config.apply { setBoolean("diff", null, "renames", false); save() }
        File(root, "ideas/draft.md").delete(); write("projects/plan.md", "$longText\nOne more")
        assertThat(files(commit("move"))).containsExactly(
            CommitFileChange("projects/plan.md", DiffStatus.RENAMED, oldPath = "ideas/draft.md"))
    }

    @Test fun `a merge is compared with its first parent`() = runTest {
        write("base.md", "base\n"); commit("base")
        git.checkout().setCreateBranch(true).setName("side").call()
        write("side.md", "side\n"); val side = commit("side")
        git.checkout().setName("main").call()
        write("main.md", "main\n"); commit("main")
        val merge = git.merge().include(ObjectId.fromString(side)).setFastForward(MergeCommand.FastForwardMode.NO_FF).setMessage("merge").call().newHead.name
        assertThat(files(merge)).containsExactly(CommitFileChange("side.md", DiffStatus.ADDED))
    }

    @Test fun `non-ASCII paths are kept as written`() = runTest {
        write("base.md", "base\n"); commit("base")
        write("ideas/café-日記 🌊.md", "x\n")
        assertThat(files(commit("unicode"))).containsExactly(CommitFileChange("ideas/café-日記 🌊.md", DiffStatus.ADDED))
    }

    @Test fun `an empty commit has no files and an unknown one fails`() = runTest {
        write("base.md", "base\n"); commit("base")
        assertThat(files(commit("empty"))).isEmpty()
        assertThat(service.getCommitFiles(root.path, "0123456789012345678901234567890123456789").isFailure).isTrue()
    }
}
