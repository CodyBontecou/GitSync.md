package com.bontecou.syncmd.services.automation

import com.bontecou.syncmd.services.git.*
import com.google.common.truth.Truth.assertThat
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import org.eclipse.jgit.api.Git
import org.eclipse.jgit.transport.RefSpec
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class SyncAllRunnerTest {
    @get:Rule val temporary = TemporaryFolder()
    private lateinit var workspace: File
    private var targets = listOf<PullAllTarget>()
    private var account = "owner-a"
    private val runner = SyncAllRunner(RepositoryActionRunner(LocalDiffRepository(), LocalPullRepository(), LocalRemoteRepository(),
        { "Author" to "author@example.invalid" }), { targets }, { account })

    @Before fun setup() { workspace = temporary.newFolder().canonicalFile }

    private fun commit(folder: File, text: String) = Git.open(folder).use { git ->
        File(folder, "note.md").writeText(text); git.add().addFilepattern(".").call()
        git.commit().setMessage(text).setAuthor("Fixture", "fixture@example.invalid").setCommitter("Fixture", "fixture@example.invalid").call().name
    }
    private fun bare(name: String) = File(workspace, "$name.git")
    private fun seed(name: String) = File(workspace, "$name-seed")
    private fun publish(name: String) = Git.open(seed(name)).use { it.push().setRemote(bare(name).toURI().toString()).setRefSpecs(RefSpec("refs/heads/main:refs/heads/main")).call() }
    private fun head(folder: File) = Git.open(folder).use { it.repository.resolve("HEAD").name }
    /** A clone with a remote of its own, added to the catalog. */
    private fun vault(name: String): File {
        Git.init().setDirectory(bare(name)).setBare(true).setInitialBranch("main").call().close()
        Git.init().setDirectory(seed(name)).setInitialBranch("main").call().close()
        commit(seed(name), "Initial"); publish(name)
        val root = File(workspace, name)
        Git.cloneRepository().setDirectory(root).setURI(bare(name).toURI().toString()).call().close()
        targets = targets + PullAllTarget(root.path, name, "registration-$name")
        return root
    }
    /** Leaves note.md with an unresolved merge. */
    private fun conflict(root: File) {
        Git.open(root).use { git ->
            git.checkout().setCreateBranch(true).setName("other").call(); commit(root, "Theirs")
            git.checkout().setName("main").call(); commit(root, "Ours")
            git.merge().include(git.repository.resolve("other")).call()
            assertThat(git.status().call().conflicting).containsExactly("note.md")
        }
    }

    @Test fun `syncs the changed vault, leaves the clean one and reports the conflicted one without stopping`() = runBlocking {
        val conflicted = vault("conflicted"); val clean = vault("clean"); val changed = vault("changed")
        conflict(conflicted)
        val conflictedHead = head(conflicted); val conflictedRemote = head(bare("conflicted")); val cleanHead = head(clean)
        File(changed, "note.md").writeText("Edited on this phone")
        val order = mutableListOf<String>()
        val results = runner.run(runner.review().vaults, "My message", onStart = { target, total -> assertThat(total).isEqualTo(3); order += target.name })

        assertThat(order).containsExactly("conflicted", "clean", "changed").inOrder()
        assertThat(results.map { it.outcome }).containsExactly(SyncAllOutcome.ATTENTION, SyncAllOutcome.UNCHANGED, SyncAllOutcome.SYNCED).inOrder()
        assertThat(results.first().action!!.problem).isEqualTo(RepositoryActionProblem.UNSAFE)
        assertThat(head(conflicted)).isEqualTo(conflictedHead); assertThat(head(bare("conflicted"))).isEqualTo(conflictedRemote)
        assertThat(head(clean)).isEqualTo(cleanHead)
        assertThat(head(bare("changed"))).isEqualTo(head(changed))
        Git.open(changed).use { assertThat(it.log().setMaxCount(1).call().single().fullMessage).isEqualTo("My message") }
    }

    @Test fun `pulls incoming commits`() = runBlocking {
        val root = vault("behind"); val incoming = commit(seed("behind"), "Incoming"); publish("behind")
        assertThat(runner.run(runner.review().vaults, "Message").single().outcome).isEqualTo(SyncAllOutcome.SYNCED)
        assertThat(head(root)).isEqualTo(incoming)
    }

    @Test fun `an unapproved, changed or revoked caller commits and pushes nothing`() = runBlocking {
        val root = vault("notes"); val before = head(root)
        File(root, "note.md").writeText("Keep this draft")
        suspend fun refused(approved: List<SyncAllVault>, authorize: () -> Unit = {}) {
            val result = runner.run(approved, "Message", authorize).single()
            assertThat(result.outcome).isEqualTo(SyncAllOutcome.ATTENTION); assertThat(result.approved).isFalse()
            assertThat(head(root)).isEqualTo(before); assertThat(head(bare("notes"))).isEqualTo(before)
            Git.open(root).use { assertThat(it.status().call().modified).containsExactly("note.md") }
        }
        val approved = runner.review().vaults
        refused(emptyList())
        refused(approved) { error("Revoked") }
        account = "owner-b"; refused(approved); account = "owner-a"
        val registered = targets; targets = targets.map { it.copy(registration = "replaced") }; refused(approved); targets = registered
        Git.open(root).use { it.repository.config.apply { setString("remote", "origin", "pushurl", "https://example.invalid/other.git"); save() } }
        refused(approved)
    }

    @Test fun `a revocation between vaults stops the rest`() = runBlocking {
        val first = vault("first"); val second = vault("second"); val before = head(second)
        listOf(first, second).forEach { File(it, "note.md").writeText("Edited") }
        var revoked = false
        val results = runner.run(runner.review().vaults, "Message", { check(!revoked) }, onResult = { revoked = true })
        assertThat(results.map { it.outcome }).containsExactly(SyncAllOutcome.SYNCED, SyncAllOutcome.ATTENTION).inOrder()
        assertThat(head(second)).isEqualTo(before)
    }

    @Test fun `a vault with no remote is unchanged and an unreadable one needs attention`() = runBlocking {
        val local = File(workspace, "local"); Git.init().setDirectory(local).setInitialBranch("main").call().close(); commit(local, "Local")
        val broken = File(workspace, "broken").apply { mkdir() }
        targets = listOf(PullAllTarget(local.path, "local"), PullAllTarget(broken.path, "broken"))
        val review = runner.review()
        assertThat(review.unavailable.map { it.name }).containsExactly("broken")
        assertThat(runner.run(review.vaults, "Message").map { it.outcome }).containsExactly(SyncAllOutcome.UNCHANGED, SyncAllOutcome.ATTENTION).inOrder()
    }

    @Test fun `a second run and Pull All are refused while one is running`() = runBlocking {
        vault("notes"); val approved = runner.review().vaults
        val started = CompletableDeferred<Unit>(); val release = CompletableDeferred<Unit>()
        val first = async { runner.run(approved, "Message", onStart = { _, _ -> started.complete(Unit); release.await() }) }
        started.await()
        assertThat(runCatching { runner.run(approved, "Message") }.exceptionOrNull()).isInstanceOf(PullAllBusy::class.java)
        assertThat(runCatching { PullAllRunner(LocalPullRepository()).run(targets) }.exceptionOrNull()).isInstanceOf(PullAllBusy::class.java)
        release.complete(Unit)
        assertThat(first.await()).hasSize(1)
        assertThat(runner.run(approved, "Message")).hasSize(1)
    }

    @Test fun `sync-all links name no repository, and only counts go back to the caller`() {
        val request = RepositoryCallbackProtocol.parse("syncmd://x-callback-url/sync-all?message=Evening&x-success=caller%3A%2F%2Fdone%3Fsynced%3Dold")
        assertThat(request.problem).isNull(); assertThat(request.allVaults).isTrue(); assertThat(request.action).isEqualTo(RepositoryAction.SYNC)
        assertThat(RepositoryCallbackProtocol.parse(RepositoryCallbackProtocol.requestUrl(request))).isEqualTo(request)
        assertThat(RepositoryCallbackProtocol.parse("syncmd://x-callback-url/sync-all").message).isEqualTo("Update from GitSync.md")
        assertThat(RepositoryCallbackProtocol.parse("syncmd://x-callback-url/sync-all?repo=Notes").problem).isEqualTo(CallbackProblem.INVALID_REQUEST)
        fun result(name: String, outcome: SyncAllOutcome) = SyncAllResult(PullAllTarget("/private/$name", name), outcome)
        val ok = RepositoryCallbackProtocol.response(request, listOf(result("a", SyncAllOutcome.SYNCED), result("b", SyncAllOutcome.UNCHANGED)))
        assertThat(RepositoryCallbackProtocol.destination(request, ok)).isEqualTo("caller://done?status=ok&action=sync-all&synced=1&unchanged=1&attention=0")
        val partial = RepositoryCallbackProtocol.response(request, listOf(result("a", SyncAllOutcome.SYNCED), result("b", SyncAllOutcome.ATTENTION)))
        assertThat(partial.success).isFalse(); assertThat(partial.values["errorCode"]).isEqualTo("failed"); assertThat(partial.values["attention"]).isEqualTo("1")
        assertThat(partial.values.values.none { "private" in it }).isTrue()
    }
}
