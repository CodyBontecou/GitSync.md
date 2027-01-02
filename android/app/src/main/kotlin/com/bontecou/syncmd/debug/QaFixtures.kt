package com.bontecou.syncmd.debug

import android.content.Context
import android.content.Intent
import com.bontecou.syncmd.BuildConfig
import java.io.File

/**
 * DEBUG-only Argent QA fixtures (no-ops in release builds). Launch with
 * `-e syncmd.qaFixture stale-worktree` to rebuild the app's own sample repository (and nothing
 * else) in a state no UI action can produce:
 *
 * - `stale-worktree` (issue #130): `main` moved to `origin/main` without a checkout, as
 *   Obsidian Git <= 2.41 on mobile left it. Index and files still hold the base commit.
 *
 * The sample vault is then opened, like the Guide's "Try a sample" does.
 *
 * - `remote-only-branch` / `remote-only-branch-dirty` (issue #443, .argent/e2e/issue443-*.yaml): the
 *   sample vault with branch `feature/remote-only` on the remote only; `-dirty` also leaves an
 *   uncommitted README.md edit. Marks onboarding finished and opens the sample vault.
 *
 * - `file-sort` (issue #444, .argent/e2e/issue444-android-file-sort.yaml): the sample vault with a
 *   clean tree, a `zz-folder`, and every file given a fixed modified time (`alpha-old.md` 2020,
 *   `zeta-new.md` 2024, the rest 2019); clears the saved file sort. Marks onboarding finished and
 *   opens the sample vault.
 *
 * - `folder-delete` (issue #579, .argent/e2e/issue579-android-delete-folder.yaml): the sample vault with
 *   `archive/` (4 items inside: a committed note, a subfolder with an uncommitted note, a hidden file)
 *   and `projects/`, which has another Git repository inside. Marks onboarding finished and opens the
 *   sample vault.
 *
 * - `sync-all` (issue #574, .argent/e2e/issue574-android-sync-all.yaml): replaces the vault list with three app-owned
 *   vaults on on-device remotes: the sample ("Changed notes") with an uncommitted edit, "Clean notes" and
 *   "Conflicted notes" with an unresolved merge. Clears Sync all approvals and the app's notifications. Marks onboarding finished and opens the sample.
 *
 * - `commit-files` (issue #573, .argent/e2e/issue573-android-commit-files.yaml): the sample vault with a
 *   commit that adds, edits, deletes and renames files, then one that adds 400 notes. Marks onboarding
 *   finished and opens the sample vault.
 *
 * - `lfs-prompt` (issue #570, .argent/e2e/issue570-android-lfs-prompt.yaml): the sample vault with an
 *   uncommitted README.md edit and two new PDFs, `papers/field-guide.pdf` and `papers/Scan.Pdf`. Marks
 *   onboarding finished and opens the sample vault. `layout=tabletop` forces the half-open foldable board.
 *   `width=<dp>` draws the activity smaller, as if its window were that wide, for the list-detail layout.
 *
 * - `whats-new` (What's New changelog, .argent/e2e/whats-new-changelog-android.yaml): pretend the
 *   user finished onboarding on an older version, so the home screen shows the changelog sheet as
 *   it does after a Play update. `syncmd://qa-fixture/whats-new?from=1.1.2&appearance=dark&changelog=ios`
 *   (or extras `syncmd.whatsNewFrom`, `syncmd.appearance`, `syncmd.changelogFixture`). `from` is the
 *   last seen versionName (default: none), `appearance` forces light|dark for this process without
 *   saving it (`system` clears it), `changelog=ios` reads the iPhone app's CHANGELOG.md and video
 *   from debug assets so the media paths can be exercised. Writes only the app_guide and whats_new
 *   preferences; repositories and accounts are untouched.
 *
 * - `analytics` (anonymous setup counts, .argent/e2e/android-analytics-consent-*.yaml):
 *   `syncmd://qa-fixture/analytics?region=opt-in|opt-out&reset=1&onboarding=1` (or extras
 *   `syncmd.analyticsRegion`, `syncmd.analyticsReset`, `syncmd.onboarding`). `region` forces the
 *   consent rule for this process instead of asking gitsync.md; `reset=1` clears the sharing
 *   choice, the once-per-install set and the unsent queue; `onboarding=1` reopens the welcome
 *   screen (app_guide `completed` = false). Debug builds never post: batches go to logcat
 *   (tag AppMilestones). Repositories and accounts are untouched.
 */
