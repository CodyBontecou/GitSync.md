package com.bontecou.syncmd.services.git

import org.eclipse.jgit.api.Git
import org.eclipse.jgit.lib.ObjectId
import org.eclipse.jgit.lib.Repository
import java.io.File
import java.util.Properties
import java.util.UUID

/**
 * Takes back a fast-forward that was cut off while it was replacing files.
 *
 * JGit replaces the files first and moves the branch last. If Android kills the app in between, the
 * vault keeps the old HEAD, some files from the incoming commit and JGit's `index.lock`. That looks
 * like thousands of local edits, so every later Background Sync stops, and committing them would
 * publish the incoming changes as the user's own.
 *
 * [begin] records the update before the first file changes. The next operation on the repository
 * finds the record, removes the locks that update left, and puts back only paths that still hold
 * exactly the incoming version. Any other content is a local edit and is kept. A normal pull can
 * then start again. Edits that pull had set aside ([IncomingUntrack]) are put back too.
 */
object InterruptedPull {
    const val MARKER_FILE = "gitsync-pull-in-progress"

    /** A lock that can't be tied to the interrupted update may belong to another Git app until it is this old. */
    const val UNPROVEN_LOCK_AGE_MS = 10 * 60_000L

    /** Shared storage can round file times to two seconds. */
    private const val FILE_TIME_ROUNDING_MS = 2_000L

    /** Identifies this process: a lock can only be left over once the process that took it is gone. */
    private val process = UUID.randomUUID().toString()

    internal fun begin(repository: Repository, head: ObjectId, target: ObjectId, owner: String = process) {
        val values = Properties().apply {
            setProperty("head", head.name); setProperty("target", target.name)
            setProperty("branch", repository.fullBranch); setProperty("process", owner)
        }
        marker(repository.directory).outputStream().use { values.store(it, null); it.fd.sync() }
    }

    internal fun finished(repository: Repository) { marker(repository.directory).delete() }

    /** Call with the repository lease held. Never throws: on a problem the record stays for the next operation. */
    internal fun recover(path: String, now: Long = System.currentTimeMillis()) {
        val marker = marker(File(path, ".git"))
        if (!marker.isFile && !File(path, ".git/${IncomingUntrack.SAVED_FOLDER}").isDirectory) return
        runCatching {
            LocalPullRepository().open(path).use { git ->
                if (marker.isFile) recover(git, marker, now)
                if (!marker.exists()) IncomingUntrack.restoreSaved(git)
            }
        }
    }

    private fun recover(git: Git, marker: File, now: Long) {
        val repository = git.repository
        val values = Properties().apply { marker.inputStream().use(::load) }
        val branch = values.getProperty("branch")
        val head = runCatching { ObjectId.fromString(values.getProperty("head")) }.getOrNull()
        val target = runCatching { ObjectId.fromString(values.getProperty("target")) }.getOrNull()
        // The update finished, or the repository moved on without us: its files are not ours to change.
        if (head == null || target == null || branch == null ||
            repository.fullBranch != branch || repository.exactRef(branch)?.objectId != head) {
            marker.delete(); return
        }
        val report = PendingCheckoutInspector.classify(repository, target, head)
        val locks = listOf("index.lock", "$branch.lock").map { File(repository.directory, it) }.filter { it.isFile }
        if (locks.isNotEmpty()) {
            if (values.getProperty("process") == process) return
            // JGit holds the index lock from before the first replaced file, so replaced files prove
            // no other app could have taken it since.
            val ours = locks.all { lock ->
                lock.lastModified() >= marker.lastModified() - FILE_TIME_ROUNDING_MS &&
                    (report.needsFinishing || now - lock.lastModified() >= UNPROVEN_LOCK_AGE_MS)
            }
            if (!ours || !locks.all { it.delete() }) return
        }
        removeTemporaryFiles(repository, report, marker.lastModified())
        if (report.needsFinishing) {
            PendingCheckoutInspector.applyHead(git, report)
            if (PendingCheckoutInspector.classify(repository, target, head).needsFinishing) return
        }
        marker.delete()
    }

    /** JGit writes each file as `._<name><number>.tmp` beside it before renaming it into place. */
    private fun removeTemporaryFiles(repository: Repository, report: PendingCheckoutReport, since: Long) {
        val head = ObjectId.fromString(report.headCommit); val target = ObjectId.fromString(report.baseCommit)
        PendingCheckoutInspector.changedPaths(repository, head, target).groupBy({ it.substringBeforeLast('/', "") }, { it.substringAfterLast('/') })
            .forEach { (folder, names) ->
                val known = names.toSet()
                File(repository.workTree, folder).listFiles().orEmpty().forEach { file ->
                    val original = TEMPORARY.matchEntire(file.name)?.groupValues?.get(1)
                    if (original in known && file.isFile && file.lastModified() >= since - FILE_TIME_ROUNDING_MS) file.delete()
                }
            }
    }
    private val TEMPORARY = Regex("""\._(.+?)-?\d+\.tmp""")

    private fun marker(gitDirectory: File) = File(gitDirectory, MARKER_FILE)
}
