package com.bontecou.syncmd.services.files

import com.bontecou.syncmd.services.git.RepositoryOperationCoordinator
import org.eclipse.jgit.api.Git
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.FileVisitResult
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.SimpleFileVisitor
import java.nio.file.StandardCopyOption
import java.nio.file.attribute.BasicFileAttributes
import java.security.MessageDigest

enum class RepositoryFileIssue(val diagnostic: String) {
    EXTERNAL_CHANGE("This file changed outside the editor. Reload the latest version before saving. Your edits are still here."),
    FOLDER_UNAVAILABLE("Folder is no longer available. Check storage access."),
    FILE_UNAVAILABLE("File is no longer available. Check storage access."),
    READ_FAILED("Cannot read this file or folder. Check storage access."),
    OPERATION_FAILED("File operation failed. Check storage access and try again."),
    INVALID_NAME("Enter a filename without path separators."),
    PROTECTED_PATH("Choose a file inside this repository, outside Git metadata and symbolic links."),
    ALREADY_EXISTS("A file or folder with this name already exists. Choose another name."),
    ACCESS_DENIED("Storage access was denied. Check this folder's permissions."),
    TOO_LARGE("This file is larger than 2 MB. Open it in an external editor."),
    BINARY("This binary file cannot be edited as text."),
    NOT_UTF8("This file is not UTF-8 text. Open it in an external editor."),
    NESTED_REPOSITORY("This folder has another Git repository inside it, so it can't be deleted here. Nothing was deleted."),
}

class RepositoryFileException(val issue: RepositoryFileIssue) : IllegalArgumentException(issue.diagnostic)

/** Deleting a folder stopped at [path]: [deleted] items were already gone, and everything else is still there. */
class FolderDeleteException(val path: String, val deleted: Int, cause: Exception) :
    IOException("Folder deletion stopped after $deleted items", cause)

class FileChangedExternallyException : IllegalStateException(RepositoryFileIssue.EXTERNAL_CHANGE.diagnostic)

fun repositoryFileIssue(error: Exception, fallback: RepositoryFileIssue): RepositoryFileIssue = when (error) {
    is FileChangedExternallyException -> RepositoryFileIssue.EXTERNAL_CHANGE
    is RepositoryFileException -> error.issue
    is java.nio.file.FileAlreadyExistsException -> RepositoryFileIssue.ALREADY_EXISTS
    is java.nio.file.AccessDeniedException, is SecurityException -> RepositoryFileIssue.ACCESS_DENIED
    is java.nio.file.NoSuchFileException -> RepositoryFileIssue.FILE_UNAVAILABLE
    else -> fallback
}

private fun requireFile(condition: Boolean, issue: RepositoryFileIssue) {
    if (!condition) throw RepositoryFileException(issue)
}

data class RepositoryFile(
    val path: String,
    val name: String,
    val isDirectory: Boolean,
    val size: Long,
    val gitStatus: String? = null,
    /** Creation time in epoch milliseconds, or null when the file system doesn't report one. */
    val created: Long? = null,
    /** Last-modified time in epoch milliseconds, or null when unavailable. */
    val modified: Long? = null,
)

/** What the file list is ordered by. Folders always stay grouped before files. */
enum class FileSortField { NAME, CREATED, MODIFIED }

/** Mirrors iOS `FileSort`: folders first, ties fall back to name A–Z, undated items last in either direction. */
data class FileSort(val field: FileSortField = FileSortField.NAME, val ascending: Boolean = true) {
    val comparator: Comparator<RepositoryFile> = Comparator { a, b ->
        if (a.isDirectory != b.isDirectory) return@Comparator if (a.isDirectory) -1 else 1
        val byName = String.CASE_INSENSITIVE_ORDER.compare(a.name, b.name)
        if (field == FileSortField.NAME) return@Comparator if (ascending) byName else -byName
        val x = if (field == FileSortField.CREATED) a.created else a.modified
        val y = if (field == FileSortField.CREATED) b.created else b.modified
        when {
            x != null && y != null && x != y -> if (ascending) x.compareTo(y) else y.compareTo(x)
            x != null && y == null -> -1
            x == null && y != null -> 1
            else -> byName
        }
    }