object QaFixtures {
    const val EXTRA = "syncmd.qaFixture"

    /** Debug only: forces the adaptive layout (the split-screen board otherwise needs a narrow multi-window). */
    val layoutOverride = androidx.compose.runtime.mutableStateOf<com.bontecou.syncmd.ui.util.AdaptiveLayout?>(null)

    /** Set when a fixture was seeded; AppShell opens the sample vault and clears it. */
    val openSample = kotlinx.coroutines.flow.MutableStateFlow(false)

    /** Bumped when a fixture rewrote the app guide preferences; AppShell reloads the guide. */
    val guideChanged = kotlinx.coroutines.flow.MutableStateFlow(0)

    /**
     * Issue #578: `demo-home?second=1&rules=1` also includes both vaults in Background Sync (pull on), the second
     * one Wi-Fi only. The reviewed remote is a reserved address that doesn't match, so no pass reaches the network.
     * With `crash=1` (issue #577) the app then really crashes during an automatic run of the sample vault, so the next
     * launch finds automatic sync paused.
     * `demo-home?rules=0` clears Background Sync instead: no vault has been included and no rule picked.
     */
    private fun resetBackgroundSync(context: Context) = listOf("background_sync", "background_sync_globals", "background_sync_guard").forEach {
        check(context.getSharedPreferences(it, Context.MODE_PRIVATE).edit().clear().commit())
    }
    private fun seedBackgroundRules(context: Context) {
        fun policy(workspace: String, name: String, wifiOnly: Boolean): com.bontecou.syncmd.services.background.BackgroundPolicy {
            val path = com.bontecou.syncmd.services.git.SampleRepository.openOrCreate(File(context.filesDir, workspace)).canonicalPath
            val url = "https://example.invalid/qa/notes.git"
            return com.bontecou.syncmd.services.background.BackgroundPolicy(java.util.UUID.randomUUID().toString(),
                com.bontecou.syncmd.services.automation.PullAllTarget(path, name), "qa-fixture", "main", "origin", "main", url, url, null, wifiOnly = wifiOnly)
        }
        val policies = listOf(policy("sample-workspace", "Sample repository", false), policy("qa-second-workspace", "Second vault", true))
        val store = com.bontecou.syncmd.background.BackgroundSyncStore(context)
        store.configure(store.read().generation) { it.copy(pull = true, push = false, policies = policies.associateBy { p -> p.target.path }) }
    }

    /** What `adb shell wm density` does, for this activity only: an e2e test can't run adb. Gone once the activity is recreated. */
    @Suppress("DEPRECATION")
    private fun scaleToWidth(context: Context, widthDp: Int) {
        val activity = context as? android.app.Activity ?: return
        val metrics = activity.resources.displayMetrics
        val config = android.content.res.Configuration(activity.resources.configuration)
        val scale = widthDp.toFloat() / config.screenWidthDp
        config.densityDpi = (config.densityDpi / scale).toInt()
        config.screenWidthDp = widthDp
        config.screenHeightDp = (config.screenHeightDp * scale).toInt()
        config.smallestScreenWidthDp = (config.smallestScreenWidthDp * scale).toInt()
        activity.resources.updateConfiguration(config, metrics)
        activity.window.decorView.dispatchConfigurationChanged(config)
    }

