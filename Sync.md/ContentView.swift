import SwiftUI
import StoreKit

struct ContentView: View {
    @Environment(AppState.self) private var state
    @Environment(PremiumRuntime.self) private var premiumRuntime: PremiumRuntime?
    @Environment(\.requestReview) private var requestReview
    @State private var showContent = true

    /// DEBUG e2e: open on the save-location step (see `UITestDestinationFixture`).
    private var isDestinationFirstRunFixture: Bool {
        #if DEBUG
        UITestDestinationFixture.mode == "first-run"
        #else
        false
        #endif
    }

    var body: some View {
        @Bindable var state = state

        Group {
            if state.hasCompletedOnboarding || !state.repos.isEmpty {
                RepoListView()
            } else if isDestinationFirstRunFixture {
                #if DEBUG
                SetupView(startAtSaveLocation: true, completedSignIn: .noGitHub)
                #endif
            } else {
                // First run: the slides, optional soft paywall, and the
                // sign-in step all live inside OnboardingView as one paged
                // flow. `hasSeenOnboarding` marks an interrupted run so the
                // flow resumes at the sign-in step, never mid-slides.
                OnboardingView()
            }
        }
        .opacity(showContent ? 1 : 0)
        #if DEBUG
        .overlay(alignment: .bottom) {
            if MarketingCapture.isObsidianConnectFixtureActive {
                // Evidence for the e2e test: callback status and whether the
                // encrypted response file exists in the fixture vault.
                Text(verbatim: "obsidian-callback=\(state.obsidianCallbackDebugStatus) response=\(UITestObsidianConnectFixture.responseExists(state))")
                    .font(.caption2)
                    .padding(4)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("e2e.obsidian.evidence")
            }
        }
        #endif
        .overlay(alignment: .top) {
            if state.isBackgroundSyncing {
                BackgroundSyncBanner(repositoryCount: state.backgroundSyncRepoCount)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .animation(.spring(duration: 0.35, bounce: 0.12), value: state.isBackgroundSyncing)
        .overlay { TideToastHost() }
        .onAppear {
            #if DEBUG
            if MarketingCapture.usesSeededData {
                MarketingDemoSeeder.seed(into: state)
            }
            #endif
            withAnimation(.easeOut(duration: 0.5)) {
                showContent = true
            }
            #if DEBUG
            if !MarketingCapture.usesSeededData {
                state.scheduleInitialChangeDetectionIfNeeded()
            }
            #else
            state.scheduleInitialChangeDetectionIfNeeded()
            #endif
            AppReleaseNotes.bootstrapFreshInstallIfNeeded(
                hasExistingAppData: hasExistingAppDataForReleaseNotes
            )
        }
        .sshHostKeyTrustAlert(isRoot: true)
        .appErrorAlert(isRoot: true)
        .alert(
            String(localized: "Automatic sync paused"),
            isPresented: Binding(
                get: { premiumRuntime?.showsAutomaticSyncPausedNotice == true },
                set: { if !$0 { premiumRuntime?.showsAutomaticSyncPausedNotice = false } }
            )
        ) {
            Button(String(localized: "Turn Off Background Sync"), role: .destructive) {
                Task { await premiumRuntime?.setAutomaticallySyncAllRepositories(false) }
            }
            Button(String(localized: "Resume Automatic Sync")) {
                Task { await premiumRuntime?.resumeAutomaticSyncAfterCrash() }
            }
            Button(String(localized: "Not Now"), role: .cancel) {}
        } message: {
            Text(String(localized: "GitSync.md stopped unexpectedly during the last automatic sync, so automatic sync is paused. Pull a vault yourself to see what went wrong, then resume automatic sync or turn off Background Sync."))
        }
        .alert(
            String(localized: "Connect Obsidian?"),
            isPresented: Binding(
                get: { state.pendingObsidianConnection != nil },
                set: { if !$0 { state.declinePendingObsidianConnection() } }
            ),
            presenting: state.pendingObsidianConnection
        ) { _ in
            Button(String(localized: "Connect")) { state.approvePendingObsidianConnection() }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { pending in
            Text(String(localized: "Obsidian vault \"\(pending.vaultName)\" is asking to use the GitHub sign-in for \"\(pending.repoName)\". Only continue if you started this from Obsidian."))
        }
        .task(id: state.reviewPromptRequestID) {
            guard state.pendingReviewMoment != nil else { return }
            await presentReviewPromptWhenClear()
        }
    }

    /// Shows the system rating prompt for a pending good moment (a sync the
    /// person started, a dismissed background summary, a resolved conflict)
    /// once the screen has been clear for `settleSeconds`: no toast such as
    /// Undo push, no sheet, paywall, alert or onboarding, no sync running, and
    /// the app in the foreground. A moment that never gets a clear screen
    /// within `giveUpSeconds` is dropped; the next good moment can try again.
    private func presentReviewPromptWhenClear() async {
        let settleSeconds: TimeInterval = 2
        let giveUpSeconds: TimeInterval = 30
        let deadline = Date().addingTimeInterval(giveUpSeconds)
        var clearSince: Date?
        while !Task.isCancelled, Date() < deadline {
            if isClearForReviewPrompt {
                let since = clearSince ?? Date()
                clearSince = since
                if Date().timeIntervalSince(since) >= settleSeconds {
                    state.markReviewRequested()
                    requestReview()
                    return
                }
            } else {
                clearSince = nil
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        if !Task.isCancelled { state.pendingReviewMoment = nil }
    }

    private var isClearForReviewPrompt: Bool {
        state.canPresentReviewPrompt
            && UIApplication.shared.applicationState == .active
            && !Self.isPresentingModal
    }

    /// Any SwiftUI sheet, full-screen cover, alert or confirmation dialog
    /// (the unlock paywall included) is a view controller presented over
    /// the key window's root.
    private static var isPresentingModal: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .contains { $0.isKeyWindow && $0.rootViewController?.presentedViewController != nil }
    }

    private var hasExistingAppDataForReleaseNotes: Bool {
        state.hasSeenOnboarding || state.hasCompletedOnboarding || !state.repos.isEmpty
    }
}

#Preview {
    ContentView()
        .environment(AppState())
}
