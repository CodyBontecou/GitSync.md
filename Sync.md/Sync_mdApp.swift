#if DEBUG
import ScrawlKit
#endif
import AppIntents
import SwiftUI
import UIKit

#if DEBUG
extension Sync_mdApp {
    static func resetPersistedAuthAndReposForUITest() {
        let defaults = UserDefaults.standard
        if let accountsData = defaults.data(forKey: "gitHubAccounts"),
           let accounts = try? JSONDecoder().decode([GitHubAccount].self, from: accountsData) {
            for account in accounts {
                KeychainService.delete(key: "github_pat_\(account.login.lowercased())")
            }
        }
        KeychainService.delete(key: "github_pat")
        for key in [
            "gitHubUsername", "gitHubDisplayName", "gitHubAvatarURL",
            "gitHubAccounts", "activeGitHubAccountLogin",
            "hasSeenOnboarding", "hasCompletedOnboarding",
        ] {
            defaults.removeObject(forKey: key)
        }
        if FileManager.default.fileExists(atPath: AppState.persistedReposFileURL.path) {
            try? FileManager.default.removeItem(at: AppState.persistedReposFileURL)
        }
        // Reset the Keychain-backed "previously cloned" history too: suite runs
        // that clone a repo (e.g. the local-git-fixture clone UI test) record
        // its identifier, which would otherwise surface as a ghost card and
        // replace the deterministic "No Repositories" empty state in later
        // signed-out launches.
        for identifier in RepositoryHistoryStore.shared.seenRepoIdentifiers() {
            RepositoryHistoryStore.shared.forgetSeenRepoIdentifier(identifier)
        }
    }
}
#endif

@MainActor
@main
struct Sync_mdApp: App {
    @UIApplicationDelegateAdaptor(SyncAppDelegate.self) private var appDelegate
    @State private var appState: AppState
    @State private var premiumRuntime: PremiumRuntime
    @State private var appUnlock = AppUnlock()
    @State private var foregroundSyncLifecycle: ForegroundSyncLifecycle
    @State private var pushRegistrationTask: Task<Void, Never>? = nil
    @Environment(\.scenePhase) private var scenePhase
    #if DEBUG
    // Restore Purchases e2e (.argent/e2e/issue387-restore-nothing-found.yaml):
    // `-UITestUnlockSheet` skips onboarding and opens the unlock sheet.
    @State private var showUITestUnlockSheet = ProcessInfo.processInfo.arguments.contains("-UITestUnlockSheet")
    #endif
    @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.system.rawValue

