import SwiftUI

/// First run: one welcome screen that leads straight into sign-in.
///
/// "Continue with GitHub" starts OAuth right here and, on success, moves to
/// the default-save-location step. "SSH, token or another host" opens the
/// token / any-host choices (`SetupView`). The demo link swaps in a seeded
/// vault for a look around.
struct OnboardingView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    /// `true` when onboarding is re-presented from App Settings for an
    /// existing user. Replays never offer the demo takeover and can close.
    private let isReplay: Bool

    init(isReplay: Bool = false) {
        self.isReplay = isReplay
    }

    private enum Route: Equatable {
        case welcome
        /// Token / other-host choices.
        case otherWays
        /// Signed in with GitHub; choose the default save location.
        case saveLocation
    }

    @State private var route: Route = .welcome
    @State private var appeared = false
    @State private var isSigningIn = false
    /// Why the last "Continue with GitHub" failed, shown inline with a retry
    /// and a token fallback. Cleared when sign-in starts again.
    @State private var signInFailure: String?

    @ObservedObject private var milestones = AppMilestoneRecorder.shared

    var body: some View {
        ZStack {
            switch route {
            case .welcome:
                welcome
                    .transition(.asymmetric(
                        insertion: .move(edge: .leading).combined(with: .opacity),
                        removal: .move(edge: .leading).combined(with: .opacity)
                    ))
            case .otherWays:
                SetupView(onBack: { navigate(to: .welcome) })
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            case .saveLocation:
                SetupView(startAtSaveLocation: true, completedSignIn: .github)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.3), value: route)
        .opacity(appeared ? 1 : 0)
        .onAppear {
            milestones.recordStep(.welcome)
            withAnimation(.easeOut(duration: 0.5)) {
                appeared = true
            }
        }
    }

    // MARK: - Welcome

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                wordmark
                Spacer()
                if isReplay {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Tide.heroMeta)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Close"))
                }
            }
            .frame(minHeight: 44)
            .padding(.horizontal, 24)
            .padding(.top, 8)

            OnboardingSyncIllustration(symbol: "checkmark", local: 3, remote: 3)
                .frame(maxHeight: 220)
                .padding(.horizontal, 24)
                .padding(.top, 12)

            Spacer(minLength: 12)

            headline
                .padding(.horizontal, 24)

            Text(String(localized: "Clone any repo into Files, write in Obsidian or anything else, and sync with one tap."))
                .font(TideFont.sans(16, relativeTo: .body))
                .foregroundStyle(Tide.heroMeta)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24)
                .padding(.top, 16)

            Spacer(minLength: 16)

            actions
                .padding(.horizontal, 24)
                .padding(.bottom, milestones.welcomePresentation == .none ? 16 : 8)

            OnboardingSetupCountsConsent(
                presentation: milestones.welcomePresentation,
                onAllow: {
                    milestones.allow()
                    // Opt-in regions: the welcome step was not counted before Allow.
                    milestones.recordStep(.welcome)
                },
                onDecline: { milestones.decline() }
            )
            .padding(.horizontal, 24)
            .padding(.bottom, milestones.welcomePresentation == .none ? 0 : 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(Tide.heroBg.ignoresSafeArea())
        .alert("Error", isPresented: Binding(
            get: { route == .welcome && state.showError },
            set: { state.showError = $0 }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(state.lastError ?? String(localized: "Unknown error"))
        }
    }

    private var wordmark: some View {
        (Text(verbatim: "gitsync").foregroundStyle(Tide.heroText)
            + Text(verbatim: ".md").foregroundStyle(Tide.heroBehind))
            .font(TideFont.mono(13, .semibold, relativeTo: .headline))
            .accessibilityLabel("GitSync.md")
    }

    private var headline: some View {
        let size: CGFloat = 44
        return VStack(alignment: .leading, spacing: -size * 0.1) {
            Text(String(localized: "Your notes.")).foregroundStyle(Tide.heroText)
            Text(String(localized: "Real git.")).foregroundStyle(Tide.heroText)
            Text(String(localized: "Always in step.")).foregroundStyle(OnboardingPalette.muted)
        }
        .font(TideFont.display(size))
        .tracking(-size * 0.045)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var actions: some View {
        VStack(spacing: 10) {
            if let signInFailure, !isSigningIn {
                signInFailureNote(signInFailure)
            }

            OnboardingPrimaryButton(
                title: isSigningIn
                    ? String(localized: "Signing in…")
                    : (signInFailure == nil
                        ? String(localized: "Continue with GitHub")
                        : String(localized: "Try GitHub again")),
                imageName: "GitHubLogo",
                isLoading: isSigningIn
            ) {
                continueWithGitHub()
            }
            .accessibilityIdentifier("onboarding.continueWithGitHub")

            Button {
                milestones.recordStep(.otherWays)
                markSeen()
                navigate(to: .otherWays)
            } label: {
                Text(signInFailure == nil
                    ? String(localized: "SSH, token or another host")
                    : String(localized: "Use a token instead"))
                    .font(TideFont.sans(15, .medium, relativeTo: .body))
                    .foregroundStyle(Tide.heroText)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .overlay(Capsule().strokeBorder(Tide.heroLine, lineWidth: 1))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isSigningIn)
            .accessibilityIdentifier("onboarding.otherWays")

            if showsDemoMode {
                Button {
                    startDemo()
                } label: {
                    Text(String(localized: "Look around with a demo vault →"))
                        .font(TideFont.sans(14, .medium, relativeTo: .subheadline))
                        .foregroundStyle(Tide.heroBehind)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSigningIn)
                .accessibilityIdentifier("onboarding.demo")
            }
        }
    }

    /// Inline reason for a failed GitHub sign-in. The buttons below it offer
    /// the retry and the token route, so this only explains.
    private func signInFailureNote(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Tide.heroAhead)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "GitHub sign-in didn’t finish."))
                    .font(TideFont.sans(14, .semibold, relativeTo: .subheadline))
                    .foregroundStyle(Tide.heroText)
                Text(message)
                    .font(TideFont.sans(13, relativeTo: .footnote))
                    .foregroundStyle(Tide.heroMeta)
                    .fixedSize(horizontal: false, vertical: true)
                Text(String(localized: "Try again, or sign in with a personal access token."))
                    .font(TideFont.sans(13, relativeTo: .footnote))
                    .foregroundStyle(Tide.heroMeta)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Tide.heroLine, lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("onboarding.signInFailure")
    }

    /// Demo mode is a first-run affordance; it swaps in a seeded demo
    /// repository and fake credentials. Never offered on a replay.
    private var showsDemoMode: Bool {
        !isReplay && !state.hasCompletedOnboarding && state.repos.isEmpty
    }

    // MARK: - Actions

    private func navigate(to newRoute: Route) {
        withAnimation(.easeInOut(duration: 0.3)) {
            route = newRoute
        }
    }

    /// Persist that the welcome was passed so an interrupted first run is
    /// recognised as started.
    private func markSeen() {
        guard !state.hasSeenOnboarding else { return }
        state.hasSeenOnboarding = true
        state.saveGlobalSettings()
    }

    private func continueWithGitHub() {
        guard !isSigningIn else { return }
        isSigningIn = true
        signInFailure = nil
        Task {
            let result = await state.signInWithGitHub(showsErrorAlert: false)
            isSigningIn = false
            milestones.record(.githubSignIn, AppMilestoneLabels.githubSignIn(result))
            switch result {
            case .signedIn:
                markSeen()
                navigate(to: .saveLocation)
            case .cancelled:
                // Closing the GitHub sheet is a choice, not a failure: no
                // error note, and counted apart from real failures.
                break
            case .failed(let message):
                signInFailure = message
            }
        }
    }

    private func startDemo() {
        milestones.record(.onboardingDone, AppMilestoneSignInRoute.demo.rawValue)
        Task { await milestones.flush() }
        state.activateDemoMode()
        state.hasSeenOnboarding = true
        state.hasCompletedOnboarding = true
        state.saveGlobalSettings()
        dismiss()
    }
}

