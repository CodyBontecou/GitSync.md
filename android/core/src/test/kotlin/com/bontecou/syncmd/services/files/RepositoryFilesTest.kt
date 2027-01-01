package com.bontecou.syncmd.services.files

import com.bontecou.syncmd.services.git.SampleRepository
import com.google.common.truth.Truth.assertThat
import kotlinx.coroutines.runBlocking
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files

class RepositoryFilesTest {
    @get:Rule val temporary = TemporaryFolder()
    private val service = RepositoryFiles()
    private fun repository() = SampleRepository.openOrCreate(temporary.newFolder("workspace"))

    private fun f(name: String, dir: Boolean = false, c: Long? = null, m: Long? = null) = RepositoryFile(name, name, dir, 0, null, c, m)
    private fun order(sort: FileSort, vararg items: RepositoryFile) = items.toList().sortedBy(sort).map { it.name }

    @Test fun `sort by name keeps folders first and honours direction`() {
        val items = arrayOf(f("b.md"), f("A.md"), f("z", dir = true), f("c", dir = true))
        assertThat(order(FileSort(), *items)).containsExactly("c", "z", "A.md", "b.md").inOrder()
        assertThat(order(FileSort(ascending = false), *items)).containsExactly("z", "c", "b.md", "A.md").inOrder()
    }

    @Test fun `sort by date ties fall back to name and undated items sort last both ways`() {
        val items = arrayOf(f("none"), f("new", m = 30), f("old", m = 10), f("tie-b", m = 20), f("tie-a", m = 20), f("dir", dir = true))
        val asc = FileSort(FileSortField.MODIFIED, true)
        assertThat(order(asc, *items)).containsExactly("dir", "old", "tie-a", "tie-b", "new", "none").inOrder()
        val desc = FileSort(FileSortField.MODIFIED, false)
        assertThat(order(desc, *items)).containsExactly("dir", "new", "tie-a", "tie-b", "old", "none").inOrder()
    }

    @Test fun `sort by created uses the created time`() {
        val items = arrayOf(f("a", c = 3, m = 1), f("b", c = 1, m = 3), f("c", m = 2))
        assertThat(order(FileSort(FileSortField.CREATED, true), *items)).containsExactly("b", "a", "c").inOrder()
        assertThat(order(FileSort(FileSortField.CREATED, false), *items)).containsExactly("a", "b", "c").inOrder()
    }

    @Test fun `list reports file times and orders by them`() = runBlocking {
        val root = repository()
        File(root, "old.md").apply { writeText("x"); setLastModified(1_000_000_000_000) }
        File(root, "new.md").apply { writeText("x"); setLastModified(1_700_000_000_000) }
        val entries = service.list(root.path, sort = FileSort(FileSortField.MODIFIED, false))
        assertThat(entries.first { it.name == "new.md" }.modified).isEqualTo(1_700_000_000_000)
        val names = entries.map { it.name }
        assertThat(names.indexOf("new.md")).isLessThan(names.indexOf("old.md"))
    }

    @Test fun `list sorts folders first shows git badges and protects metadata`() = runBlocking {
        val root = repository()
        File(root, "z-folder").mkdir()
        File(root, ".hidden").writeText("hidden")
        val entries = service.list(root.path)
        assertThat(entries.first().name).isEqualTo("z-folder")
        assertThat(entries.first { it.name == "notes.md" }.gitStatus).isEqualTo("M")
        assertThat(entries.map { it.name }).doesNotContain(".git")
        assertThat(entries.map { it.name }).doesNotContain(".hidden")
        assertThat(service.list(root.path, showHidden = true).map { it.name }).contains(".hidden")
        assertThat(service.list(root.path, showHidden = true).map { it.name }).doesNotContain(".git")
    }

    @Test fun `nested file create save rename delete cycle produces real working tree changes`() = runBlocking {
        val root = repository()
        service.create(root.path, "", "Notes", isDirectory = true)
        val path = service.create(root.path, "Notes", "My note.md")
        val initial = service.read(root.path, path)
        val saved = service.save(root.path, initial, "# Hello\n\n안녕하세요 🌱\n")
        assertThat(saved.content).contains("안녕하세요 🌱")
        assertThat(service.list(root.path).first { it.name == "Notes" }.gitStatus).isEqualTo("?")
        val renamed = service.rename(root.path, path, "Renamed.md")
        assertThat(File(root, path).exists()).isFalse()
        val document = service.read(root.path, renamed)
        assertThat(document.content).isEqualTo(saved.content)
        service.delete(root.path, document)
        assertThat(File(root, renamed).exists()).isFalse()
    }