    companion object { val DEFAULT = FileSort() }
}

fun List<RepositoryFile>.sortedBy(sort: FileSort): List<RepositoryFile> = sortedWith(sort.comparator)

data class FileDocument(
    val path: String,
    val content: String?,
    val revision: String,
    val size: Long,
    val unavailableReason: RepositoryFileIssue? = null,
)

/** The file API never follows symlinks or accesses Git metadata. All work shares Git's path lease. */
class RepositoryFiles {
    companion object {
        const val MAX_EDITOR_BYTES = 2 * 1024 * 1024
    }

    suspend fun list(rootPath: String, directory: String = "", showHidden: Boolean = false, sort: FileSort = FileSort.DEFAULT): List<RepositoryFile> =
        RepositoryOperationCoordinator.withRepository(rootPath) {
            val root = File(rootPath).canonicalFile
            val folder = resolve(root, directory, allowRoot = true)
            requireFile(folder.isDirectory, RepositoryFileIssue.FOLDER_UNAVAILABLE)
            val children = folder.listFiles() ?: throw RepositoryFileException(RepositoryFileIssue.READ_FAILED)
            val statuses = com.bontecou.syncmd.services.git.lfs.GitLfs.open(root).use { git ->
                val status = git.status().call()
                buildMap<String, String> {
                    status.untracked.forEach { put(it, "?") }
                    status.added.forEach { put(it, "A") }
                    status.changed.forEach { put(it, "S") }
                    status.removed.forEach { put(it, "D") }
                    status.missing.forEach { put(it, "D") }
                    status.modified.forEach { put(it, if (containsKey(it)) "S+M" else "M") }
                    status.conflicting.forEach { put(it, "!") }
                }
            }
            children.asSequence()
                .filter { !it.name.equals(".git", ignoreCase = true) }
                .filter { showHidden || !it.name.startsWith(".") }
                .filterNot { Files.isSymbolicLink(it.toPath()) }
                .map { file ->
                    val relative = file.relativeTo(root).invariantSeparatorsPath
                    val status = statuses[relative] ?: if (file.isDirectory) {
                        val nested = statuses.filterKeys { it.startsWith("$relative/") }.values
                        if (nested.contains("!")) "!" else nested.firstOrNull()
                    } else null
                    val attributes = runCatching { Files.readAttributes(file.toPath(), java.nio.file.attribute.BasicFileAttributes::class.java) }.getOrNull()
                    RepositoryFile(
                        relative, file.name, file.isDirectory, file.length(), status,
                        created = attributes?.creationTime()?.toMillis()?.takeIf { it > 0 },
                        modified = attributes?.lastModifiedTime()?.toMillis()?.takeIf { it > 0 },
                    )
                }
                .toList()
                .sortedBy(sort)
        }

    suspend fun read(rootPath: String, path: String): FileDocument =
        RepositoryOperationCoordinator.withRepository(rootPath) { readDocument(resolve(File(rootPath).canonicalFile, path), path) }