// MARK: - Components

/// The welcome screen's anonymous setup counts line (docs/analytics/app-milestones.md):
/// a muted notice where sharing is on by default, or a one-row Allow / No thanks
/// prompt where the region needs consent. Nothing while the region is unknown.
struct OnboardingSetupCountsConsent: View {
    let presentation: AppMilestoneWelcomePresentation
    let onAllow: () -> Void
    let onDecline: () -> Void

    var body: some View {
        switch presentation {
        case .none:
            EmptyView()
        case .notice:
            Text(String(localized: "Anonymous setup counts help improve GitSync.md. Turn off in Settings."))
                .font(TideFont.sans(12.5, relativeTo: .caption))
                .foregroundStyle(OnboardingPalette.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("onboarding.analytics.notice")
        case .prompt:
            // One compact row so the welcome keeps its layout: the question
            // (two lines at most) with two small inline text buttons beside it.
            HStack(alignment: .center, spacing: 12) {
                Text(String(localized: "Share anonymous setup counts to help improve GitSync.md?"))
                    .font(TideFont.sans(12.5, relativeTo: .caption))
                    .foregroundStyle(OnboardingPalette.muted)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("onboarding.analytics.prompt")
                consentButton(String(localized: "No thanks"), id: "onboarding.analytics.decline",
                              emphasized: false, action: onDecline)
                consentButton(String(localized: "Allow"), id: "onboarding.analytics.allow",
                              emphasized: true, action: onAllow)
            }
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .contain)
        }
    }