    @Test fun `save refuses external modifications and preserves both the original draft and newer file`() = runBlocking {
        val root = repository()
        val loaded = service.read(root.path, "notes.md")
        File(root, "notes.md").writeText("Obsidian's newer content")
        val result = runCatching { service.save(root.path, loaded, "My unsaved draft") }
        assertThat(result.exceptionOrNull()).isInstanceOf(FileChangedExternallyException::class.java)
        assertThat(File(root, "notes.md").readText()).isEqualTo("Obsidian's newer content")
        assertThat(loaded.content).doesNotContain("Obsidian's newer content")
        assertThat(root.listFiles()!!.none { it.name.startsWith(".gitsync-save-") }).isTrue()
    }

    @Test fun `delete refuses a file that changed since opening`() = runBlocking {
        val root = repository()
        val loaded = service.read(root.path, "notes.md")
        File(root, "notes.md").appendText("New changes")
        assertThat(runCatching { service.delete(root.path, loaded) }.exceptionOrNull()).isInstanceOf(FileChangedExternallyException::class.java)
        assertThat(File(root, "notes.md").readText()).contains("New changes")
    }

    @Test fun `save preserves exact line endings and produces no orphaned temp file`() = runBlocking {
        val root = repository()
        File(root, "notes.md").writeText("a\r\nb\r\n")
        val original = service.read(root.path, "notes.md")
        val updated = service.save(root.path, original, "a\r\nbb\r\n")
        assertThat(updated.content).isEqualTo("a\r\nbb\r\n")
        assertThat(updated.revision).isNotEqualTo(original.revision)
        assertThat(root.listFiles()!!.none { it.name.startsWith(".gitsync-save-") }).isTrue()
    }

    @Test fun `atomic save preserves executable mode`() = runBlocking {
        val root = repository()
        val file = File(root, "script.sh").apply { writeText("#!/bin/sh\necho old\n") }
        val permissions = java.nio.file.attribute.PosixFilePermissions.fromString("rwxr-xr-x")
        Files.setPosixFilePermissions(file.toPath(), permissions)
        service.save(root.path, service.read(root.path, "script.sh"), "#!/bin/sh\necho new\n")
        assertThat(Files.getPosixFilePermissions(file.toPath())).isEqualTo(permissions)
    }

    @Test fun `binary invalid UTF8 and large files use readonly fallback`() = runBlocking {
        val root = repository()
        File(root, "binary.dat").writeBytes(byteArrayOf(1, 0, 2))
        File(root, "invalid.txt").writeBytes(byteArrayOf(0xC3.toByte(), 0x28))
        File(root, "huge.txt").writeBytes(ByteArray(RepositoryFiles.MAX_EDITOR_BYTES + 1) { 65 })
        for (name in listOf("binary.dat", "invalid.txt", "huge.txt")) {
            val doc = service.read(root.path, name)
            assertThat(doc.content).isNull()
            assertThat(doc.unavailableReason).isEqualTo(when(name) { "binary.dat" -> RepositoryFileIssue.BINARY; "invalid.txt" -> RepositoryFileIssue.NOT_UTF8; else -> RepositoryFileIssue.TOO_LARGE })
            assertThat(runCatching { service.save(root.path, doc, "Overwrite") }.isFailure).isTrue()
        }
    }

    @Test fun `creation and rename never overwrite existing content`() = runBlocking {
        val root = repository()
        val before = File(root, "README.md").readText()
        assertThat(runCatching { service.create(root.path, "", "README.md") }.isFailure).isTrue()
        assertThat(runCatching { service.rename(root.path, "notes.md", "README.md") }.isFailure).isTrue()
        assertThat(File(root, "README.md").readText()).isEqualTo(before)
        assertThat(File(root, "notes.md").exists()).isTrue()
    }