    suspend fun save(rootPath: String, document: FileDocument, content: String): FileDocument =
        RepositoryOperationCoordinator.withRepository(rootPath) {
            requireFile(document.content != null, document.unavailableReason ?: RepositoryFileIssue.BINARY)
            val file = resolve(File(rootPath).canonicalFile, document.path)
            verifyRevision(file, document.revision)
            val encoder = Charsets.UTF_8.newEncoder().onMalformedInput(CodingErrorAction.REPORT)
            val buffer = encoder.encode(java.nio.CharBuffer.wrap(content))
            requireFile(buffer.remaining() <= MAX_EDITOR_BYTES, RepositoryFileIssue.TOO_LARGE)
            val bytes = ByteArray(buffer.remaining()).also { buffer.get(it) }
            val temp = Files.createTempFile(file.parentFile.toPath(), ".gitsync-save-", ".tmp")
            try {
                java.io.FileOutputStream(temp.toFile()).use { output -> output.write(bytes); output.fd.sync() }
                val permissions = runCatching { Files.getPosixFilePermissions(file.toPath()) }.getOrNull()
                if (permissions != null && Files.getPosixFilePermissions(temp) != permissions) {
                    Files.setPosixFilePermissions(temp, permissions)
                }
                // A second check catches changes made by other apps while preparing the write.
                verifyRevision(file, document.revision)
                try {
                    Files.move(temp, file.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
                } catch (_: AtomicMoveNotSupportedException) {
                    Files.move(temp, file.toPath(), StandardCopyOption.REPLACE_EXISTING)
                }
            } finally {
                Files.deleteIfExists(temp)
            }
            readDocument(file, document.path)
        }

    suspend fun create(rootPath: String, directory: String, name: String, isDirectory: Boolean = false): String =
        RepositoryOperationCoordinator.withRepository(rootPath) {
            validateName(name)
            val root = File(rootPath).canonicalFile
            val parent = resolve(root, directory, allowRoot = true)
            requireFile(parent.isDirectory, RepositoryFileIssue.FOLDER_UNAVAILABLE)
            val path = listOf(directory.trimEnd('/'), name).filter { it.isNotEmpty() }.joinToString("/")
            val target = resolve(root, path)
            if (isDirectory) Files.createDirectory(target.toPath()) else Files.createFile(target.toPath())
            path
        }

    suspend fun rename(rootPath: String, path: String, name: String): String =
        RepositoryOperationCoordinator.withRepository(rootPath) {
            validateName(name)
            val root = File(rootPath).canonicalFile
            val file = resolve(root, path)
            requireFile(file.exists(), RepositoryFileIssue.FILE_UNAVAILABLE)
            val parent = path.substringBeforeLast('/', "")
            val next = listOf(parent, name).filter { it.isNotEmpty() }.joinToString("/")
            val target = resolve(root, next)
            if (file == target) return@withRepository path
            // No REPLACE_EXISTING: renaming must never overwrite another file.
            Files.move(file.toPath(), target.toPath())
            next
        }

    suspend fun delete(rootPath: String, document: FileDocument) =
        RepositoryOperationCoordinator.withRepository(rootPath) {
            val file = resolve(File(rootPath).canonicalFile, document.path)
            verifyRevision(file, document.revision)
            Files.delete(file.toPath())
        }

    /** Removes an empty folder; anything inside it keeps the folder in place. */
    suspend fun deleteEmptyFolder(rootPath: String, path: String) =
        RepositoryOperationCoordinator.withRepository(rootPath) {
            val folder = resolve(File(rootPath).canonicalFile, path)
            requireFile(folder.isDirectory, RepositoryFileIssue.FOLDER_UNAVAILABLE)
            // Files.delete refuses a non-empty directory, so nothing inside can be lost.
            Files.delete(folder.toPath())
        }

    /** Everything inside a folder, at any depth: files, folders, hidden items and symbolic links. */
    suspend fun countFolderItems(rootPath: String, path: String): Int =
        RepositoryOperationCoordinator.withRepository(rootPath) {
            val root = File(rootPath).canonicalFile
            folderContents(root, resolve(root, path)).size - 1
        }

    /**
     * Deletes a folder and everything in it. Symbolic links are removed, never followed. Nothing is touched when
     * the folder can't be read completely or has Git metadata inside; after that, the first item that can't be
     * deleted stops the operation with [FolderDeleteException].
     */
    suspend fun deleteFolder(rootPath: String, path: String) =
        RepositoryOperationCoordinator.withRepository(rootPath) {
            val root = File(rootPath).canonicalFile
            var deleted = 0
            // Only items seen by the scan are deleted. One that another app adds meanwhile keeps its folder in place.
            for (item in folderContents(root, resolve(root, path))) {
                try {
                    if (Files.deleteIfExists(item)) deleted++
                } catch (e: Exception) {
                    throw FolderDeleteException(relativePath(root, item), deleted, e)
                }
            }
        }

    /** The folder's contents, children before their parent and the folder itself last. */
    private fun folderContents(root: File, folder: File): List<Path> {
        requireFile(folder.isDirectory, RepositoryFileIssue.FOLDER_UNAVAILABLE)
        val items = mutableListOf<Path>()
        // Without FOLLOW_LINKS, a link to a folder is visited as a single item.
        Files.walkFileTree(folder.toPath(), object : SimpleFileVisitor<Path>() {
            override fun preVisitDirectory(dir: Path, attrs: BasicFileAttributes): FileVisitResult {
                requireNotGitMetadata(dir)
                return FileVisitResult.CONTINUE
            }
            override fun visitFile(file: Path, attrs: BasicFileAttributes): FileVisitResult {
                requireNotGitMetadata(file)
                items.add(file)
                return FileVisitResult.CONTINUE
            }
            override fun visitFileFailed(file: Path, error: IOException): FileVisitResult =
                throw FolderDeleteException(relativePath(root, file), 0, error)
            override fun postVisitDirectory(dir: Path, error: IOException?): FileVisitResult {
                if (error != null) throw FolderDeleteException(relativePath(root, dir), 0, error)
                items.add(dir)
                return FileVisitResult.CONTINUE
            }
        })
        return items
    }

    /** Submodules and worktrees have a `.git` file instead of a folder; both are protected. */
    private fun requireNotGitMetadata(item: Path) =
        requireFile(!item.fileName.toString().equals(".git", ignoreCase = true), RepositoryFileIssue.NESTED_REPOSITORY)

    private fun relativePath(root: File, item: Path): String = item.toFile().relativeTo(root).invariantSeparatorsPath

    private fun readDocument(file: File, path: String): FileDocument {
        requireFile(file.isFile, RepositoryFileIssue.FILE_UNAVAILABLE)
        if (file.length() > MAX_EDITOR_BYTES) {
            return FileDocument(path, null, hash(file), file.length(), RepositoryFileIssue.TOO_LARGE)
        }
        val bytes = file.inputStream().use { input ->
            val output = java.io.ByteArrayOutputStream()
            val buffer = ByteArray(8192)
            var remaining = MAX_EDITOR_BYTES + 1
            while (remaining > 0) {
                val count = input.read(buffer, 0, minOf(buffer.size, remaining))
                if (count < 0) break
                output.write(buffer, 0, count)
                remaining -= count
            }
            output.toByteArray()
        }
        if (bytes.size > MAX_EDITOR_BYTES) {
            return FileDocument(path, null, hash(file), file.length(), RepositoryFileIssue.TOO_LARGE)
        }
        val revision = hash(bytes)
        if (bytes.any { it == 0.toByte() }) return FileDocument(path, null, revision, bytes.size.toLong(), RepositoryFileIssue.BINARY)
        val text = runCatching {
            Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(bytes)).toString()
        }.getOrNull()
        return FileDocument(path, text, revision, bytes.size.toLong(), if (text == null) RepositoryFileIssue.NOT_UTF8 else null)
    }