    init() {
        #if DEBUG
        // Deterministic signed-out starting state for UI regression tests
        // (SyncMDUITests). Never compiled into release builds.
        if ProcessInfo.processInfo.arguments.contains("-SignedOutUITest") {
            Self.resetPersistedAuthAndReposForUITest()
        }
        // What's New e2e (.argent/e2e/whats-new-changelog.yaml): pretend the
        // user finished onboarding on an older version, so the next home
        // screen shows the changelog as it does after an App Store update.
        if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "-UITestWhatsNewFrom"),
           index + 1 < ProcessInfo.processInfo.arguments.count {
            let defaults = UserDefaults.standard
            defaults.set(true, forKey: "hasSeenOnboarding")
            defaults.set(true, forKey: "hasCompletedOnboarding")
            defaults.set(ProcessInfo.processInfo.arguments[index + 1], forKey: AppReleaseNotes.latestSeenVersionKey)
            defaults.removeObject(forKey: WhatsNewMediaPreference.storageKey)
        }
        // PAT sign-in e2e (.argent/e2e/pat-sign-in-*.yaml): `-UITestSkipOnboarding`
        // starts signed out on an empty Home; `-UITestSignInExpired` also seeds
        // a sample vault whose GitHub sign-in is expired. Fresh state every run.
        if ProcessInfo.processInfo.arguments.contains("-UITestSkipOnboarding")
            || ProcessInfo.processInfo.arguments.contains("-UITestSignInExpired") {
            Self.resetPersistedAuthAndReposForUITest()
            let defaults = UserDefaults.standard
            defaults.set(true, forKey: "hasSeenOnboarding")
            defaults.set(true, forKey: "hasCompletedOnboarding")
            defaults.removeObject(forKey: "syncStates.authExpiredRepoIDs.v1")
            defaults.removeObject(forKey: "syncStates.authExpiredAt.v1")
        }
        // Full Access e2e tests (.argent/e2e/issue440-*.yaml): fresh,
        // onboarded app; the unlock state itself comes from AppUnlock.
        if ProcessInfo.processInfo.arguments.contains("-UITestUnlockSheet")
            || ProcessInfo.processInfo.arguments.contains("-UITestFullAccess") {
            let defaults = UserDefaults.standard
            // Fresh-install state: no vaults and no cached unlock, so Restore
            // has nothing to find unless the Apple Account owns the purchase.
            Self.resetPersistedAuthAndReposForUITest()
            defaults.removeObject(forKey: "appUnlock.reason")
            // After the reset, which clears the onboarding flags.
            defaults.set(true, forKey: "hasSeenOnboarding")
            defaults.set(true, forKey: "hasCompletedOnboarding")
            // A fresh sim would otherwise show What's New over the screen under test.
            AppReleaseNotes.markCurrentVersionAsSeen(defaults: defaults)
        }
        UITestDestinationFixture.prepareBeforeLaunch()
        UITestBackgroundSyncFixture.applyRunsIfRequested()
        #endif
        #if DEBUG
        let appState = MarketingDemoSeeder.signInExpiredAppStateIfRequested()
            ?? MarketingDemoSeeder.bookmarkRecoveryAppStateIfRequested()
            ?? MarketingDemoSeeder.pullCancellationAppStateIfRequested()
            ?? MarketingDemoSeeder.externalRefreshAppStateIfRequested()
            ?? MarketingDemoSeeder.checkoutRaceAppStateIfRequested() ?? AppState()
        #else
        let appState = AppState()
        #endif
        let coordinator = BackgroundSyncCoordinator(
            repositoryProvider: appState,
            conditionsProvider: SystemBackgroundSyncConditions()
        )
        let backgroundScheduler = SystemPremiumBackgroundProcessingScheduler()
        _appState = State(initialValue: appState)
        let runtime = PremiumRuntime(
            coordinator: coordinator,
            repositoryProvider: appState,
            backgroundScheduler: backgroundScheduler
        )
        _premiumRuntime = State(initialValue: runtime)
        _foregroundSyncLifecycle = State(initialValue: ForegroundSyncLifecycle(runtime: runtime))
        SyncRuntimeLocator.configure(state: appState)
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            appState.startSyncStateServices(premiumRuntime: runtime)
        }
        PushSyncNotificationBridge.shared.connect(runtime: runtime)
        // The retired onboarding funnel's installation ID and queue.
        RetiredAnalyticsCleanup.run()
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            SyncMDAppShortcutsProvider.updateAppShortcutParameters()
        }
    }

    private var pushRegistrationInventoryFingerprint: [String] {
        appState.repos.map { repo in
            "\(repo.id.uuidString)|\(repo.repoURL)|\(repo.isCloned)"
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                #if DEBUG
                .scrawl()
                #endif
                .environment(appState)
                .environment(premiumRuntime)
                .environment(appUnlock)
                #if DEBUG
                .sheet(isPresented: $showUITestUnlockSheet) {
                    UnlockSheet(context: .vaultCheck) {}
                        .environment(appUnlock)
                }
                #endif
                .preferredColorScheme(AppAppearance(rawValue: appearanceRaw)?.colorScheme)
                .onChange(of: appearanceRaw, initial: true) { _, raw in
                    // preferredColorScheme(nil) does not always hand control back
                    // to the system; the window override does, sheets included.
                    (AppAppearance(rawValue: raw) ?? .system).applyToWindows()
                }
                .task {
                    let isTestProcess = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                    if !isTestProcess {
                        PullBreadcrumbs.reportInterruptedPulls()
                        PullBreadcrumbs.observeAppState()
                        appUnlock.start(hasExistingVaults: !appState.isDemoMode && !appState.repos.isEmpty)
                    }
                    let isActiveLaunch = UIApplication.shared.applicationState == .active
                    if !isTestProcess, isActiveLaunch {
                        if FeatureFlags.gitSyncAssistEnabled {
                            // A remote notification can cold-launch the process
                            // in the background. Do not start an all-repository
                            // foreground pass in that case; the APNs bridge runs
                            // a bounded targeted reconciliation instead.
                            foregroundSyncLifecycle.scenePhaseChanged(to: .active)
                        }
                        pushRegistrationTask = Task { @MainActor in
                            await PushSyncManager.shared.resumeRegistration(repos: appState.repos)
                        }
                    }
                    #if DEBUG
                    // Allow injecting a GitHub PAT via environment variable for simulator testing.
                    // Launch with: SIMCTL_CHILD_INJECT_PAT=ghp_xxx xcrun simctl launch booted <bundle-id>
                    if let injectedPAT = ProcessInfo.processInfo.environment["INJECT_PAT"],
                       !injectedPAT.isEmpty,
                       appState.pat.isEmpty {
                        await appState.signInWithPAT(token: injectedPAT)
                    }
                    #endif
                }
                .onChange(of: pushRegistrationInventoryFingerprint) { _, _ in
                    guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
                    pushRegistrationTask?.cancel()
                    pushRegistrationTask = Task { @MainActor in
                        await PushSyncManager.shared.refreshRegistration(repos: appState.repos)
                    }
                }
                .onOpenURL { url in
                    #if DEBUG
                    if url.host == "scrawl" || url.host == "tether" { return }
                    #endif
                    if url.scheme == "syncmd", url.host == "obsidian", ["/connect", "/prepare"].contains(url.path) {
                        appState.handleObsidianConnection(url)
                        return
                    }
                    // Widget deep link: one-tap full pull from the Home Screen.
                    if url.scheme == "syncmd", url.host == "pull-all" {
                        SyncRuntimeLocator.requestPullAll()
                        return
                    }
                    // Vault widgets: syncmd://vault/<uuid> opens that vault.
                    if url.scheme == "syncmd", url.host == "vault" {
                        if let id = UUID(uuidString: url.lastPathComponent) { appState.vaultNavigationRequest = id }
                        return
                    }
                    if url.scheme == "syncmd", url.host == "open" { return }
                    // x-callback-url from external triggers (e.g. a link tapped in Obsidian, or an iOS Shortcut)
                    // Format: syncmd://x-callback-url/<action>?repo=<name>&x-success=<url>
                    let handler = CallbackURLHandler(appState: appState)
                    if handler.canHandle(url) {
                        handler.handle(url)
                    }
                }
        }
        .onChange(of: scenePhase) { _, newPhase in
            // Anonymous setup counts (docs/analytics/app-milestones.md): the first
            // foreground resolves the region and sends what an earlier launch left;
            // going to the background sends the rest.
            switch newPhase {
            case .active: Task { await AppMilestoneRecorder.shared.start() }
            case .background: Task { await AppMilestoneRecorder.shared.flush() }
            default: break
            }
            if newPhase == .active {
                #if DEBUG
                guard !MarketingCapture.usesSeededData || MarketingCapture.allowsFixtureStatusRefresh else { return }
                #endif

                // Follow folders that moved while suspended (issue #50), then
                // re-validate repos — the user may have renamed or deleted
                // files via the Files app.
                appState.refreshVaultBookmarks()
                appState.validateClonedRepos()

                // Refresh change counts for repos that are still cloned, but
                // avoid immediately re-scanning large vaults every time the app
                // bounces through inactive/active (Control Center, app switcher).
                appState.refreshClonedRepos(deferredBy: 0.5, skipIfRecentlyStartedWithin: 15)
                if FeatureFlags.gitSyncAssistEnabled {
                    foregroundSyncLifecycle.scenePhaseChanged(to: .active)
                }
                // Keep push-sync registration in sync with the current repo set.
                pushRegistrationTask?.cancel()
                pushRegistrationTask = Task { @MainActor in
                    _ = await PushSyncManager.shared.refreshRegistration(repos: appState.repos)
                    await PushSyncManager.shared.refreshGitHubAppStatus()
                }
            } else {
                foregroundSyncLifecycle.scenePhaseChanged(to: newPhase)
            }
        }
    }
}