    @Test fun `paths cannot escape the repository or target git metadata`() = runBlocking {
        val root = repository()
        for (path in listOf("../outside", "/etc/hosts", ".git/config", "sub/../notes.md", "sub/.git/config")) {
            assertThat(runCatching { service.read(root.path, path) }.isFailure).isTrue()
        }
        for (name in listOf(".git", "..", "/outside", "sub/file", "sub\\file", "bad\nname")) {
            assertThat(runCatching { service.create(root.path, "", name) }.isFailure).isTrue()
        }
        assertThat(runCatching { service.list(root.path, ".git") }.isFailure).isTrue()
    }

    @Test fun `symlinks inside and outside the tree are excluded and cannot be followed`() = runBlocking {
        val root = repository()
        val outside = temporary.newFile("outside.txt").apply { writeText("Do not modify") }
        Files.createSymbolicLink(File(root, "external-link").toPath(), outside.toPath())
        Files.createSymbolicLink(File(root, "internal-link").toPath(), File(root, "notes.md").toPath())
        Files.createSymbolicLink(File(root, "directory-link").toPath(), outside.parentFile.toPath())
        assertThat(service.list(root.path).map { it.name }).containsNoneOf("external-link", "internal-link", "directory-link")
        for (path in listOf("external-link", "internal-link", "directory-link/outside.txt")) {
            assertThat(runCatching { service.read(root.path, path) }.isFailure).isTrue()
        }
        assertThat(outside.readText()).isEqualTo("Do not modify")
    }

    /** `Notes` with three levels, a hidden file and a folder that is empty: 7 items inside. */
    private fun nestedFolder(root: File) = File(root, "Notes").apply {
        File(this, "a/b").mkdirs()
        File(this, "empty").mkdir()
        File(this, "top.md").writeText("top")
        File(this, "a/middle.md").writeText("middle")
        File(this, "a/b/deep.md").writeText("deep")
        File(this, ".hidden").writeText("hidden")
    }

    @Test fun `deleteFolder removes nested folders and hidden files and nothing else`() = runBlocking {
        val root = repository()
        nestedFolder(root)
        File(root, "Notes 2").mkdir()
        File(root, "Notes 2/keep.md").writeText("keep")
        val before = root.list()!!.toSet()
        assertThat(service.countFolderItems(root.path, "Notes")).isEqualTo(7)
        assertThat(service.countFolderItems(root.path, "Notes/empty")).isEqualTo(0)
        service.deleteFolder(root.path, "Notes/a")
        assertThat(service.countFolderItems(root.path, "Notes")).isEqualTo(3)
        service.deleteFolder(root.path, "Notes")
        assertThat(root.list()!!.toSet()).isEqualTo(before - "Notes")
        assertThat(File(root, "Notes 2/keep.md").readText()).isEqualTo("keep")
    }

    @Test fun `deleteFolder shows tracked files as deleted in Git`() = runBlocking {
        val root = repository()
        nestedFolder(root)
        com.bontecou.syncmd.services.git.SampleQaFixtures.commitLocalFile(root, "Notes/top.md", "tracked")
        service.deleteFolder(root.path, "Notes")
        org.eclipse.jgit.api.Git.open(root).use { git ->
            assertThat(git.status().call().missing).contains("Notes/top.md")
        }
    }

    @Test fun `deleteFolder removes symlinks without following them`() = runBlocking {
        val root = repository()
        val outside = temporary.newFolder("outside")
        File(outside, "precious.md").writeText("Do not delete")
        nestedFolder(root)
        Files.createSymbolicLink(File(root, "Notes/folder-link").toPath(), outside.toPath())
        Files.createSymbolicLink(File(root, "Notes/file-link").toPath(), File(outside, "precious.md").toPath())
        Files.createSymbolicLink(File(root, "Notes/broken-link").toPath(), File(outside, "missing").toPath())
        assertThat(service.countFolderItems(root.path, "Notes")).isEqualTo(10)
        service.deleteFolder(root.path, "Notes")
        assertThat(File(root, "Notes").exists()).isFalse()
        assertThat(File(outside, "precious.md").readText()).isEqualTo("Do not delete")
    }

