import SwiftUI
import UniformTypeIdentifiers

struct SetupView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    private let milestones = AppMilestoneRecorder.shared

    /// Requests a return to the previous onboarding page. When non-`nil`, the
    /// account-choice step renders a back affordance so this view reads as
    /// the final page of the paged onboarding flow rather than a separate
    /// screen.
    private let onBack: (() -> Void)?

    /// - Parameters:
    ///   - onBack: Returns to the welcome screen from the account choices.
    ///   - startAtSaveLocation: Opens directly on the default-save-location
    ///     step (the user already signed in from the welcome screen).
    ///   - completedSignIn: How the user signed in before arriving here.
    init(
        onBack: (() -> Void)? = nil,
        startAtSaveLocation: Bool = false,
        completedSignIn: AppMilestoneSignInRoute? = nil
    ) {
        self.onBack = onBack
        _showSaveLocationStep = State(initialValue: startAtSaveLocation)
        _completedSignIn = State(initialValue: completedSignIn)
    }

    // PAT flow
    @State private var showPATFlow = false
    @State private var patToken = ""
    @State private var showPAT = false
    @State private var isSigningIn = false

    // Save location flow
    @State private var showSaveLocationStep = false
    @State private var showFolderPicker = false
    @State private var selectedFolderURL: URL? = nil
    /// A picked folder that is itself a vault, waiting for "Choose again" or
    /// "Use anyway".
    @State private var pickedVaultFolderURL: URL? = nil
    @State private var saveLocationError: String? = nil

    // Setup counts (docs/analytics/app-milestones.md)
    @State private var completedSignIn: AppMilestoneSignInRoute? = nil

    @FocusState private var patFocused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if showSaveLocationStep {
                        saveLocationStepView
                            .transition(.asymmetric(
                                insertion: .move(edge: .trailing).combined(with: .opacity),
                                removal: .move(edge: .leading).combined(with: .opacity)
                            ))
                    } else if showPATFlow {
                        patFlowView
                            .transition(.asymmetric(
                                insertion: .move(edge: .trailing).combined(with: .opacity),
                                removal: .move(edge: .leading).combined(with: .opacity)
                            ))
                    } else {
                        accountChoiceView
                            .transition(.asymmetric(
                                insertion: .move(edge: .leading).combined(with: .opacity),
                                removal: .move(edge: .trailing).combined(with: .opacity)
                            ))
                    }
                }
                .padding(.bottom, 40)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(Tide.paper.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .alert("Error", isPresented: Binding(
                get: { state.showError },
                set: { state.showError = $0 }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(state.lastError ?? String(localized: "Unknown error"))
            }
            .folderPicker(isPresented: $showFolderPicker) { url in
                handlePickedFolder(url)
            }
            .onAppear {
                milestones.recordStep(showSaveLocationStep ? .saveLocation : .otherWays)
            }
        }
    }

    // MARK: - Account choice

    private var accountChoiceView: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let onBack {
                AddVaultTopBar(onBack: onBack)
                    .padding(.top, 8)
            } else {
                Color.clear.frame(height: 52)
            }

            wordmark
                .padding(.horizontal, 20)
                .padding(.top, 8)

            AddVaultHeadline(
                title: String(localized: "Other ways"),
                muted: String(localized: "in."),
                subtitle: String(localized: "Use a GitHub token, or continue without GitHub for SSH keys, HTTPS tokens, GitLab, Gitea, Codeberg or your own server."),
                size: 38
            )
            .padding(.top, 18)

            signInOptions
                .padding(.top, 32)
        }
    }

    private var wordmark: some View {
        (Text(verbatim: "gitsync").foregroundStyle(Tide.ink)
            + Text(verbatim: ".md").foregroundStyle(Tide.behind))
            .font(TideFont.mono(13, .semibold, relativeTo: .headline))
            .accessibilityLabel("GitSync.md")
    }

    // MARK: - Sign In Options

    private var signInOptions: some View {
        // GitHub OAuth and the demo vault live on the welcome screen; these
        // are the remaining ways in.
        VStack(spacing: 10) {
            // GitHub without OAuth: a personal access token.
            BSecondaryButton(title: String(localized: "Personal Access Token"), icon: "key") {
                milestones.recordStep(.token)
                withAnimation(.easeInOut(duration: 0.25)) {
                    showPATFlow = true
                }
            }

            // Continue without GitHub for self-hosted, SSH, public, or local repos.
            BSecondaryButton(title: String(localized: "Continue without GitHub"), icon: "network") {
                completedSignIn = .noGitHub
                presentSaveLocationStep()
            }
            .e2eIdentifier("setup.continueWithoutGitHub")

            Text(String(localized: "Without GitHub: SSH, HTTPS tokens, any host, or local folders."))
                .font(TideFont.sans(13, relativeTo: .footnote))
                .foregroundStyle(Tide.inkFaint)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .padding(.top, 2)
        }
        .padding(.horizontal, Tide.gutter)
    }

    // MARK: - PAT Flow

    private var patFlowView: some View {
        VStack(alignment: .leading, spacing: 0) {
            AddVaultTopBar {
                withAnimation(.easeInOut(duration: 0.25)) { showPATFlow = false }
            }
            .padding(.top, 8)

            AddVaultHeadline(
                title: String(localized: "Personal access token"),
                subtitle: String(localized: "Paste a GitHub token with repo access. It is stored in the Keychain.")
            )
            .padding(.top, 6)

            VStack(alignment: .leading, spacing: 8) {
                AddVaultSectionLabel(title: String(localized: "Token"))

                HStack(spacing: 0) {
                    Group {
                        if showPAT {
                            TextField("ghp_...", text: $patToken)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                        } else {
                            SecureField("ghp_...", text: $patToken)
                        }
                    }
                    .focused($patFocused)
                    .font(TideFont.mono(15, .medium, relativeTo: .body))
                    .foregroundStyle(Tide.ink)
                    .accessibilityLabel(String(localized: "Personal access token"))

                    Button { showPAT.toggle() } label: {
                        Image(systemName: showPAT ? "eye.slash" : "eye")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(Tide.inkMid)
                            // Icon-only toggle: 44x44pt hit target.
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showPAT ? String(localized: "Hide Token") : String(localized: "Show Token"))
                }
                .padding(.trailing, -10)
                .addVaultFieldChrome(focused: patFocused)
                .padding(.horizontal, Tide.gutter)

                Link(destination: URL(string: "https://github.com/settings/tokens/new?scopes=repo,user:email&description=GitSync.md")!) {
                    HStack(spacing: 5) {
                        Text(String(localized: "Create a PAT on GitHub"))
                            .font(TideFont.sans(14, .medium, relativeTo: .subheadline))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 11, weight: .semibold))
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(Tide.behind)
                    // 44x44pt hit target, text stays compact.
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .padding(.horizontal, 20)
            }
            .padding(.top, 22)

            // Sign in button
            BPrimaryButton(
                title: isSigningIn ? String(localized: "Signing in…") : String(localized: "Sign In"),
                isLoading: isSigningIn,
                isDisabled: patToken.trimmingCharacters(in: .whitespaces).isEmpty,
                icon: isSigningIn ? nil : "arrow.right"
            ) {
                isSigningIn = true
                Task {
                    await state.signInWithPAT(token: patToken)
                    isSigningIn = false
                    if state.isSignedIn {
                        completedSignIn = .token
                        milestones.record(.tokenSignIn, "succeeded")
                        presentSaveLocationStep()
                    } else {
                        milestones.record(.tokenSignIn, "failed")
                    }
                }
            }
            .padding(.horizontal, Tide.gutter)
            .padding(.top, 18)
        }
    }

    // MARK: - Save Location Step

    private func presentSaveLocationStep() {
        milestones.recordStep(.saveLocation)
        withAnimation(.easeInOut(duration: 0.3)) {
            showSaveLocationStep = true
        }
    }

    /// A folder that holds `.obsidian` is a vault, not the folder vaults live
    /// in: explain that instead of silently accepting it.
    private func handlePickedFolder(_ url: URL) {
        saveLocationError = nil
        withAnimation(.easeInOut(duration: 0.2)) {
            if CloneDestination.isVaultFolder(url) {
                pickedVaultFolderURL = url
            } else {
                pickedVaultFolderURL = nil
                selectedFolderURL = url
            }
        }
    }

    private func finishOnboarding() {
        if let url = selectedFolderURL {
            guard state.setDefaultSaveLocation(url) else {
                saveLocationError = String(localized: "GitSync.md couldn’t save access to this folder. Choose it again, or keep notes in GitSync.md.")
                selectedFolderURL = nil
                return
            }
            milestones.record(.saveLocation, "custom")
        } else {
            milestones.record(.saveLocation, "default")
        }
        let route = completedSignIn ?? (state.isSignedIn ? .github : .noGitHub)
        milestones.record(.onboardingDone, route.rawValue)
        Task { await milestones.flush() }
        state.hasSeenOnboarding = true
        state.hasCompletedOnboarding = true
        state.saveGlobalSettings()
        // No-op when this view is embedded in ContentView's root hierarchy
        // (the flag change above swaps in RepoListView); dismisses the
        // fullScreenCover when onboarding was replayed from App Settings.
        dismiss()
    }

    private var saveLocationStepView: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                wordmark
                Spacer()
                if state.isSignedIn && !state.gitHubUsername.isEmpty {
                    Text(verbatim: "@\(state.gitHubUsername)")
                        .font(TideFont.mono(12, relativeTo: .caption))
                        .foregroundStyle(Tide.inkMid)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 60)

            AddVaultHeadline(
                title: String(localized: "Where do your notes live?"),
                subtitle: String(localized: "Using Obsidian? Choose its folder so your vault shows up there."),
                size: 38
            )
            .e2eIdentifier("setup.heading")
            .padding(.top, 18)

            saveLocationBody
                .padding(.top, 24)
        }
    }

    @ViewBuilder private var saveLocationBody: some View {
        if let vaultURL = pickedVaultFolderURL {
            vaultFolderPickedBody(vaultURL)
        } else if let url = selectedFolderURL {
            pickedFolderBody(url)
        } else {
            noFolderBody
        }
    }

    private var noFolderBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(String(localized: "On My iPhone › Obsidian. Pick the Obsidian folder itself, not a vault inside it.").forThisDevice)
                .font(TideFont.sans(13, relativeTo: .footnote))
                .foregroundStyle(Tide.inkMid)
                .fixedSize(horizontal: false, vertical: true)
                .e2eIdentifier("setup.hint")
                .padding(.horizontal, Tide.gutter)

            if let saveLocationError {
                TideInlineWarning(text: saveLocationError)
                    .padding(.horizontal, Tide.gutter)
                    .padding(.top, 10)
            }

            VStack(spacing: 10) {
                BPrimaryButton(
                    title: String(localized: "Choose Obsidian folder"),
                    icon: "folder.badge.plus"
                ) { showFolderPicker = true }
                .e2eIdentifier("setup.chooseObsidianFolder")

                keepInAppButton
            }
            .padding(.horizontal, Tide.gutter)
            .padding(.top, 14)

            Text(String(localized: "No Obsidian folder? Open Obsidian, create a vault with iCloud off, then come back."))
                .font(TideFont.sans(13, relativeTo: .footnote))
                .foregroundStyle(Tide.inkFaint)
                .fixedSize(horizontal: false, vertical: true)
                .e2eIdentifier("setup.helpLine")
                .padding(.horizontal, Tide.gutter)
                .padding(.top, 14)
        }
    }

    private var keepInAppButton: some View {
        Button {
            finishOnboarding()
        } label: {
            Text(String(localized: "Keep in GitSync.md"))
                .font(TideFont.sans(15, .medium, relativeTo: .body))
                .foregroundStyle(Tide.ink)
                .frame(maxWidth: .infinity, minHeight: 54)
                .background(Capsule().strokeBorder(Color.brutalBorderSoft, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .e2eIdentifier("setup.keepInApp")
    }

    private func pickedFolderBody(_ url: URL) -> some View {
        let destination = CloneDestination.classify(parent: url)
        return VStack(alignment: .leading, spacing: 0) {
            AddVaultCard {
                HStack(spacing: 14) {
                    AddVaultIconTile(systemImage: "folder", size: 40)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: destination.label)
                            .font(TideFont.sans(16, .semibold, relativeTo: .body))
                            .foregroundStyle(Tide.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .e2eIdentifier("setup.destinationLabel")
                        Text(verbatim: url.path)
                            .font(TideFont.mono(11))
                            .foregroundStyle(Tide.inkFaint)
                            .lineLimit(2)
                            .truncationMode(.middle)
                        if destination.kind == .obsidian {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(Tide.synced)
                                    .accessibilityHidden(true)
                                Text(String(localized: "Your vaults will show up in Obsidian."))
                                    .font(TideFont.sans(13, .medium, relativeTo: .footnote))
                                    .foregroundStyle(Tide.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.top, 2)
                            .e2eIdentifier("setup.obsidianConfirmation")
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 14)
                .accessibilityElement(children: .combine)
            }

            VStack(spacing: 10) {
                BPrimaryButton(title: String(localized: "Continue")) { finishOnboarding() }
                    .e2eIdentifier("setup.continue")
                chooseAgainButton
            }
            .padding(.horizontal, Tide.gutter)
            .padding(.top, 24)
        }
    }

    private func vaultFolderPickedBody(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            AddVaultCard {
                HStack(alignment: .top, spacing: 14) {
                    AddVaultIconTile(systemImage: "exclamationmark.circle", size: 40)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(String(localized: "“\(url.lastPathComponent)” is a vault, not Obsidian’s folder."))
                            .font(TideFont.sans(16, .semibold, relativeTo: .body))
                            .foregroundStyle(Tide.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .e2eIdentifier("setup.vaultExplanation")
                        Text(String(localized: "It already holds an .obsidian folder. Obsidian lists vaults that sit inside its own folder, so choose that folder instead."))
                            .font(TideFont.sans(13, relativeTo: .footnote))
                            .foregroundStyle(Tide.inkMid)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 14)
                .accessibilityElement(children: .combine)
            }

            VStack(spacing: 10) {
                BPrimaryButton(title: String(localized: "Choose again")) {
                    showFolderPicker = true
                }
                .e2eIdentifier("setup.chooseAgain")
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        selectedFolderURL = url
                        pickedVaultFolderURL = nil
                    }
                } label: {
                    Text(String(localized: "Use anyway"))
                        .font(TideFont.sans(15, .medium, relativeTo: .body))
                        .foregroundStyle(Tide.ink)
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .background(Capsule().strokeBorder(Color.brutalBorderSoft, lineWidth: 1))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .e2eIdentifier("setup.useAnyway")
            }
            .padding(.horizontal, Tide.gutter)
            .padding(.top, 24)
        }
    }

    private var chooseAgainButton: some View {
        Button {
            showFolderPicker = true
        } label: {
            Text(String(localized: "Choose again"))
                .font(TideFont.sans(15, .medium, relativeTo: .body))
                .foregroundStyle(Tide.ink)
                .frame(maxWidth: .infinity, minHeight: 54)
                .background(Capsule().strokeBorder(Color.brutalBorderSoft, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .e2eIdentifier("setup.chooseAnother")
    }
}