    /// A small inline text button. The visible row stays caption-height; the
    /// hit area extends past it so the target is still about 44 pt tall.
    private func consentButton(_ title: String, id: String, emphasized: Bool,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(TideFont.sans(13.5, emphasized ? .semibold : .medium, relativeTo: .caption))
                .foregroundStyle(emphasized ? Tide.heroText : Tide.heroMeta)
                .lineLimit(1)
                .fixedSize()
                .padding(.vertical, 6)
                .contentShape(Rectangle().inset(by: -10))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}

/// Fixed colors for the always-dark onboarding stage.
private enum OnboardingPalette {
    static let muted = Color(hex: 0x9C9CA3)
    static let localShades: [Color] = [Tide.heroAhead, Color(hex: 0x8A4523), Color(hex: 0x5A3220)]
    static let remoteShades: [Color] = [Tide.heroBehind, Color(hex: 0x3F52A0), Color(hex: 0x2A3566)]
}

/// Paper pill on the dark onboarding stage.
private struct OnboardingPrimaryButton: View {
    let title: String
    var imageName: String? = nil
    var isLoading = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if isLoading {
                    ProgressView().tint(Color(hex: 0x111113))
                } else if let imageName {
                    Image(imageName)
                        .resizable()
                        .renderingMode(.template)
                        .scaledToFit()
                        .frame(width: 20, height: 20)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(TideFont.sans(17, .semibold, relativeTo: .body))
            }
            .foregroundStyle(Color(hex: 0x111113))
            .frame(maxWidth: .infinity, minHeight: 58)
            .background(Capsule().fill(Tide.heroText))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isLoading)
    }
}

/// "this iPhone" and "GitHub" meeting at one sync point: fading local dots,
/// a ringed node, and fading remote rings on a hairline rail.
private struct OnboardingSyncIllustration: View {
    let symbol: String
    let local: Int
    let remote: Int

    private static let sizes: [CGFloat] = [14, 11, 8]

    var body: some View {
        ZStack {
            Rectangle().fill(Tide.heroLine).frame(height: 1)

            HStack {
                Text(String(localized: "this iPhone").forThisDevice)
                Spacer()
                Text(verbatim: "GitHub")
            }
            .font(TideFont.mono(11))
            .foregroundStyle(OnboardingPalette.muted)
            .offset(y: -28)

            HStack(spacing: 10) {
                ForEach((0..<min(local, 3)).reversed(), id: \.self) { i in
                    Circle().fill(OnboardingPalette.localShades[i])
                        .frame(width: Self.sizes[i], height: Self.sizes[i])
                }
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(Tide.heroText)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Tide.heroBg))
                    .overlay(Circle().strokeBorder(Tide.heroText, lineWidth: 2))
                    .padding(.horizontal, 6)
                ForEach(0..<min(remote, 3), id: \.self) { i in
                    Circle().strokeBorder(OnboardingPalette.remoteShades[i], lineWidth: 2)
                        .frame(width: Self.sizes[i], height: Self.sizes[i])
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 90, maxHeight: .infinity)
        .accessibilityElement()
        .accessibilityLabel(String(localized: "Notes on your phone and commits on GitHub meeting at one sync point"))
        .accessibilityAddTraits(.isImage)
    }
}
