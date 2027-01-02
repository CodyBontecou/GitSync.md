package com.bontecou.syncmd.ui

import com.bontecou.syncmd.ui.util.displayIdentity
import com.bontecou.syncmd.ui.util.asString

import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.stringResource
import com.bontecou.syncmd.onboarding.GuideTarget
import com.bontecou.syncmd.R
import androidx.compose.ui.Modifier
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.ui.Alignment
import androidx.compose.ui.unit.dp
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.hilt.navigation.compose.hiltViewModel
import androidx.lifecycle.Lifecycle
import com.bontecou.syncmd.ui.util.awaitResumedNavigationEntry
import com.bontecou.syncmd.ui.util.onResumedSource
import androidx.compose.foundation.layout.Row
import androidx.navigation.NavController
import androidx.navigation.NavType
import androidx.navigation.compose.NavHost
import androidx.navigation.compose.currentBackStackEntryAsState
import androidx.navigation.compose.composable
import androidx.navigation.compose.rememberNavController
import androidx.navigation.navArgument
import com.bontecou.syncmd.storage.CloneStorage
import com.bontecou.syncmd.ui.screens.CloneScreen
import com.bontecou.syncmd.ui.screens.FilesScreen
import com.bontecou.syncmd.ui.screens.FileEditorScreen
import com.bontecou.syncmd.ui.screens.DiffScreen
import com.bontecou.syncmd.ui.screens.GitScreen
import com.bontecou.syncmd.ui.screens.LoginScreen
import com.bontecou.syncmd.ui.screens.RepoPickerScreen
import com.bontecou.syncmd.ui.screens.ReposScreen
import com.bontecou.syncmd.ui.screens.SettingsScreen
import com.bontecou.syncmd.ui.screens.VaultScreen
import com.bontecou.syncmd.ui.theme.LocalBrutalColors
import com.bontecou.syncmd.ui.viewmodels.GitHubViewModel
import com.bontecou.syncmd.ui.viewmodels.SettingsViewModel

/**
 * Defer transition-time taps until their source resumes. Leaving that source cancels pending taps.
 */
fun NavController.navigateSafe(route: String, builder: (androidx.navigation.NavOptionsBuilder.() -> Unit)? = null) {
    onResumedSource {
        if (builder != null) navigate(route, builder) else navigate(route)
    }
}

fun NavController.popBackStackSafe(): Boolean {
    // True means a Back request was accepted; a later source change may cancel it.
    if (previousBackStackEntry == null) return false
    return onResumedSource { popBackStack() }
}

/** Completing publication removes its route; a delayed storage callback cannot redirect a later screen. */
fun NavController.openPublishedRepository(settings: SettingsViewModel, path: String) {
    val source = currentBackStackEntry
    settings.setRepositoryPath(path) {
        if (currentBackStackEntry === source && source?.destination?.route == Routes.PUBLISH) {
            navigateSafe(Routes.VAULT) { popUpTo(Routes.PUBLISH) { inclusive = true } }
        }
    }
}

// ─── Routes ──────────────────────────────────────────────────────────────────
object Routes {
    const val REPOS        = "repos"
    const val VAULT        = "vault"
    const val GIT          = "git"
    const val SETTINGS     = "settings"
    const val LOGIN        = "login"
    const val ACCOUNTS = "accounts"
    const val STORAGE = "storage"
    const val SSH_TRUST = "ssh-trust"
    const val LFS_ENDPOINTS = "lfs-endpoints"
    const val DIAGNOSTICS = "diagnostics"
    const val TOUR = "app-tour"
    const val NOTES = "release-notes"
    const val MOVE = "move-repository"
    const val ACCOUNT_LOGIN = "account-login"
    const val REPO_PICKER  = "repo_picker"
    /** clone/{repoFullName} — repoFullName is URI-encoded (e.g. "owner%2Frepo") */
    const val CLONE        = "clone"
    /** diff/{filePath} — filePath is URI-encoded */
    const val DIFF         = "diff"
    const val REMOTE_CLONE = "remote-clone"
    const val HISTORY_CLONE = "history-clone"
    const val REBASE = "rebase"
    const val REMOTE_MERGE = "remote-merge"
    const val LFS = "lfs"
    const val CONNECTION = "connection"
    const val AUTHOR = "author"
    const val UPSTREAM = "upstream"
    const val FILES        = "files"
    const val EDITOR       = "editor"
    const val LOCAL        = "local-repositories"
    const val PUBLISH = "publish-folder"
    const val PULL_ALL = "pull-all"
    const val REPOSITORY_ACTIONS = "repository-actions"
    const val CALLBACK = "callback"
    const val SYNC_ALL = "sync-all"
    const val OBSIDIAN = "obsidian"
    const val PUSH_SYNC = "push-sync"
    const val BACKGROUND_SYNC = "background-sync"
    const val HISTORY = "history"
    /** Board routes other screens link to: largeFiles/{repo} (URI-encoded vault path), lfsEndpoints, sshHosts. */
    const val LARGE_FILES = "largeFiles"
    const val LFS_ENDPOINTS_M3 = "lfsEndpoints"
    const val SSH_HOSTS = "sshHosts"
    /** Vault settings for one vault: `vaultSettings/{repo}` (repo = Uri-encoded working-copy path). */
    const val VAULT_SETTINGS = "vaultSettings"
    /** Board 12 · Add a vault (full screen). */
    const val ADD_VAULT = "addVault"
    const val AUTHOR_DEFAULT = "author-default"
    const val HELP = "help-about"
    const val UPGRADE = "upgrade"
    /** Stop tracking lives on the Git area's Manage vault screen: git-manage/{path}. */
    const val STOP_TRACKING = GitRoutes.MANAGE
}

/** "owner/name" for a vault's top-bar subtitle. */
private fun List<com.bontecou.syncmd.ui.viewmodels.SavedRepository>.subtitleFor(path: String): String? =
    firstOrNull { it.path == path }?.displayIdentity()?.let { identity -> identity.owner?.let { "$it/${identity.name}" } ?: identity.name }

/**
 * Root navigation shell.
 *
 * Mirrors iOS NavigationStack structure:
 *   repos  →  vault  →  git (sheet equivalent)
 *                    →  settings
 *   repos  →  login  →  repo_picker  →  clone
 *
 * GitSync.md is free to download. No in-app purchase SDK or repository-limit
 * gate is enforced in this file.
 */