    private fun verifyRevision(file: File, expected: String) {
        if (!file.isFile || hash(file) != expected) throw FileChangedExternallyException()
    }

    private fun hash(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(8192)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                digest.update(buffer, 0, count)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }
    private fun hash(bytes: ByteArray): String = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    private fun resolve(root: File, relative: String, allowRoot: Boolean = false): File {
        requireFile(root.isDirectory, RepositoryFileIssue.FOLDER_UNAVAILABLE)
        requireFile(!File(relative).isAbsolute && '\\' !in relative && '\u0000' !in relative, RepositoryFileIssue.PROTECTED_PATH)
        val segments = relative.split('/').filter { it.isNotEmpty() }
        requireFile(segments.none { it == "." || it == ".." || it.equals(".git", ignoreCase = true) }, RepositoryFileIssue.PROTECTED_PATH)
        requireFile(allowRoot || segments.isNotEmpty(), RepositoryFileIssue.PROTECTED_PATH)
        var candidate = root
        for (segment in segments) {
            candidate = File(candidate, segment)
            requireFile(!Files.isSymbolicLink(candidate.toPath()), RepositoryFileIssue.PROTECTED_PATH)
        }
        val canonical = candidate.canonicalFile
        requireFile((allowRoot && canonical == root) || canonical.path.startsWith(root.path + File.separator), RepositoryFileIssue.PROTECTED_PATH)
        return canonical
    }

    private fun validateName(name: String) {
        requireFile(name.isNotBlank() && name != "." && name != ".." && !name.equals(".git", ignoreCase = true)
            && name.none { it == '/' || it == '\\' || it == '\u0000' || it == '\n' || it == '\r' }, RepositoryFileIssue.INVALID_NAME)
    }
}
