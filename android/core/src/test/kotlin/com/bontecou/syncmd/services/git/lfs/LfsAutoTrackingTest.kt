package com.bontecou.syncmd.services.git.lfs

import com.bontecou.syncmd.services.git.LocalDiffRepository
import com.google.common.truth.Truth.assertThat
import kotlinx.coroutines.runBlocking
import org.eclipse.jgit.api.Git
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** "Use Git LFS" in the commit sheet (issue #570). The expected texts are what iOS writes for the same files. */
class LfsAutoTrackingTest {
    @get:Rule val temporary = TemporaryFolder()
    private val lfs = "filter=lfs diff=lfs merge=lfs -text"
    private val diff = LocalDiffRepository()
    private val tracking = LfsTracking()
    private fun root(): File = temporary.newFolder().also { Git.init().setDirectory(it).setInitialBranch("main").call().close() }
    private fun File.put(path: String, bytes: ByteArray = byteArrayOf(0, 1, 2, 3)) = File(this, path).also { it.parentFile.mkdirs(); it.writeBytes(bytes) }
    private fun File.attributes() = File(this, ".gitattributes").readText()
    private fun staged(root: File): Map<String, ByteArray> = GitLfs.open(root).use { git ->
        val index = git.repository.readDirCache()
        (0 until index.entryCount).associate { index.getEntry(it).pathString to git.repository.open(index.getEntry(it).objectId).bytes }
    }
    private suspend fun accept(root: File) {
        val undecided = diff.stageDecided(root.path).getOrThrow()
        diff.trackWithLfs(root.path, tracking.plan(root.path, undecided)).getOrThrow()
    }
    private suspend fun commit(root: File) = diff.commit(root.path, "Save", "Test", "test@example.com")
    /** Commits [path] without asking about LFS, as another Git client would. */
    private fun commitElsewhere(root: File, vararg paths: String) = Git.open(root).use { git ->
        paths.forEach { git.add().addFilepattern(it).call() }
        git.commit().setMessage("Elsewhere").setAuthor("Test", "test@example.com").setSign(false).call()
    }

    @Test fun `a new PDF gets the extension rules iOS writes and commits as a pointer`() = runBlocking<Unit> {
        val root = root(); val pdf = root.put("docs/My guide.pdf"); root.put("note.md", "Note\n".toByteArray())
        accept(root)
        assertThat(root.attributes()).isEqualTo("*.pdf $lfs\n*.PDF $lfs\n")
        val staged = staged(root)
        assertThat(staged.keys).containsExactly(".gitattributes", "docs/My guide.pdf", "note.md")
        assertThat(LfsPointer.parse(staged.getValue("docs/My guide.pdf"))).isEqualTo(LfsObjectStore.hash(pdf))
        commit(root).getOrThrow()
        GitLfs.open(root).use { assertThat(it.status().call().isClean).isTrue() }
    }

    @Test fun `mixed case extensions add the pattern as typed and share rules already written`() = runBlocking<Unit> {
        val root = root(); root.put("Scan.Pdf"); root.put("clip.mp4"); root.put("other.pdf")
        accept(root)
        assertThat(root.attributes()).isEqualTo(
            "*.pdf $lfs\n*.PDF $lfs\n*.Pdf $lfs\n*.mp4 $lfs\n*.MP4 $lfs\n")
        assertThat(staged(root).keys).containsExactly(".gitattributes", "Scan.Pdf", "clip.mp4", "other.pdf")
    }

    @Test fun `another large binary gets an exact path`() = runBlocking<Unit> {
        val root = root(); root.put("data/My set [1].bin", ByteArray(10 * 1024 * 1024 + 1)); root.put("small.bin")
        accept(root)
        assertThat(root.attributes()).isEqualTo("\"/data/My set \\\\\\1331\\\\\\135.bin\" $lfs\n")
        assertThat(LfsPointer.parse(staged(root).getValue("data/My set [1].bin"))).isNotNull()
    }

    @Test fun `new rules go above a file kept in regular Git and below the rules before it`() = runBlocking<Unit> {
        val root = root(); root.put("kept.pdf"); root.put("new.pdf")
        root.put(".gitattributes", "* text=auto\n/kept.pdf -filter\n*.txt text".toByteArray())
        accept(root)
        assertThat(root.attributes()).isEqualTo("* text=auto\n*.pdf $lfs\n*.PDF $lfs\n/kept.pdf -filter\n*.txt text")
        assertThat(LfsPointer.parse(staged(root).getValue("kept.pdf"))).isNull()
        assertThat(LfsPointer.parse(staged(root).getValue("new.pdf"))).isNotNull()
    }

    @Test fun `a later unset rule falls back to an exact path and old iOS rules are repaired`() = runBlocking<Unit> {
        val root = root(); root.put("new.pdf")
        root.put(".gitattributes", "/My\\ File.epub $lfs\n/kept.pdf -filter\n*.pdf !filter".toByteArray())
        accept(root)
        assertThat(root.attributes()).isEqualTo("\"/My File.epub\" $lfs\n/kept.pdf -filter\n*.pdf !filter\n/new.pdf $lfs\n")
    }

    @Test fun `declining leaves the other files staged and the PDF and rules untouched`() = runBlocking<Unit> {
        val root = root(); val pdf = root.put("guide.pdf"); root.put("note.md", "Note\n".toByteArray())
        assertThat(diff.stageDecided(root.path).getOrThrow()).containsExactly("guide.pdf")
        val index = File(root, ".git/index").readBytes()
        assertThat(tracking.plan(root.path, setOf("guide.pdf")).candidates.map { it.path }).containsExactly("guide.pdf")
        assertThat(File(root, ".git/index").readBytes()).isEqualTo(index)
        assertThat(staged(root).keys).containsExactly("note.md")
        assertThat(File(root, ".gitattributes").exists()).isFalse()
        assertThat(pdf.readBytes()).isEqualTo(byteArrayOf(0, 1, 2, 3))
        commit(root).getOrThrow()
        GitLfs.open(root).use { assertThat(it.status().call().untracked).containsExactly("guide.pdf") }
    }

    @Test fun `a file already staged as a regular blob is asked about by commit then becomes a pointer`() = runBlocking<Unit> {
        val root = root(); root.put("guide.pdf"); commitElsewhere(root, "guide.pdf")
        root.put("guide.pdf", byteArrayOf(0, 9, 9, 9, 9)); Git.open(root).use { it.add().addFilepattern("guide.pdf").call() }
        val asked = commit(root).exceptionOrNull() as LfsTrackingReviewRequired
        assertThat(asked.paths).containsExactly("guide.pdf")
        // "Choose files" opens the full review, which has to list it too.
        assertThat(tracking.plan(root.path).candidates.map { it.path }).containsExactly("guide.pdf")
        diff.trackWithLfs(root.path, tracking.plan(root.path, asked.paths)).getOrThrow()
        commit(root).getOrThrow()
        assertThat(LfsPointer.parse(staged(root).getValue("guide.pdf"))).isNotNull()
    }

    @Test fun `unchanged PDFs already in Git stay out of the commit`() = runBlocking<Unit> {
        val root = root(); val old = root.put("old.pdf"); old.setLastModified(System.currentTimeMillis() - 60_000)
        commitElsewhere(root, "old.pdf"); root.put("new.pdf")
        accept(root)
        assertThat(LfsPointer.parse(staged(root).getValue("old.pdf"))).isNull()
        root.put("note.md", "Note\n".toByteArray())
        commit(root).getOrThrow()
        assertThat(diff.stageDecided(root.path).getOrThrow()).isEmpty()
        assertThat(LfsPointer.parse(staged(root).getValue("old.pdf"))).isNull()
    }

    @Test fun `extension rules reviewed in Large files still convert the unchanged files they list`() = runBlocking<Unit> {
        val root = root(); val old = root.put("old.pdf"); old.setLastModified(System.currentTimeMillis() - 60_000)
        commitElsewhere(root, "old.pdf"); root.put("new.pdf"); root.put("clip.mp4")
        tracking.applyExtensions(tracking.reviewExtensions(tracking.plan(root.path), setOf("new.pdf")))
        assertThat(diff.stageDecided(root.path).getOrThrow()).containsExactly("clip.mp4")
        assertThat(staged(root).keys).containsExactly(".gitattributes", "new.pdf", "old.pdf")
        assertThat(LfsPointer.parse(staged(root).getValue("old.pdf"))).isNotNull()
    }

    @Test fun `a renamed PDF waits whole and is staged whole`() = runBlocking<Unit> {
        val root = root(); root.put("old.pdf", ByteArray(4000) { it.toByte() }); commitElsewhere(root, "old.pdf")
        File(root, "old.pdf").renameTo(File(root, "new.pdf"))
        val undecided = diff.stageDecided(root.path).getOrThrow()
        assertThat(undecided).containsExactly("new.pdf")
        assertThat(staged(root).keys).containsExactly("old.pdf")
        diff.trackWithLfs(root.path, tracking.plan(root.path, undecided)).getOrThrow()
        assertThat(staged(root).keys).containsExactly(".gitattributes", "new.pdf")
    }

    @Test fun `a regular Git choice made in Large files is staged with its rule and nothing else`() = runBlocking<Unit> {
        val root = root(); root.put("README.md", "Readme\n".toByteArray()); commitElsewhere(root, "README.md")
        root.put("guide.pdf"); root.put("note.md", "Note\n".toByteArray())
        tracking.decide(tracking.plan(root.path), setOf("guide.pdf"), false)
        assertThat(diff.stageDecided(root.path, setOf("guide.pdf", ".gitattributes")).getOrThrow()).isEmpty()
        assertThat(staged(root).keys).containsExactly(".gitattributes", "README.md", "guide.pdf")
        assertThat(LfsPointer.parse(staged(root).getValue("guide.pdf"))).isNull()
    }

    @Test fun `a stale review writes nothing`() = runBlocking<Unit> {
        val root = root(); root.put("guide.pdf"); val plan = tracking.plan(root.path, setOf("guide.pdf"))
        root.put("guide.pdf", byteArrayOf(0, 5))
        assertThat(diff.trackWithLfs(root.path, plan).exceptionOrNull()).isInstanceOf(LfsExtensionReviewChanged::class.java)
        assertThat(File(root, ".gitattributes").exists()).isFalse()
        assertThat(staged(root)).isEmpty()
    }

    @Test fun `staging decided files follows deletions, folders in place of files and only the asked paths`() = runBlocking<Unit> {
        val root = root(); root.put("gone.md", "a".toByteArray()); root.put("swap", "b".toByteArray()); commitElsewhere(root, "gone.md", "swap")
        File(root, "gone.md").delete(); File(root, "swap").delete(); root.put("swap/inner.md", "c".toByteArray()); root.put("later.md", "d".toByteArray())
        assertThat(diff.stageDecided(root.path, setOf("later.md")).getOrThrow()).isEmpty()
        assertThat(staged(root).keys).containsExactly("gone.md", "swap", "later.md")
        assertThat(diff.stageDecided(root.path).getOrThrow()).isEmpty()
        assertThat(staged(root).keys).containsExactly("swap/inner.md", "later.md")
    }

    private suspend fun seconds(action: suspend () -> Unit): Double = System.nanoTime().let { start -> action(); (System.nanoTime() - start) / 1e9 }

    /**
     * Looking attributes up file by file lists the whole folder each time. That took 94 s for the new notes and
     * 47 s for the regular Git choice; one walk takes 1.4 s and 0.3 s. The limit leaves room for slow machines.
     */
    @Test fun `staging in a folder with thousands of notes doesn't list it once per note`() = runBlocking<Unit> {
        val root = root()
        repeat(4000) { root.put("notes/note $it.md", "Note $it\n".toByteArray()) }
        assertThat(seconds { assertThat(diff.stageDecided(root.path).getOrThrow()).isEmpty() }).isLessThan(20.0)
        commit(root).getOrThrow()
        root.put("guide.pdf")
        tracking.decide(tracking.plan(root.path), setOf("guide.pdf"), false)
        assertThat(seconds { assertThat(diff.stageDecided(root.path, setOf("guide.pdf", ".gitattributes")).getOrThrow()).isEmpty() }).isLessThan(20.0)
        assertThat(staged(root)).hasSize(4002)
    }
}