@Composable
fun AppShell(settingsViewModel: SettingsViewModel) {
    com.bontecou.syncmd.ui.components.RepositoryTrustGates()
    val navController   = rememberNavController()
    val githubViewModel : GitHubViewModel = hiltViewModel()
    val context         = LocalContext.current

    val selectedRepository by settingsViewModel.selectedRepository.collectAsState()
    val appSettings        by settingsViewModel.appSettings.collectAsState()
    val isLoggedIn         by githubViewModel.isLoggedIn.collectAsState()
    val bc                 = LocalBrutalColors.current
    val repositoryError by settingsViewModel.errorMessage.collectAsState()
    val sessionError by githubViewModel.authManager.sessionError.collectAsState()
    val navigationEntry by navController.currentBackStackEntryAsState()
    val guide: com.bontecou.syncmd.ui.viewmodels.AppGuideViewModel = hiltViewModel()
    val pullAll: com.bontecou.syncmd.ui.viewmodels.PullAllViewModel = hiltViewModel()
    val pullAllRequest by com.bontecou.syncmd.automation.PullAllRequests.pending.collectAsState()
    val repositoryActions: com.bontecou.syncmd.ui.viewmodels.RepositoryActionsViewModel = hiltViewModel()
    val repositoryActionState by repositoryActions.state.collectAsState()
    val shortcutRequest by com.bontecou.syncmd.automation.RepositoryShortcutRequests.pending.collectAsState()
    val callbacks: com.bontecou.syncmd.ui.viewmodels.RepositoryCallbackViewModel = hiltViewModel()
    val syncAll: com.bontecou.syncmd.ui.viewmodels.SyncAllViewModel = hiltViewModel()
    val callbackIncoming by com.bontecou.syncmd.automation.RepositoryCallbackRequests.pending.collectAsState()
    val obsidian: com.bontecou.syncmd.ui.viewmodels.ObsidianViewModel = hiltViewModel()
    val obsidianState by obsidian.state.collectAsState()
    val obsidianIncoming by com.bontecou.syncmd.obsidian.ObsidianRequests.pending.collectAsState()
    val pushSync: com.bontecou.syncmd.ui.viewmodels.PushSyncViewModel = hiltViewModel()
    val pushSyncState by pushSync.state.collectAsState()
    val backgroundSync: com.bontecou.syncmd.ui.viewmodels.BackgroundSyncViewModel = hiltViewModel()
    val pushLinkCallback by com.bontecou.syncmd.push.PushLinkCallbacks.pending.collectAsState()
    val pushTap by com.bontecou.syncmd.push.PushSyncRequests.pending.collectAsState()
    val registeredRepositories by settingsViewModel.allRepositories.collectAsState()
    val guideState by guide.state.collectAsState()
    // DEBUG QA fixtures (debug/QaFixtures `whats-new`) rewrite the guide preferences; reload them.
    val guideFixture by com.bontecou.syncmd.debug.QaFixtures.guideChanged.collectAsState()
    LaunchedEffect(guideFixture) { if (guideFixture > 0) guide.reloadFixture() }
    if (!guideState.ready) {
        // Tide loading gate: paper ground with the quiet three-dot pulse instead of a bar.
        Box(Modifier.fillMaxSize().background(com.bontecou.syncmd.ui.theme.Tide.colors.paper), contentAlignment = Alignment.Center) {
            com.bontecou.syncmd.ui.theme.TidePulse(color = com.bontecou.syncmd.ui.theme.Tide.colors.inkFaint)
        }
        return
    }
    if (!guideState.progress.completed) {
        // Anonymous setup counts: the welcome step, then the way in that was chosen.
        LaunchedEffect(Unit) { com.bontecou.syncmd.milestones.Milestones.step(listOf(com.bontecou.syncmd.milestones.MilestoneLabels.WELCOME)) }
        com.bontecou.syncmd.ui.screens.OnboardingScreen(guideState.busy, guideState.error, onFinish = { target ->
            com.bontecou.syncmd.milestones.Milestones.onboardingSignIn = target == GuideTarget.LOGIN
            com.bontecou.syncmd.milestones.Milestones.step(com.bontecou.syncmd.milestones.MilestoneLabels.onboardingChoice(target))
            guide.complete(target)
        })
        return
    }
    // The first-run sign-in counts only until the person leaves the sign-in screen it opened.
    val currentRoute = navigationEntry?.destination?.route
    LaunchedEffect(currentRoute, guideState.progress.pending) {
        if (currentRoute != null && currentRoute != Routes.LOGIN && guideState.progress.pending == null)
            com.bontecou.syncmd.milestones.Milestones.onboardingSignIn = false
    }
    LaunchedEffect(guideState.progress.pending) {
        val target = guideState.progress.pending ?: return@LaunchedEffect
        navController.awaitResumedNavigationEntry()
        if (guide.state.value.progress.pending != target) return@LaunchedEffect
        when (target) {
            GuideTarget.HOME -> Unit
            GuideTarget.LOGIN -> navController.navigateSafe(Routes.LOGIN)
            GuideTarget.URL -> navController.navigateSafe(Routes.REMOTE_CLONE)
            GuideTarget.STORAGE -> navController.navigateSafe(Routes.STORAGE)
            GuideTarget.SAMPLE -> settingsViewModel.openSampleRepository { navController.navigateSafe(Routes.VAULT) }
        }
        guide.consumeTarget()
    }

    LaunchedEffect(Unit) {
        // DEBUG Argent QA fixture: open the rebuilt sample vault (see debug/QaFixtures). Collected
        // in one coroutine so clearing the request cannot cancel the open in progress.
        com.bontecou.syncmd.debug.QaFixtures.openSample.collect { requested ->
            if (!requested) return@collect
            com.bontecou.syncmd.debug.QaFixtures.openSample.value = false
            navController.awaitResumedNavigationEntry()
            settingsViewModel.openSampleRepository { navController.navigateSafe(Routes.VAULT) }
        }
    }

    LaunchedEffect(pullAllRequest) {
        val request = pullAllRequest ?: return@LaunchedEffect
        navController.awaitResumedNavigationEntry()
        if (!com.bontecou.syncmd.automation.PullAllRequests.consume(request)) return@LaunchedEffect
        if (navController.currentDestination?.route != Routes.PULL_ALL) navController.navigateSafe(Routes.PULL_ALL)
        pullAll.refreshBackground()
    }
    LaunchedEffect(shortcutRequest, repositoryActionState.ready) {
        val request = shortcutRequest ?: return@LaunchedEffect
        if (!repositoryActionState.ready) return@LaunchedEffect
        navController.awaitResumedNavigationEntry()
        if (!com.bontecou.syncmd.automation.RepositoryShortcutRequests.consume(request)) return@LaunchedEffect
        if (navController.currentDestination?.route != Routes.REPOSITORY_ACTIONS) navController.navigateSafe(Routes.REPOSITORY_ACTIONS)
        repositoryActions.runShortcut(request.id)
    }

    // Keep widgets and per-vault launcher shortcuts in step with the vault list.
    LaunchedEffect(registeredRepositories) { com.bontecou.syncmd.automation.VaultWidgets.refresh(context) }
    // Launcher shortcuts, widget rows and "See changes" open a vault (or Add a vault) in the app.
    val vaultShortcut by com.bontecou.syncmd.automation.VaultShortcutRequests.pending.collectAsState()
    LaunchedEffect(vaultShortcut) {
        val request = vaultShortcut ?: return@LaunchedEffect
        navController.awaitResumedNavigationEntry()
        if (!com.bontecou.syncmd.automation.VaultShortcutRequests.consume(request)) return@LaunchedEffect
        val path = request.path
        when (request.action) {
            com.bontecou.syncmd.automation.VaultShortcutActivity.ADD ->
                if (isLoggedIn) { githubViewModel.loadUserAndRepos(); navController.navigateSafe(Routes.REPO_PICKER) } else navController.navigateSafe(Routes.LOGIN)
            com.bontecou.syncmd.automation.VaultShortcutActivity.SYNC_ALL, com.bontecou.syncmd.automation.VaultShortcutActivity.SYNC_ALL_REVIEW -> {
                syncAll.open()
                if (navController.currentDestination?.route != Routes.SYNC_ALL) navController.navigateSafe(Routes.SYNC_ALL)
            }
            com.bontecou.syncmd.automation.VaultShortcutActivity.HOME -> navController.popBackStack(Routes.REPOS, inclusive = false)
            else -> if (path != null) settingsViewModel.setRepositoryPath(path) {
                if (request.action == com.bontecou.syncmd.automation.VaultShortcutActivity.COMMIT)
                    com.bontecou.syncmd.automation.VaultShortcutRequests.requestCommit(path)
                navController.navigateSafe(Routes.VAULT)
                if (request.action == com.bontecou.syncmd.automation.VaultShortcutActivity.CHANGES)
                    navController.navigateSafe(Routes.HISTORY) { popUpTo(Routes.VAULT); launchSingleTop = true }
            }
        }
    }

    LaunchedEffect(callbackIncoming) {
        val incoming = callbackIncoming ?: return@LaunchedEffect
        navController.awaitResumedNavigationEntry()
        if (!com.bontecou.syncmd.automation.RepositoryCallbackRequests.consume(incoming)) return@LaunchedEffect
        if (incoming.request?.allVaults == true) {
            syncAll.accept(incoming)
            if (navController.currentDestination?.route != Routes.SYNC_ALL) navController.navigateSafe(Routes.SYNC_ALL)
            return@LaunchedEffect
        }
        callbacks.accept(incoming)
        if (navController.currentDestination?.route != Routes.CALLBACK) navController.navigateSafe(Routes.CALLBACK)
    }

    LaunchedEffect(obsidianIncoming, obsidianState.ready) {
        val incoming = obsidianIncoming ?: return@LaunchedEffect
        if (!obsidianState.ready) return@LaunchedEffect
        navController.awaitResumedNavigationEntry()
        if (!com.bontecou.syncmd.obsidian.ObsidianRequests.consume(incoming)) return@LaunchedEffect
        obsidian.offer(incoming)
        if (navController.currentDestination?.route != Routes.OBSIDIAN) navController.navigateSafe(Routes.OBSIDIAN)
    }

    obsidianState.pending?.let { pending ->
        val preview = obsidianState.preview
        com.bontecou.syncmd.ui.theme.M3Dialog(onDismissRequest = { obsidian.cancel() },
            title = stringResource(R.string.obsidian_confirm_title),
            text = if (preview == null) stringResource(R.string.obsidian_confirm_unknown)
                else stringResource(R.string.obsidian_confirm_body, preview.vault, preview.repository, preview.account),
            modifier = Modifier.testTag("obsidian-confirm-dialog"),
            // The dialog is its own window, so the debug-only response label has to be inside it too.
            content = if (com.bontecou.syncmd.BuildConfig.DEBUG) ({ com.bontecou.syncmd.debug.ObsidianQaFixture.Status(obsidianState) }) else null) {
            com.bontecou.syncmd.ui.theme.M3DialogAction(stringResource(R.string.obsidian_confirm_cancel), { obsidian.cancel() }, Modifier.testTag("obsidian-confirm-cancel"))
            com.bontecou.syncmd.ui.theme.M3DialogAction(stringResource(R.string.obsidian_confirm_connect), { obsidian.approve() },
                Modifier.testTag("obsidian-confirm-approve"), filled = true, enabled = preview != null)
        }
    }

    com.bontecou.syncmd.ui.screens.AutomaticSyncPausedNotice(backgroundSync)

    LaunchedEffect(registeredRepositories, pushSyncState.enabled) {
        if (pushSyncState.enabled) com.bontecou.syncmd.push.PushSyncJobs.maintain(context)
        kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) { com.bontecou.syncmd.background.BackgroundSyncJobs.schedule(context) }
    }
    LaunchedEffect(pushLinkCallback, pushTap, pushSyncState.ready, pushSyncState.busy) {
        if (!pushSyncState.ready || pushSyncState.busy) return@LaunchedEffect
        val callback = pushLinkCallback; val tap = pushTap
        if (callback == null && tap == null) return@LaunchedEffect
        navController.awaitResumedNavigationEntry()
        if (!pushSync.state.value.ready || pushSync.state.value.busy) return@LaunchedEffect
        if (callback != null && com.bontecou.syncmd.push.PushLinkCallbacks.consume(callback)) pushSync.acceptCallback(callback)
        else if (tap != null && com.bontecou.syncmd.push.PushSyncRequests.consume(tap)) pushSync.pull(tap)
        if (navController.currentDestination?.route != Routes.PUSH_SYNC) navController.navigateSafe(Routes.PUSH_SYNC)
    }

    // After OAuth callback, keep the user on Login so they can choose
    // download location before continuing.
    LaunchedEffect(isLoggedIn) {
        if (isLoggedIn) {
            val current = navController.currentBackStackEntry?.destination?.route
            if (current == Routes.LOGIN) {
                githubViewModel.onOAuthSuccess()
            }
        }
    }

    val adaptive = com.bontecou.syncmd.ui.util.rememberAdaptiveInfo()
    val selectedIdentity = registeredRepositories.firstOrNull { it.path == selectedRepository }?.displayIdentity()
    // Changes · Files · History · Git are siblings under the vault: switching keeps one vault entry below them.
    val openTab: (com.bontecou.syncmd.ui.components.VaultTab) -> Unit = { tab ->
        when (tab) {
            com.bontecou.syncmd.ui.components.VaultTab.CHANGES -> navController.onResumedSource {
                if (!navController.popBackStack(Routes.VAULT, inclusive = false)) navController.navigate(Routes.VAULT)
            }
            com.bontecou.syncmd.ui.components.VaultTab.FILES -> navController.navigateSafe(Routes.FILES) { popUpTo(Routes.VAULT); launchSingleTop = true }
            com.bontecou.syncmd.ui.components.VaultTab.HISTORY -> navController.navigateSafe(Routes.HISTORY) { popUpTo(Routes.VAULT); launchSingleTop = true }
            com.bontecou.syncmd.ui.components.VaultTab.GIT -> navController.navigateSafe(Routes.GIT) { popUpTo(Routes.VAULT); launchSingleTop = true }
        }
    }
    val openPullAll: () -> Unit = { navController.navigateSafe(Routes.PULL_ALL); pullAll.open() }
    val openSettings: () -> Unit = { navController.navigateSafe(Routes.SETTINGS) }
    // "Resume publishing" on Add a vault opens this saved publication in Publish a folder.
    var publishResume by rememberSaveable { mutableStateOf<String?>(null) }
    // Tablet / foldable rail: Sync all with every vault's push count, and the signed-in avatar at the foot.
    val githubUser by githubViewModel.user.collectAsState()
    val avatarInitials = githubUser?.login?.filter { it.isLetterOrDigit() }?.take(2)?.uppercase()?.takeIf { isLoggedIn && it.isNotEmpty() }
    val railChrome: @Composable () -> com.bontecou.syncmd.ui.components.RailChrome = {
        com.bontecou.syncmd.ui.adaptive.rememberRailChrome(registeredRepositories, avatarInitials, openSettings)
    }
    val railFrame: @Composable (com.bontecou.syncmd.ui.components.VaultTab?, @Composable () -> Unit) -> Unit = { tab, content ->
        com.bontecou.syncmd.ui.components.VaultRailFrame(adaptive, tab, openTab, railChrome, content)
    }

    val openLargeFiles = remember(navController) { { path: String -> navController.navigateSafe("${Routes.LFS}/${Uri.encode(path)}") } }
    androidx.compose.runtime.CompositionLocalProvider(com.bontecou.syncmd.ui.components.LocalOpenLargeFiles provides openLargeFiles) { Box(
        modifier = Modifier
            .fillMaxSize()
            .background(bc.bg)
    ) {
        val gitVaultName = rememberVaultName(settingsViewModel)
        NavHost(
            navController    = navController,
            startDestination = Routes.REPOS,
            modifier         = Modifier.fillMaxSize(),
        ) {
            // ── Repo list (home) ──────────────────────────────────────────
            composable(Routes.REPOS) {
              // Folded: the cover display gets its own Home (board FoldCover); sign-in problems and an empty list keep the phone Home.
              if (adaptive.layout == com.bontecou.syncmd.ui.util.AdaptiveLayout.Cover && registeredRepositories.isNotEmpty() && sessionError == null) {
                com.bontecou.syncmd.ui.adaptive.CoverHome(
                    repositories = registeredRepositories,
                    avatarInitials = avatarInitials,
                    onOpenVault = { path -> settingsViewModel.setRepositoryPath(path) { navController.navigateSafe(Routes.VAULT) } },
                    onAddVault = { navController.navigateSafe(Routes.ADD_VAULT) },
                    onAccount = { navController.navigateSafe(Routes.SETTINGS) },
                )
              } else
                ReposScreen(
                    settingsViewModel   = settingsViewModel,
                    githubViewModel     = githubViewModel,
                    onRepoRemoved       = { settingsViewModel.removeRepository(it) },
                    onRepoSelected      = { repoPath ->
                        val resolvedPath = if (repoPath.startsWith("github://")) {
                            val relPath = repoPath.removePrefix("github://")
                            CloneStorage.defaultCloneBaseDir(context) + "/" + relPath
                        } else {
                            repoPath
                        }
                        settingsViewModel.setRepositoryPath(resolvedPath) { navController.navigateSafe(Routes.VAULT) }
                    },
                    onOpenAddVault = { navController.navigateSafe(Routes.ADD_VAULT) },
                    onAddRepo = {
                        if (isLoggedIn) {
                            githubViewModel.loadUserAndRepos()
                            navController.navigateSafe(Routes.REPO_PICKER)
                        } else {
                            navController.navigateSafe(Routes.LOGIN)
                        }
                    },
                    onNavigateToSettings = {
                        navController.navigateSafe(Routes.SETTINGS)
                    },
                    onManageRepositories = { navController.navigateSafe(Routes.LOCAL) },
                    onCloneFromUrl = { navController.navigateSafe(Routes.REMOTE_CLONE) },
                    onPublishFolder = { navController.navigateSafe(Routes.PUBLISH) },
                    onPullAll = { navController.navigateSafe(Routes.PULL_ALL); pullAll.open() },
                    onRepositoryActions = { navController.navigateSafe(Routes.REPOSITORY_ACTIONS) },
                    signInIssue = sessionError?.asString(),
                    onSignIn = { githubViewModel.authManager.clearSessionError(); navController.navigateSafe(Routes.LOGIN) },
                    onDismissSignInIssue = githubViewModel.authManager::clearSessionError,
                    onRenewSignIn = { navController.navigateSafe(Routes.ACCOUNT_LOGIN) },
                )
            }

            composable(Routes.ADD_VAULT) {
                com.bontecou.syncmd.ui.screens.AddVaultScreen(settingsViewModel, githubViewModel,
                    onClose = { navController.popBackStackSafe() },
                    onOpen = { target ->
                        when (target) {
                            com.bontecou.syncmd.ui.screens.AddVaultTarget.GitHub ->
                                if (isLoggedIn) { githubViewModel.loadUserAndRepos(); navController.navigateSafe(Routes.REPO_PICKER) } else navController.navigateSafe(Routes.LOGIN)
                            com.bontecou.syncmd.ui.screens.AddVaultTarget.LocalClones, com.bontecou.syncmd.ui.screens.AddVaultTarget.ScannedFolder ->
                                navController.navigateSafe(Routes.LOCAL)
                            com.bontecou.syncmd.ui.screens.AddVaultTarget.Publish -> { publishResume = null; navController.navigateSafe(Routes.PUBLISH) }
                            is com.bontecou.syncmd.ui.screens.AddVaultTarget.Resume -> { publishResume = target.id; navController.navigateSafe(Routes.PUBLISH) }
                            is com.bontecou.syncmd.ui.screens.AddVaultTarget.GitHubRepo -> navController.navigateSafe("${Routes.CLONE}/${Uri.encode(target.fullName)}")
                            is com.bontecou.syncmd.ui.screens.AddVaultTarget.Remote -> navController.navigateSafe("${Routes.REMOTE_CLONE}?url=${Uri.encode(target.url)}")
                        }
                    })
            }
            composable(Routes.PUBLISH) {
                com.bontecou.syncmd.ui.screens.FolderPublicationScreen(
                    resume = publishResume,
                    onBack = { navController.popBackStackSafe() },
                    onManageAccounts = { navController.navigateSafe(Routes.ACCOUNTS) },
                    register = { settingsViewModel.registerPublication(it, "github:${it.account.id}") },
                    onReady = { path -> navController.openPublishedRepository(settingsViewModel, path) })
            }
            composable(Routes.PULL_ALL) {
                com.bontecou.syncmd.ui.screens.PullAllScreen(pullAll, onBack = { navController.popBackStackSafe() })
            }
            composable(Routes.REPOSITORY_ACTIONS) {
                com.bontecou.syncmd.ui.screens.RepositoryActionsScreen(repositoryActions, onBack = { navController.popBackStackSafe() }, onPullAll = openPullAll,
                    onSyncAll = { syncAll.open(); navController.navigateSafe(Routes.SYNC_ALL) })
            }
            composable(Routes.SYNC_ALL) {
                com.bontecou.syncmd.ui.screens.SyncAllScreen(syncAll, onBack = { navController.popBackStackSafe() }, onOpenVault = { path ->
                    settingsViewModel.setRepositoryPath(path) { navController.navigateSafe(Routes.VAULT) }
                })
            }
            composable(Routes.CALLBACK) {
                com.bontecou.syncmd.ui.screens.RepositoryCallbackScreen(callbacks, onBack = { navController.popBackStackSafe() })
            }
            composable(Routes.OBSIDIAN) {
                com.bontecou.syncmd.ui.screens.ObsidianScreen(obsidian, onBack = { navController.popBackStackSafe() },
                    onAddVault = { navController.navigateSafe(Routes.REPOS) { popUpTo(Routes.REPOS) { inclusive = false } } })
            }
            composable(Routes.PUSH_SYNC) {
                com.bontecou.syncmd.ui.screens.PushSyncScreen(pushSync, onBack = { navController.popBackStackSafe() }, onOpenRepository = { path ->
                    val source = navController.currentBackStackEntry
                    settingsViewModel.setRepositoryPath(path) {
                        if (navController.currentBackStackEntry === source && source?.destination?.route == Routes.PUSH_SYNC) navController.navigateSafe(Routes.VAULT)
                    }
                })
            }
            composable(Routes.BACKGROUND_SYNC) {
                com.bontecou.syncmd.ui.screens.BackgroundSyncScreen(backgroundSync, onBack = { navController.popBackStackSafe() },
                    pushSyncOn = pushSyncState.enabled, onPushSync = { navController.navigateSafe(Routes.PUSH_SYNC) }, onOpenRepository = { path ->
                    val source = navController.currentBackStackEntry
                    settingsViewModel.setRepositoryPath(path) {
                        if (navController.currentBackStackEntry === source && source?.destination?.route == Routes.BACKGROUND_SYNC) navController.navigateSafe(Routes.VAULT)
                    }
                })
            }
            composable("${Routes.REMOTE_CLONE}?url={url}", arguments = listOf(navArgument("url") { type = NavType.StringType; defaultValue = "" })) { entry ->
                com.bontecou.syncmd.ui.screens.RemoteCloneScreen(settingsViewModel,
                    initialUrl = entry.arguments?.getString("url")?.takeIf { it.isNotEmpty() },
                    onBack = { navController.popBackStackSafe() },
                    onSuccess = { navController.navigateSafe(Routes.REPOS) { popUpTo(Routes.REPOS) { inclusive = false } } },
                    onReviewLfs = { path -> navController.navigateSafe("${Routes.LFS}/${Uri.encode(path)}") { popUpTo(Routes.REPOS) { inclusive = false } } })
            }
            composable("${Routes.HISTORY_CLONE}/{path}", arguments = listOf(navArgument("path") { type = NavType.StringType })) { entry ->
                val history by settingsViewModel.repositoryHistory.collectAsState()
                val previous = com.bontecou.syncmd.ui.util.reviewedHistoryClone(entry.savedStateHandle, entry.arguments?.getString("path").orEmpty(), history)
                if (previous != null) com.bontecou.syncmd.ui.screens.RemoteCloneScreen(settingsViewModel,
                    onBack = { navController.popBackStackSafe() },
                    onSuccess = { navController.navigateSafe(Routes.REPOS) { popUpTo(Routes.REPOS) { inclusive = false } } }, historyEntry = previous, onReviewLfs = { path -> navController.navigateSafe("${Routes.LFS}/${Uri.encode(path)}") { popUpTo(Routes.REPOS) { inclusive = false } } })
                else Column(Modifier.fillMaxSize().background(com.bontecou.syncmd.ui.theme.Tide.colors.paper)) {
                    com.bontecou.syncmd.ui.components.WrappingTopBar(
                        title = androidx.compose.ui.res.stringResource(com.bontecou.syncmd.R.string.ui_this_history_entry_is_unavailable_c2c9f4e0),
                        backLabel = androidx.compose.ui.res.stringResource(com.bontecou.syncmd.R.string.publication_back),
                        onBack = { navController.popBackStackSafe() })
                }
            }

            composable("${Routes.CONNECTION}/{path}", arguments = listOf(navArgument("path") { type = NavType.StringType })) { entry ->
                com.bontecou.syncmd.ui.screens.ConnectionScreen(entry.arguments?.getString("path").orEmpty(), settingsViewModel,
                    onBack = { navController.popBackStackSafe() },
                    onManageAccounts = { navController.navigateSafe(Routes.ACCOUNTS) },
                    onEditAuthor = { navController.navigateSafe("${Routes.AUTHOR}/${Uri.encode(entry.arguments?.getString("path").orEmpty())}") },
                    onEditUpstream = { navController.navigateSafe("${Routes.UPSTREAM}/${Uri.encode(entry.arguments?.getString("path").orEmpty())}") })
            }

            composable("${Routes.UPSTREAM}/{path}", arguments = listOf(navArgument("path") { type = NavType.StringType })) { entry ->
                com.bontecou.syncmd.ui.screens.UpstreamScreen(entry.arguments?.getString("path").orEmpty(),onBack = { navController.popBackStackSafe() })
            }

            composable("${Routes.AUTHOR}/{path}", arguments = listOf(navArgument("path") { type = NavType.StringType })) { entry ->
                val authorPath = entry.arguments?.getString("path").orEmpty()
                com.bontecou.syncmd.ui.screens.AuthorScreen(authorPath, onBack = { navController.popBackStackSafe() },
                    subtitle = registeredRepositories.subtitleFor(authorPath))
            }
            composable(Routes.AUTHOR_DEFAULT) {
                com.bontecou.syncmd.ui.screens.AuthorScreen("", onBack = { navController.popBackStackSafe() }, global = true)
            }
            composable(Routes.HELP) {
                com.bontecou.syncmd.ui.screens.AboutHelpScreen(onBack = { navController.popBackStackSafe() }, onNotesSeen = guide::notesSeen,
                    starts = com.bontecou.syncmd.ui.screens.AboutHelpStarts(
                        signIn = { navController.navigateSafe(Routes.LOGIN) },
                        cloneUrl = { navController.navigateSafe(Routes.REMOTE_CLONE) },
                        sample = { settingsViewModel.openSampleRepository { navController.navigateSafe(Routes.VAULT) } },
                        storage = { navController.navigateSafe(Routes.STORAGE) }))
            }
            composable(Routes.UPGRADE) {
                com.bontecou.syncmd.ui.screens.UpgradeScreen(backgroundSync, pushSync, onClose = { navController.popBackStackSafe() },
                    onTurnedOn = { navController.navigateSafe(Routes.BACKGROUND_SYNC) { popUpTo(Routes.UPGRADE) { inclusive = true } } },
                    // The connection continues on Push Sync; Back from there lands on Background Sync to pick vaults.
                    onConnectPushSync = {
                        navController.onResumedSource {
                            navController.navigate(Routes.BACKGROUND_SYNC) { popUpTo(Routes.UPGRADE) { inclusive = true } }
                            navController.navigate(Routes.PUSH_SYNC)
                        }
                    },
                    onHowItWorks = { navController.navigateSafe(Routes.HELP) })
            }
            composable("${Routes.VAULT_SETTINGS}/{repo}", arguments = listOf(navArgument("repo") { type = NavType.StringType })) { entry ->
                val vaultPath = entry.arguments?.getString("repo").orEmpty()
                com.bontecou.syncmd.ui.screens.VaultSettingsScreen(vaultPath, settingsViewModel, subtitle = registeredRepositories.subtitleFor(vaultPath),
                    actions = com.bontecou.syncmd.ui.screens.VaultSettingsActions(
                        back = { navController.popBackStackSafe() },
                        move = { navController.navigateSafe("${Routes.MOVE}?path=${Uri.encode(it)}") },
                        commitAs = { navController.navigateSafe("${Routes.AUTHOR}/${Uri.encode(it)}") },
                        addShortcut = { path ->
                            repositoryActions.state.value.targets.firstOrNull { it.path == path }?.let(repositoryActions::select)
                            navController.navigateSafe(Routes.REPOSITORY_ACTIONS)
                        },
                        stopTracking = { navController.navigateSafe("${Routes.STOP_TRACKING}/${Uri.encode(it)}") },
                        removed = { navController.navigateSafe(Routes.REPOS) { popUpTo(Routes.REPOS) { inclusive = false } } },
                    ))
            }

            composable(Routes.LOCAL) {
                com.bontecou.syncmd.ui.screens.RepositoryManagementScreen(
                    viewModel = settingsViewModel,
                    onNavigateBack = { navController.popBackStackSafe() },
                    onOpenRepository = { path -> settingsViewModel.setRepositoryPath(path) { navController.navigateSafe(Routes.VAULT) } },
                    onEditConnection = { path -> navController.navigateSafe("${Routes.CONNECTION}/${Uri.encode(path)}") },
                    onMoveRepository = { path -> navController.navigateSafe("${Routes.MOVE}?path=${Uri.encode(path)}") },
                    onRestoreMoveRecovery = { id -> navController.navigateSafe("${Routes.MOVE}?recovery=$id") },
                    onCloneRepository = { path -> navController.navigateSafe("${Routes.HISTORY_CLONE}/${Uri.encode(path)}") },
                    onCloneFromGitHub = {
                        if (isLoggedIn) { githubViewModel.loadUserAndRepos(); navController.navigateSafe(Routes.REPO_PICKER) } else navController.navigateSafe(Routes.LOGIN)
                    },
                )
            }

            // ── Vault (single repo overview) ──────────────────────────────
            composable(Routes.VAULT) {
                val openEditor: (String) -> Unit = { navController.navigateSafe("${Routes.EDITOR}/${Uri.encode(it)}") }
                when (adaptive.layout) {
                    // Tablets, the foldable inner display, tabletop and split screen (boards Tablet*, Fold*).
                    com.bontecou.syncmd.ui.util.AdaptiveLayout.Medium, com.bontecou.syncmd.ui.util.AdaptiveLayout.Expanded,
                    com.bontecou.syncmd.ui.util.AdaptiveLayout.Tabletop, com.bontecou.syncmd.ui.util.AdaptiveLayout.Split ->
                        com.bontecou.syncmd.ui.adaptive.AdaptiveVault(
                            info = adaptive,
                            repositoryPath = selectedRepository,
                            vaultName = selectedIdentity?.name ?: selectedRepository.substringAfterLast('/'),
                            owner = selectedIdentity?.owner,
                            repositories = registeredRepositories,
                            onSelectVault = { path -> settingsViewModel.setRepositoryPath(path) {} },
                            chrome = railChrome,
                            onSelectTab = openTab,
                            onOpenRemoteMerge = { navController.navigateSafe("${Routes.REMOTE_MERGE}/${Uri.encode(selectedRepository)}") },
                            onOpenDiffScreen = { navController.navigateSafe("${Routes.DIFF}/${Uri.encode(it)}") },
                            onOpenEditorScreen = openEditor,
                        )
                    else -> VaultScreen(
                        repositoryPath  = selectedRepository,
                        showDebugInfo   = appSettings.showDebugInfo,
                        repositoryName = selectedIdentity?.name,
                        repositoryOwner = selectedIdentity?.owner,
                        remoteUrl = registeredRepositories.firstOrNull { it.path == selectedRepository }?.remoteUrl,
                        onOpenConnection = { navController.navigateSafe("${Routes.CONNECTION}/${Uri.encode(selectedRepository)}") },
                        onEditAuthor = { navController.navigateSafe("${Routes.AUTHOR}/${Uri.encode(selectedRepository)}") },
                        onMoveRepository = { navController.navigateSafe("${Routes.MOVE}?path=${Uri.encode(selectedRepository)}") },
                        onOpenRemoteMerge = { navController.navigateSafe("${Routes.REMOTE_MERGE}/${Uri.encode(selectedRepository)}") },
                        onOpenGit       = { navController.navigateSafe(Routes.GIT) },
                        onOpenConflicts = { navController.openGit(com.bontecou.syncmd.ui.components.GitDestination.Conflicts, selectedRepository) },
                        onOpenFileConflict = { navController.openGit(com.bontecou.syncmd.ui.components.GitDestination.FileConflict(it), selectedRepository) },
                        onOpenFiles     = { navController.navigateSafe(Routes.FILES) },
                        onOpenDiff      = { filePath -> navController.navigateSafe("${Routes.DIFF}/${Uri.encode(filePath)}") },
                        onNavigateBack  = { navController.popBackStackSafe() },
                        onSelectTab = openTab,
                        onOpenVaultSettings = { navController.navigateSafe("${Routes.VAULT_SETTINGS}/${Uri.encode(selectedRepository)}") },
                    )
                }
            }

            composable(Routes.HISTORY) {
                railFrame(com.bontecou.syncmd.ui.components.VaultTab.HISTORY) {
                    com.bontecou.syncmd.ui.screens.HistoryScreen(
                        repositoryPath = selectedRepository,
                        repositoryName = selectedIdentity?.name ?: selectedRepository.substringAfterLast('/'),
                        onNavigateBack = { navController.popBackStackSafe() },
                        showNavigation = !adaptive.isMedium,
                        onSelectTab = openTab,
                        repositoryOwner = selectedIdentity?.owner,
                        onOpenVaultSettings = { navController.navigateSafe("${Routes.VAULT_SETTINGS}/${Uri.encode(selectedRepository)}") },
                    )
                }
            }


            // ── Git control (all git operations) ─────────────────────────
            composable("${Routes.LFS}/{path}", arguments = listOf(navArgument("path") { type = NavType.StringType })) { entry ->
                com.bontecou.syncmd.ui.screens.LfsScreen(entry.arguments?.getString("path").orEmpty(), onBack = { navController.popBackStackSafe() })
            }
            composable("${Routes.REBASE}/{path}", arguments = listOf(navArgument("path") { type = NavType.StringType })) { entry ->
                com.bontecou.syncmd.ui.screens.RebaseScreen(entry.arguments?.getString("path").orEmpty(), onBack = { navController.popBackStackSafe() })
            }
            composable("${Routes.REMOTE_MERGE}/{path}", arguments = listOf(navArgument("path") { type = NavType.StringType })) { entry ->
                val mergePath = entry.arguments?.getString("path").orEmpty()
                com.bontecou.syncmd.ui.screens.RemoteMergeScreen(mergePath, onBack = { navController.popBackStackSafe() },
                    onNavigate = { navController.openGit(it, mergePath) })
            }
            // Material 3 Git area: Branches, Stashes, Tags, Remote, conflict, Manage vault (see GitRoutes.kt).
            gitRoutes(navController, settingsViewModel, gitVaultName)
            composable(Routes.GIT) {
              railFrame(com.bontecou.syncmd.ui.components.VaultTab.GIT) {
                GitScreen(
                    repositoryPath = selectedRepository,
                    showDebugInfo  = appSettings.showDebugInfo,
                    onNavigateBack = { navController.popBackStackSafe() },
                    repositoryName = selectedIdentity?.name,
                    repositoryOwner = selectedIdentity?.owner,
                    onNavigate = { navController.openGit(it, selectedRepository) },
                    onOpenLfs = { navController.navigateSafe("${Routes.LFS}/${Uri.encode(selectedRepository)}") },
                    onOpenRebase = { navController.navigateSafe("${Routes.REBASE}/${Uri.encode(selectedRepository)}") },
                    onOpenRemoteMerge = { navController.navigateSafe("${Routes.REMOTE_MERGE}/${Uri.encode(selectedRepository)}") },
                    onOpenDiff     = { filePath, staged ->
                        val encoded = Uri.encode(filePath)
                        navController.navigateSafe("${Routes.DIFF}/$encoded?staged=$staged")
                    },
                    showNavigation = !adaptive.isMedium,
                    onSelectTab = openTab,
                )
              }
            }

            // ── File diff viewer ──────────────────────────────────────────
            composable(
                route     = "${Routes.DIFF}/{filePath}?staged={staged}",
                arguments = listOf(navArgument("filePath") { type = NavType.StringType },
                    navArgument("staged") { type = NavType.StringType; defaultValue = "auto" }),
            ) { backStackEntry ->
                val filePath = backStackEntry.arguments?.getString("filePath") ?: ""
                val diff: @Composable () -> Unit = {
                    DiffScreen(
                        repositoryPath = selectedRepository,
                        filePath       = filePath,
                        staged = backStackEntry.arguments?.getString("staged")?.toBooleanStrictOrNull(),
                        onNavigateBack = { navController.popBackStackSafe() },
                        onOpenEditor = { navController.navigateSafe("${Routes.EDITOR}/${Uri.encode(filePath)}") },
                        onOpenEditorFor = { navController.navigateSafe("${Routes.EDITOR}/${Uri.encode(it)}") },
                    )
                }
                railFrame(null) {
                    if (adaptive.isTabletop) {
                        // Tabletop: read the diff above the fold, commit with the Git tools below it.
                        com.bontecou.syncmd.ui.util.HingeAwareColumn(adaptive, top = diff, bottom = {
                            GitScreen(
                                repositoryPath = selectedRepository,
                                showDebugInfo = appSettings.showDebugInfo,
                                onNavigateBack = { navController.popBackStackSafe() },
                                onOpenLfs = { navController.navigateSafe("${Routes.LFS}/${Uri.encode(selectedRepository)}") },
                                onOpenRebase = { navController.navigateSafe("${Routes.REBASE}/${Uri.encode(selectedRepository)}") },
                                onOpenRemoteMerge = { navController.navigateSafe("${Routes.REMOTE_MERGE}/${Uri.encode(selectedRepository)}") },
                                onOpenDiff = { path, staged -> navController.navigateSafe("${Routes.DIFF}/${Uri.encode(path)}?staged=$staged") },
                            )
                        })
                    } else diff()
                }
            }

            composable(
                route = "${Routes.FILES}?directory={directory}",
                arguments = listOf(navArgument("directory") { type = NavType.StringType; defaultValue = "" }),
            ) { entry ->
              railFrame(com.bontecou.syncmd.ui.components.VaultTab.FILES) {
                FilesScreen(
                    repositoryPath = selectedRepository,
                    directory = entry.arguments?.getString("directory").orEmpty(),
                    onOpenDirectory = { navController.navigateSafe("${Routes.FILES}?directory=${Uri.encode(it)}") },
                    onOpenFile = { navController.navigateSafe("${Routes.EDITOR}/${Uri.encode(it)}") },
                    onNavigateBack = { navController.popBackStackSafe() },
                    showNavigation = !adaptive.isMedium,
                    onSelectTab = openTab,
                    vaultName = selectedIdentity?.name,
                    onOpenHistory = { navController.navigateSafe("${com.bontecou.syncmd.ui.screens.FILE_HISTORY_ROUTE}/${Uri.encode(it)}") },
                )
              }
            }
            composable(
                route = "${com.bontecou.syncmd.ui.screens.FILE_HISTORY_ROUTE}/{filePath}",
                arguments = listOf(navArgument("filePath") { type = NavType.StringType }),
            ) { entry ->
                com.bontecou.syncmd.ui.screens.FileHistoryScreen(selectedRepository, entry.arguments?.getString("filePath").orEmpty(),
                    onNavigateBack = { navController.popBackStackSafe() })
            }
            composable(
                route = "${Routes.EDITOR}/{filePath}",
                arguments = listOf(navArgument("filePath") { type = NavType.StringType }),
            ) { entry ->
              railFrame(com.bontecou.syncmd.ui.components.VaultTab.FILES) {
                FileEditorScreen(
                    repositoryPath = selectedRepository,
                    filePath = entry.arguments?.getString("filePath").orEmpty(),
                    onNavigateBack = { navController.popBackStackSafe() },
                    vaultName = selectedIdentity?.name,
                )
              }
            }

            // ── Settings ──────────────────────────────────────────────────
            composable(Routes.SETTINGS) {
                SettingsScreen(
                    viewModel          = settingsViewModel,
                    onNavigateBack     = { navController.popBackStackSafe() },
                    onNavigateToLogin  = { navController.navigateSafe(Routes.LOGIN) },
                    onManageAccounts = { navController.navigateSafe(Routes.ACCOUNTS) },
                    githubViewModel = githubViewModel,
                    onObsidian = { obsidian.reload(); navController.navigateSafe(Routes.OBSIDIAN) },
                    onPushSync = { navController.navigateSafe(Routes.PUSH_SYNC) },
                    onBackgroundSync = { backgroundSync.reload(); navController.navigateSafe(Routes.BACKGROUND_SYNC) },
                    background = backgroundSync,
                    pushSync = pushSync,
                    shortcuts = repositoryActions,
                    onShortcuts = { repositoryActions.refreshShortcuts(); navController.navigateSafe(Routes.REPOSITORY_ACTIONS) },
                    onCommitAs = { navController.navigateSafe(Routes.AUTHOR_DEFAULT) },
                    onHelp = { navController.navigateSafe(Routes.HELP) },
                    onUpgrade = { backgroundSync.reload(); navController.navigateSafe(Routes.UPGRADE) },
                    onManageLfsEndpoints = { navController.navigateSafe(Routes.LFS_ENDPOINTS) },
                    onDiagnostics = { navController.navigateSafe(Routes.DIAGNOSTICS) },
                    onTour = { navController.navigateSafe(Routes.TOUR) },
                    onReleaseNotes = { guide.notesSeen(); navController.navigateSafe(Routes.NOTES) },
                    onManageSshTrust = { navController.navigateSafe(Routes.SSH_TRUST) },
                    onManageStorage = { navController.navigateSafe(Routes.STORAGE) },
                    onNavigateToRepoPicker = {
                        if (isLoggedIn) githubViewModel.loadUserAndRepos()
                        navController.navigateSafe(Routes.REPO_PICKER)
                    },
                )
            }

            composable(Routes.ACCOUNTS) {
                com.bontecou.syncmd.ui.screens.AccountsScreen(githubViewModel.authManager,
                    onBack = { navController.popBackStackSafe() },
                    onAddAccount = { navController.navigateSafe(Routes.ACCOUNT_LOGIN) })
            }
            composable(Routes.LFS_ENDPOINTS) {
                com.bontecou.syncmd.ui.screens.LfsEndpointsScreen(onBack = { navController.popBackStackSafe() })
            }
            composable(Routes.LFS_ENDPOINTS_M3) {
                com.bontecou.syncmd.ui.screens.LfsEndpointsScreen(onBack = { navController.popBackStackSafe() })
            }
            composable(Routes.SSH_HOSTS) {
                com.bontecou.syncmd.ui.screens.SshTrustScreen(onBack = { navController.popBackStackSafe() })
            }
            composable("${Routes.LARGE_FILES}/{repo}", arguments = listOf(navArgument("repo") { type = NavType.StringType })) { entry ->
                com.bontecou.syncmd.ui.screens.LfsScreen(entry.arguments?.getString("repo").orEmpty(), onBack = { navController.popBackStackSafe() })
            }
            composable(Routes.DIAGNOSTICS) {
                com.bontecou.syncmd.ui.screens.DiagnosticsScreen(onBack = { navController.popBackStackSafe() },
                    vaultNames = registeredRepositories.associate { com.bontecou.syncmd.services.diagnostics.Diagnostics.vaultKey(it.path) to it.displayIdentity().name })
            }
            composable(Routes.TOUR) {
                var page by rememberSaveable { mutableStateOf(0) }
                com.bontecou.syncmd.ui.screens.AppTourScreen(page, false, false, replay = true, onPage = { page = it },
                    onFinish = { navController.popBackStackSafe() }, onClose = { navController.popBackStackSafe() })
            }
            composable(Routes.NOTES) {
                com.bontecou.syncmd.ui.screens.WhatsNewHistoryScreen(onBack = { navController.popBackStackSafe() })
            }
            composable(Routes.SSH_TRUST) {
                com.bontecou.syncmd.ui.screens.SshTrustScreen(onBack = { navController.popBackStackSafe() })
            }
            composable(Routes.STORAGE) {
                com.bontecou.syncmd.ui.screens.StorageScreen(onBack = { navController.popBackStackSafe() }, repositories = registeredRepositories,
                    onMove = { navController.navigateSafe("${Routes.MOVE}?path=${Uri.encode(it)}") })
            }
            composable("${Routes.MOVE}?path={path}&recovery={recovery}", arguments = listOf(
                navArgument("path") { type = NavType.StringType; defaultValue = "" },
                navArgument("recovery") { type = NavType.StringType; defaultValue = "" })) { entry ->
                com.bontecou.syncmd.ui.screens.MoveRepositoryScreen(entry.arguments?.getString("path").orEmpty(),
                    entry.arguments?.getString("recovery")?.takeIf { it.isNotEmpty() }, settingsViewModel, onBack = { navController.popBackStackSafe() })
            }
            composable(Routes.ACCOUNT_LOGIN) {
                LoginScreen(viewModel = githubViewModel, settingsViewModel = settingsViewModel,
                    addingAccount = true, onNavigateBack = { navController.popBackStackSafe() },
                    onContinueAfterLogin = { navController.popBackStackSafe() })
            }

            // ── GitHub OAuth login ────────────────────────────────────────
            composable(Routes.LOGIN) {
                LoginScreen(
                    viewModel         = githubViewModel,
                    settingsViewModel = settingsViewModel,
                    onNavigateBack    = { navController.popBackStackSafe() },
                    onContinueAfterLogin = {
                        if (!navController.popBackStackSafe()) {
                            navController.navigateSafe(Routes.REPOS) {
                                popUpTo(Routes.REPOS) { inclusive = false }
                            }
                        }
                    },
                )
            }

            // ── GitHub repo picker ────────────────────────────────────────
            composable(Routes.REPO_PICKER) {
                RepoPickerScreen(
                    settingsViewModel = settingsViewModel,
                    viewModel      = githubViewModel,
                    onManageAccounts = { navController.navigateSafe(Routes.ACCOUNTS) },
                    onRepoSelected = { repo ->
                        val encoded = Uri.encode(repo.fullName)
                        navController.navigateSafe("${Routes.CLONE}/$encoded")
                    },
                    onNavigateBack = { navController.popBackStackSafe() },
                    onCloned = { navController.navigateSafe(Routes.REPOS) { popUpTo(Routes.REPOS) { inclusive = false } } },
                    onReviewLfs = { path -> navController.navigateSafe("${Routes.LFS}/${Uri.encode(path)}") { popUpTo(Routes.REPOS) { inclusive = false } } },
                )
            }

            // ── Clone (performed at add-time, matches iOS) ────────────────
            composable(
                route     = "${Routes.CLONE}/{repoFullName}",
                arguments = listOf(navArgument("repoFullName") { type = NavType.StringType }),
            ) { backStackEntry ->
                val repoFullName = backStackEntry.arguments?.getString("repoFullName") ?: ""
                CloneScreen(
                    repoFullName      = repoFullName,
                    settingsViewModel = settingsViewModel,
                    onCloneSuccess    = { /* Paid-up-front app: no repo usage tracking. */ },
                    onSuccess         = {
                        navController.navigateSafe(Routes.REPOS) {
                            popUpTo(Routes.REPOS) { inclusive = false }
                        }
                    },
                    onCancel          = { navController.popBackStackSafe() },
                    onReviewLfs       = { path -> navController.navigateSafe("${Routes.LFS}/${Uri.encode(path)}") { popUpTo(Routes.REPOS) { inclusive = false } } },
                    onSignIn          = { navController.navigateSafe(Routes.LOGIN) },
                )
            }
        }
        if (com.bontecou.syncmd.BuildConfig.DEBUG) com.bontecou.syncmd.debug.ObsidianQaFixture.Status(obsidianState)
    } }
    if (guideState.error) {
        Box(Modifier.fillMaxSize().navigationBarsPadding().padding(16.dp), contentAlignment = Alignment.BottomCenter) {
            com.bontecou.syncmd.ui.theme.TideToast(stringResource(R.string.guide_save_error),
                style = com.bontecou.syncmd.ui.theme.TideToastStyle.DANGER)
        }
    }
    if (guideState.progress.showNotes && sessionError == null && repositoryError == null && navigationEntry?.destination?.route != Routes.NOTES) {
        // Unseen android/CHANGELOG.android.md versions up to this build; none (a build without notes) shows nothing.
        val launchVersions = remember(guideState.progress.notesSeenVersion, guideFixture) {
            com.bontecou.syncmd.changelog.AppChangelog.launchVersions(context, guideState.progress.notesSeenVersion)
        }
        if (launchVersions.isNotEmpty()) com.bontecou.syncmd.ui.screens.WhatsNewSheet(launchVersions, onContinue = guide::notesSeen)
    }
    // Home shows a session problem inline (board "24 · Sign-in expired"); elsewhere it stays a dialog.
    if (sessionError != null && navigationEntry?.destination?.route != Routes.LOGIN && navigationEntry?.destination?.route != Routes.REPOS) {
        com.bontecou.syncmd.ui.theme.TideDialog(onDismissRequest = githubViewModel.authManager::clearSessionError,
            icon = { com.bontecou.syncmd.ui.theme.TideModalIcon(tint = com.bontecou.syncmd.ui.theme.Tide.colors.ahead) },
            title = stringResource(R.string.ui_github_sign_in_a2e50311),
            text = { Text(sessionError?.asString().orEmpty()) },
            confirmButton = { com.bontecou.syncmd.ui.theme.BPrimaryButton(stringResource(R.string.ui_ok_565339bc),
                onClick = githubViewModel.authManager::clearSessionError) })
    }
    if (repositoryError != null && navigationEntry?.destination?.route != Routes.LOCAL && navigationEntry?.destination?.route?.startsWith(Routes.MOVE) != true) {
        com.bontecou.syncmd.ui.theme.TideDialog(
            onDismissRequest = settingsViewModel::clearError,
            icon = { com.bontecou.syncmd.ui.theme.TideModalIcon() },
            title = stringResource(R.string.ui_repository_operation_failed_f1152917),
            text = { Text(repositoryError.orEmpty()) },
            confirmButton = { com.bontecou.syncmd.ui.theme.BPrimaryButton(stringResource(R.string.ui_ok_565339bc),
                onClick = settingsViewModel::clearError) },
        )
    }

}
