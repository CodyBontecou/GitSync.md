package com.bontecou.syncmd.services.git

import org.eclipse.jgit.api.Git
import org.eclipse.jgit.transport.RefSpec
import java.io.File

/**
 * Argent QA fixtures for the sample workspace. Only reachable from the app's DEBUG launch hook
 * (`debug/QaFixtures`); release builds never call it.
 */
object SampleQaFixtures {
    /** Issue #130: `main` moved to `origin/main` without a checkout (Obsidian Git <= 2.41 on mobile). */
    fun seedStaleWorktree(workspace: File, peerDir: File) {
        workspace.deleteRecursively(); peerDir.deleteRecursively()
        check(workspace.mkdirs())
        val remote = File(workspace, "sample-remote.git")
        val working = File(workspace, "sample-repository")
        Git.init().setDirectory(remote).setBare(true).setInitialBranch("main").call().close()
        Git.init().setDirectory(working).setInitialBranch("main").call().use { git ->
            git.repository.config.apply {
                setString("user", null, "name", "Sample Author")
                setString("user", null, "email", "sample@example.invalid")
                setString("remote", "origin", "url", remote.toURI().toString())
                setStringList("remote", "origin", "fetch", listOf("+refs/heads/*:refs/remotes/origin/*"))
                setString("branch", "main", "remote", "origin")
                setString("branch", "main", "merge", "refs/heads/main")
                save()
            }
            File(working, "README.md").writeText("# QA sample\n\nIssue #130 fixture.\n")
            File(working, "notes").mkdirs()
            File(working, "notes/hello.md").writeText("# Hello\n\nBase note.\n")
            git.add().addFilepattern(".").call()
            git.commit().setMessage("Base state").call()
            git.push().setRemote("origin").setRefSpecs(RefSpec("refs/heads/main:refs/heads/main")).call()
        }
        // Another device pushes an edit.
        Git.cloneRepository().setURI(remote.toURI().toString()).setDirectory(peerDir).call().use { peer ->
            File(peerDir, "notes/hello.md").writeText("# Hello\n\nUpdated remote note.\n")
            peer.add().addFilepattern(".").call()
            peer.commit().setMessage("Remote note").setAuthor("Desktop", "desktop@example.invalid")
                .setCommitter("Desktop", "desktop@example.invalid").call()
            peer.push().setRefSpecs(RefSpec("HEAD:refs/heads/main")).call()
        }
        peerDir.deleteRecursively()
        // The other client fetched and moved the branch, then its checkout failed.
        Git.open(working).use { git ->
            git.fetch().setRemote("origin").call()
            val target = git.repository.exactRef("refs/remotes/origin/main").objectId
            git.repository.updateRef("refs/heads/main").apply {
                setNewObjectId(target)
                isForceUpdate = true
                disableRefLog()
            }.update()
        }
    }

    /**
     * Issue #443: the sample repository plus a branch `feature/remote-only` that exists only on the
     * remote (another device pushed it; this clone fetched it). With [dirty] the worktree also has an
     * uncommitted edit, which must block switching to it.
     */
    fun seedRemoteOnlyBranch(workspace: File, peerDir: File, dirty: Boolean) {
        seedStaleWorktree(workspace, peerDir)
        val remote = File(workspace, "sample-remote.git")
        val working = File(workspace, "sample-repository")
        Git.open(working).use { git ->
            git.reset().setMode(org.eclipse.jgit.api.ResetCommand.ResetType.HARD).call()
        }
        Git.cloneRepository().setURI(remote.toURI().toString()).setDirectory(peerDir).call().use { peer ->
            peer.checkout().setCreateBranch(true).setName("feature/remote-only").call()
            File(peerDir, "remote-only.md").writeText("# Remote only\n")
            peer.add().addFilepattern(".").call()
            peer.commit().setMessage("Start the remote-only branch").setAuthor("Desktop", "desktop@example.invalid")
                .setCommitter("Desktop", "desktop@example.invalid").call()
            peer.push().setRefSpecs(RefSpec("refs/heads/feature/remote-only:refs/heads/feature/remote-only")).call()
        }
        peerDir.deleteRecursively()
        Git.open(working).use { it.fetch().setRemote("origin").call() }
        if (dirty) File(working, "README.md").appendText("\nUncommitted edit.\n")
    }