    /** Handles `-e syncmd.qaFixture <scenario>` or `syncmd://qa-fixture/<scenario>` (debug manifest only). */
    fun handle(context: Context, intent: Intent?) {
        if (!BuildConfig.DEBUG || intent == null) return
        val data = intent.data?.takeIf { it.scheme == "syncmd" && it.host == "qa-fixture" }
        val scenario = intent.getStringExtra(EXTRA) ?: data?.lastPathSegment ?: return
        intent.removeExtra(EXTRA)
        if (data != null) intent.data = null
        when (scenario) {
            "whats-new" -> {
                fun param(extra: String, query: String) = intent.getStringExtra(extra) ?: data?.getQueryParameter(query)
                val from = param("syncmd.whatsNewFrom", "from")
                val appearance = param("syncmd.appearance", "appearance")
                val changelog = param("syncmd.changelogFixture", "changelog")
                listOf("syncmd.whatsNewFrom", "syncmd.appearance", "syncmd.changelogFixture").forEach(intent::removeExtra)
                val guide = context.getSharedPreferences("app_guide", Context.MODE_PRIVATE).edit()
                    .putBoolean("initialized", true).putBoolean("completed", true).putInt("page", 0)
                    .putInt("notes_seen", BuildConfig.VERSION_CODE - 1).remove("pending")
                if (from.isNullOrBlank()) guide.remove("notes_seen_version") else guide.putString("notes_seen_version", from)
                check(guide.commit())
                com.bontecou.syncmd.changelog.WhatsNewPreferences.setMedia(context,
                    com.bontecou.syncmd.changelog.WhatsNewMediaPreference.AUTHOR_DEFAULT)
                com.bontecou.syncmd.changelog.AppChangelog.useFixture(
                    if (changelog == "ios") com.bontecou.syncmd.changelog.AppChangelog.IOS_FIXTURE_DIR else null)
                when (appearance) {
                    "light" -> com.bontecou.syncmd.ui.theme.AppAppearance.overrideForSession(com.bontecou.syncmd.ui.theme.ThemeMode.LIGHT)
                    "dark" -> com.bontecou.syncmd.ui.theme.AppAppearance.overrideForSession(com.bontecou.syncmd.ui.theme.ThemeMode.DARK)
                    "system" -> com.bontecou.syncmd.ui.theme.AppAppearance.overrideForSession(null)
                }
                guideChanged.value += 1
            }
            "analytics" -> {
                fun param(extra: String, query: String) = intent.getStringExtra(extra) ?: data?.getQueryParameter(query)
                val region = com.bontecou.syncmd.milestones.RegionRule.fromWire(param("syncmd.analyticsRegion", "region"))
                val reset = param("syncmd.analyticsReset", "reset") in setOf("1", "true")
                val onboarding = param("syncmd.onboarding", "onboarding") in setOf("1", "true")
                listOf("syncmd.analyticsRegion", "syncmd.analyticsReset", "syncmd.onboarding").forEach(intent::removeExtra)
                com.bontecou.syncmd.milestones.Milestones.recorder?.qaOverride(region, reset)
                if (onboarding) {
                    check(context.getSharedPreferences("app_guide", Context.MODE_PRIVATE).edit()
                        .putBoolean("initialized", true).putBoolean("completed", false).putInt("page", 0).remove("pending").commit())
                    guideChanged.value += 1
                }
            }
            "remote-only-branch", "remote-only-branch-dirty" -> {
                // Issue #443: sample vault with a remote-only branch (dirty: plus an uncommitted edit).
                check(context.getSharedPreferences("app_guide", Context.MODE_PRIVATE).edit()
                    .putBoolean("initialized", true).putBoolean("completed", true).putInt("page", 0).remove("pending").commit())
                guideChanged.value += 1
                com.bontecou.syncmd.services.git.SampleQaFixtures.seedRemoteOnlyBranch(
                    File(context.filesDir, "sample-workspace"), File(context.cacheDir, "qa-fixture-peer"), scenario.endsWith("dirty"))
                openSample.value = true
            }
            "push-undo" -> {
                // Issue #458: sample vault one local commit (or `commits=N`) ahead of its on-device remote, so Push
                // publishes exactly that many commits.
                check(context.getSharedPreferences("app_guide", Context.MODE_PRIVATE).edit()
                    .putBoolean("initialized", true).putBoolean("completed", true).putInt("page", 0).remove("pending").commit())
                guideChanged.value += 1
                val workspace = File(context.filesDir, "sample-workspace")
                com.bontecou.syncmd.services.git.SampleQaFixtures.seedRemoteOnlyBranch(workspace, File(context.cacheDir, "qa-fixture-peer"), false)
                val vault = File(workspace, "sample-repository")
                // `commits=N` makes it N local commits (undo-me.md, undo-me-2.md, ...), so the snackbar offers View.
                val commits = (data?.getQueryParameter("commits")?.toIntOrNull() ?: 1).coerceIn(1, 10)
                for (n in 1..commits) {
                    com.bontecou.syncmd.services.git.SampleQaFixtures.commitLocalFile(vault, if (n == 1) "undo-me.md" else "undo-me-$n.md", "# Undo me $n\n")
                }
                openSample.value = true
            }
            "commit-message" -> {
                // Issue #459: sample vault with two changes, a new daily/2026-11-01.md and an edited README.md.
                // `merge=1` leaves .git/MERGE_HEAD, `layout=split` forces the split-screen board and
                // `pause=<ms>` shortens the auto-commit pause. Nothing persists the layout or the pause.
                check(context.getSharedPreferences("app_guide", Context.MODE_PRIVATE).edit()
                    .putBoolean("initialized", true).putBoolean("completed", true).putInt("page", 0).remove("pending").commit())
                guideChanged.value += 1
                val workspace = File(context.filesDir, "sample-workspace")
                com.bontecou.syncmd.services.git.SampleQaFixtures.seedRemoteOnlyBranch(workspace, File(context.cacheDir, "qa-fixture-peer"), false)
                val vault = File(workspace, "sample-repository")
                File(vault, "daily").mkdirs()
                File(vault, "daily/2026-11-01.md").writeText("# Nov 1\n\nWrote the daily note.\n")
                File(vault, "README.md").writeText("# QA sample\n\nEdited by the commit message fixture.\n")
                if (data?.getQueryParameter("merge") == "1") {
                    com.bontecou.syncmd.services.git.SampleQaFixtures.markMergeInProgress(vault)
                }
                layoutOverride.value = if (data?.getQueryParameter("layout") == "split") com.bontecou.syncmd.ui.util.AdaptiveLayout.Split else null
                com.bontecou.syncmd.ui.adaptive.AutoCommitPolicy.qaPauseMs = data?.getQueryParameter("pause")?.toLongOrNull()
                openSample.value = true
            }
            "network" -> {
                // Offline-queue QA (.argent/e2e/issue460-*.yaml): hold the app offline or release it.
                com.bontecou.syncmd.services.ConnectivityMonitor.qaForceOffline(data?.getQueryParameter("state") == "offline")
            }
            "kill-process" -> {
                // Simulates the system killing the app (the offline queue must survive it).
                android.os.Process.killProcess(android.os.Process.myPid())
            }
            "file-sort" -> {
                check(context.getSharedPreferences("app_guide", Context.MODE_PRIVATE).edit()
                    .putBoolean("initialized", true).putBoolean("completed", true).putInt("page", 0).remove("pending").commit())
                guideChanged.value += 1
                val workspace = File(context.filesDir, "sample-workspace")
                com.bontecou.syncmd.services.git.SampleQaFixtures.seedRemoteOnlyBranch(workspace, File(context.cacheDir, "qa-fixture-peer"), false)
                val vault = File(workspace, "sample-repository")
                File(vault, "zz-folder").mkdirs()
                File(vault, "alpha-old.md").writeText("# Alpha\n")
                File(vault, "zeta-new.md").writeText("# Zeta\n")
                fun stamp(file: File, year: Int) {
                    file.setLastModified(java.time.LocalDate.of(year, 6, 1).atStartOfDay(java.time.ZoneOffset.UTC).toInstant().toEpochMilli())
                }
                vault.listFiles()?.filter { it.isFile }?.forEach { stamp(it, 2019) }
                stamp(File(vault, "alpha-old.md"), 2020)
                stamp(File(vault, "zeta-new.md"), 2024)
                com.bontecou.syncmd.storage.FileBrowserPreferences.setSort(context, com.bontecou.syncmd.services.files.FileSort.DEFAULT)
                openSample.value = true
            }
            "folder-delete" -> {
                check(context.getSharedPreferences("app_guide", Context.MODE_PRIVATE).edit()
                    .putBoolean("initialized", true).putBoolean("completed", true).putInt("page", 0).remove("pending").commit())
                guideChanged.value += 1
                val workspace = File(context.filesDir, "sample-workspace")
                com.bontecou.syncmd.services.git.SampleQaFixtures.seedRemoteOnlyBranch(workspace, File(context.cacheDir, "qa-fixture-peer"), false)
                val vault = File(workspace, "sample-repository")
                File(vault, "archive/old").mkdirs()
                com.bontecou.syncmd.services.git.SampleQaFixtures.commitLocalFile(vault, "archive/committed.md", "# Committed\n")
                File(vault, "archive/old/draft.md").writeText("# Never committed\n")
                File(vault, "archive/.hidden").writeText("hidden\n")
                File(vault, "projects/app/.git").mkdirs()
                openSample.value = true
            }
            "sync-all" -> {
                check(context.getSharedPreferences("app_guide", Context.MODE_PRIVATE).edit()
                    .putBoolean("initialized", true).putBoolean("completed", true).putInt("page", 0).remove("pending").commit())
                guideChanged.value += 1
                check(context.getSharedPreferences(com.bontecou.syncmd.automation.SyncAllApprovalStore.PREFERENCES, Context.MODE_PRIVATE).edit().clear().commit())
                // An earlier run's summary reads the same as the next one's.
                context.getSystemService(android.app.NotificationManager::class.java).cancelAll()
                // Three repositories take seconds on a cold emulator: on the main thread that is an ANR.
                kotlin.concurrent.thread(name = "qa-sync-all-fixture") {
                    val vaults = listOf("sample-workspace" to "Changed notes", "qa-clean-workspace" to "Clean notes", "qa-conflicted-workspace" to "Conflicted notes")
                    val edit = context.getSharedPreferences("sync_md_prefs", Context.MODE_PRIVATE).edit().putInt("repository_count", vaults.size)
                    vaults.forEachIndexed { index, (folder, name) ->
                        val workspace = File(context.filesDir, folder)
                        com.bontecou.syncmd.services.git.SampleQaFixtures.seedRemoteOnlyBranch(workspace, File(context.cacheDir, "qa-fixture-peer"), dirty = index == 0)
                        val vault = File(workspace, "sample-repository").canonicalFile
                        if (index == 2) com.bontecou.syncmd.services.git.SampleQaFixtures.markConflicted(vault)
                        edit.putString("repo_${index}_name", name).putString("repo_${index}_path", vault.path).putString("repo_${index}_alias", "")
                            .putLong("repo_${index}_date", 17).remove("repo_${index}_remote").remove("repo_${index}_branch")
                    }
                    check(edit.commit())
                    openSample.value = true
                }
            }
            "lfs-prompt" -> {
                check(context.getSharedPreferences("app_guide", Context.MODE_PRIVATE).edit()
                    .putBoolean("initialized", true).putBoolean("completed", true).putInt("page", 0).remove("pending").commit())
                guideChanged.value += 1
                val workspace = File(context.filesDir, "sample-workspace")
                com.bontecou.syncmd.services.git.SampleQaFixtures.seedRemoteOnlyBranch(workspace, File(context.cacheDir, "qa-fixture-peer"), true)
                val vault = File(workspace, "sample-repository")
                File(vault, "papers").mkdirs()
                File(vault, "papers/field-guide.pdf").writeBytes("%PDF-1.4\n% QA fixture\n%%EOF\n".toByteArray())
                File(vault, "papers/Scan.Pdf").writeBytes("%PDF-1.4\n% QA scan\n%%EOF\n".toByteArray())
                // The job emulators have no fold, so the tabletop board is forced for this process.
                layoutOverride.value = if (data?.getQueryParameter("layout") == "tabletop") com.bontecou.syncmd.ui.util.AdaptiveLayout.Tabletop else null
                data?.getQueryParameter("width")?.toIntOrNull()?.let { scaleToWidth(context, it) }
                openSample.value = true
            }
            "commit-files" -> {
                check(context.getSharedPreferences("app_guide", Context.MODE_PRIVATE).edit()
                    .putBoolean("initialized", true).putBoolean("completed", true).putInt("page", 0).remove("pending").commit())
                guideChanged.value += 1
                val workspace = File(context.filesDir, "sample-workspace")
                com.bontecou.syncmd.services.git.SampleQaFixtures.seedRemoteOnlyBranch(workspace, File(context.cacheDir, "qa-fixture-peer"), false)
                com.bontecou.syncmd.services.git.SampleQaFixtures.commitFileChanges(File(workspace, "sample-repository"))
                openSample.value = true
            }
            "demo-home" -> {
                // Issue #461: Home with the on-device sample as the only vault (second=1 adds a real
                // second vault, an app-owned local repository, to the catalog first). The sample opens
                // so the catalog reloads; the test goes back to Home.
                val second = data?.getQueryParameter("second") in setOf("1", "true")
                check(context.getSharedPreferences("app_guide", Context.MODE_PRIVATE).edit()
                    .putBoolean("initialized", true).putBoolean("completed", true).putInt("page", 0).remove("pending").commit())
                guideChanged.value += 1
                val prefs = context.getSharedPreferences("sync_md_prefs", Context.MODE_PRIVATE)
                if (second) {
                    val other = com.bontecou.syncmd.services.git.SampleRepository.openOrCreate(File(context.filesDir, "qa-second-workspace")).canonicalPath
                    val count = prefs.getInt("repository_count", 0)
                    val known = (0 until count).any { prefs.getString("repo_${it}_path", null) == other }
                    if (!known) check(prefs.edit().putInt("repository_count", count + 1)
                        .putString("repo_${count}_name", "Second vault").putString("repo_${count}_path", other)
                        .putString("repo_${count}_alias", "").putLong("repo_${count}_date", System.currentTimeMillis()).commit())
                } else {
                    check(prefs.edit().putInt("repository_count", 0).commit())
                }
                when (data?.getQueryParameter("rules")) {
                    "0" -> resetBackgroundSync(context)
                    "1" -> if (second) seedBackgroundRules(context)
                }
                if (data?.getQueryParameter("crash") == "1") {
                    com.bontecou.syncmd.background.BackgroundSyncStore(context).guard.begin(File(context.filesDir, "sample-workspace/sample-repository").canonicalPath)
                    android.os.Handler(android.os.Looper.getMainLooper()).post { throw IllegalStateException(scenario) }
                    return
                }
                openSample.value = true
            }
            "stale-worktree" -> {
                com.bontecou.syncmd.services.git.SampleQaFixtures.seedStaleWorktree(
                    File(context.filesDir, "sample-workspace"), File(context.cacheDir, "qa-fixture-peer"))
                openSample.value = true
            }
        }
    }
}