    @Test fun `deleteFolder refuses the root, Git metadata, links and paths outside the vault`() = runBlocking {
        val root = repository()
        val outside = temporary.newFolder("outside")
        File(outside, "precious.md").writeText("Do not delete")
        Files.createSymbolicLink(File(root, "link").toPath(), outside.toPath())
        for (path in listOf("", ".", "/", ".git", ".git/refs", ".GIT", "../outside", outside.path, "link")) {
            val error = runCatching { service.deleteFolder(root.path, path) }.exceptionOrNull()
            assertThat((error as RepositoryFileException).issue).isEqualTo(RepositoryFileIssue.PROTECTED_PATH)
        }
        assertThat(File(outside, "precious.md").exists()).isTrue()
        assertThat(File(root, ".git/HEAD").exists()).isTrue()
        assertThat(File(root, "notes.md").exists()).isTrue()
    }

    @Test fun `a nested Git folder or file keeps the whole folder`() = runBlocking {
        val root = repository()
        val folder = nestedFolder(root)
        val marker = File(folder, "a/b/.git")
        for (create in listOf<() -> Unit>({ marker.mkdir() }, { marker.writeText("gitdir: ../elsewhere") })) {
            create()
            for (operation in listOf<suspend () -> Unit>({ service.countFolderItems(root.path, "Notes") }, { service.deleteFolder(root.path, "Notes") })) {
                val error = runCatching { operation() }.exceptionOrNull()
                assertThat((error as RepositoryFileException).issue).isEqualTo(RepositoryFileIssue.NESTED_REPOSITORY)
            }
            assertThat(marker.delete()).isTrue()
        }
        assertThat(service.countFolderItems(root.path, "Notes")).isEqualTo(7)
    }

    @Test fun `deleteFolder stops at the first item it cannot delete and names it`() = runBlocking {
        val root = repository()
        val folder = File(root, "Notes").apply { mkdir() }
        val locked = File(folder, "locked").apply { mkdir() }
        File(locked, "stuck.md").writeText("stuck")
        Files.setPosixFilePermissions(locked.toPath(), java.nio.file.attribute.PosixFilePermissions.fromString("r-x------"))
        try {
            val error = runCatching { service.deleteFolder(root.path, "Notes") }.exceptionOrNull() as FolderDeleteException
            assertThat(error.path).isEqualTo("Notes/locked/stuck.md")
            assertThat(error.deleted).isEqualTo(0)
            assertThat(File(locked, "stuck.md").readText()).isEqualTo("stuck")
        } finally {
            Files.setPosixFilePermissions(locked.toPath(), java.nio.file.attribute.PosixFilePermissions.fromString("rwx------"))
        }
    }

    @Test fun `a partial failure reports how many items were already deleted`() = runBlocking {
        val root = repository()
        // The inner folder's contents go first; the folder itself can't leave its read-only parent.
        val inner = File(root, "Notes/inner").apply { mkdirs() }
        File(inner, "one.md").writeText("1")
        File(inner, "two.md").writeText("2")
        val folder = File(root, "Notes")
        Files.setPosixFilePermissions(folder.toPath(), java.nio.file.attribute.PosixFilePermissions.fromString("r-x------"))
        try {
            val error = runCatching { service.deleteFolder(root.path, "Notes") }.exceptionOrNull() as FolderDeleteException
            assertThat(error.path).isEqualTo("Notes/inner")
            assertThat(error.deleted).isEqualTo(2)
            assertThat(inner.isDirectory).isTrue()
        } finally {
            Files.setPosixFilePermissions(folder.toPath(), java.nio.file.attribute.PosixFilePermissions.fromString("rwx------"))
        }
        service.deleteFolder(root.path, "Notes")
        assertThat(folder.exists()).isFalse()
    }

    @Test fun `an unreadable subfolder stops the deletion before anything is removed`() = runBlocking {
        val root = repository()
        val folder = nestedFolder(root)
        val locked = File(folder, "a/b")
        Files.setPosixFilePermissions(locked.toPath(), emptySet())
        try {
            val error = runCatching { service.deleteFolder(root.path, "Notes") }.exceptionOrNull() as FolderDeleteException
            assertThat(error.path).isEqualTo("Notes/a/b")
            assertThat(error.deleted).isEqualTo(0)
        } finally {
            Files.setPosixFilePermissions(locked.toPath(), java.nio.file.attribute.PosixFilePermissions.fromString("rwx------"))
        }
        assertThat(service.countFolderItems(root.path, "Notes")).isEqualTo(7)
    }
}