    /**
     * Issue #573: a commit that adds, edits, deletes and renames files (one with a non-ASCII name), then one
     * that adds 400 notes.
     */
    fun commitFileChanges(working: File) = Git.open(working).use { git ->
        fun commit(message: String) {
            git.add().addFilepattern(".").call()
            git.add().setUpdate(true).addFilepattern(".").call()
            git.commit().setMessage(message).setAuthor("QA", "qa@example.invalid")
                .setCommitter("QA", "qa@example.invalid").setSign(false).call()
        }
        File(working, "ideas").mkdirs()
        File(working, "ideas/draft.md").writeText((1..20).joinToString("\n") { "Draft line $it" })
        File(working, "old-inbox.md").writeText("# Old inbox\n")
        commit("Start the ideas folder")
        File(working, "projects").mkdirs()
        check(File(working, "ideas/draft.md").renameTo(File(working, "projects/plan.md")))
        check(File(working, "old-inbox.md").delete())
        File(working, "README.md").appendText("\nReorganised.\n")
        File(working, "ideas/café-日記.md").writeText("# Café\n")
        commit("Reorganise notes\n\nMoved the draft into projects.")
        File(working, "archive").mkdirs()
        for (n in 1..400) File(working, "archive/note-%03d.md".format(n)).writeText("# Note $n\n")
        commit("Import 400 notes")
    }

    /** Issue #458: one local, unpushed commit that adds [name], so Push publishes exactly one commit. */
    fun commitLocalFile(working: File, name: String, text: String) {
        File(working, name).writeText(text)
        Git.open(working).use { git ->
            git.add().addFilepattern(name).call()
            git.commit().setMessage("Add $name").setAuthor("QA", "qa@example.invalid")
                .setCommitter("QA", "qa@example.invalid").setSign(false).call()
        }
    }

    /** Issue #459: leaves .git/MERGE_HEAD (pointing at HEAD) so the commit sheet sees a merge in progress. */
    fun markMergeInProgress(working: File) {
        Git.open(working).use { git -> File(working, ".git/MERGE_HEAD").writeText(git.repository.resolve("HEAD").name + "\n") }
    }

    /** Issue #574: leaves README.md with an unresolved merge between two local branches. */
    fun markConflicted(working: File) {
        Git.open(working).use { git ->
            val author = org.eclipse.jgit.lib.PersonIdent("QA", "qa@example.invalid")
            fun commit(text: String) {
                File(working, "README.md").writeText(text); git.add().addFilepattern("README.md").call()
                git.commit().setMessage(text.trim()).setAuthor(author).setCommitter(author).setSign(false).call()
            }
            git.checkout().setCreateBranch(true).setName("other").call(); commit("Theirs\n")
            git.checkout().setName("main").call(); commit("Ours\n")
            git.merge().include(git.repository.resolve("other")).call()
        }
    }

    /** Obsidian connection QA: a one-commit repository whose origin is a GitHub URL (never contacted). */
    fun createObsidianVault(root: File, remote: String) {
        Git.init().setDirectory(root).setInitialBranch("main").call().use { git ->
            // Set explicitly so JGit never resolves a default email through a hostname lookup (main thread).
            git.repository.config.apply { setString("user", null, "name", "Fixture"); setString("user", null, "email", "fixture@example.invalid"); save() }
            File(root, "note.md").writeText("Keep this note\n"); git.add().addFilepattern(".").call()
            git.commit().setMessage("Initial").setAuthor("Fixture", "fixture@example.invalid")
                .setCommitter("Fixture", "fixture@example.invalid").setSign(false).call()
            git.repository.config.apply { setString("remote", "origin", "url", remote); save() }
        }
    }
}
