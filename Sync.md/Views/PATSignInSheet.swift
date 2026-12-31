import SwiftUI

/// Token entry for signing in with a GitHub personal access token after
/// onboarding: expired-sign-in recovery, signed-out state and "Add GitHub
/// Account". Validation happens in `onSubmit` (see `AppState.signInWithPAT`);
/// a failure is shown inline so the token can be fixed and retried.
struct PATSignInSheet: View {
    var title: String = String(localized: "Use a Personal Access Token")
    var onSubmit: (String) async -> GitHubSignInResult

    @Environment(\.dismiss) private var dismiss
    @State private var token = ""
    @State private var showToken = false
    @State private var isSigningIn = false
    @State private var errorMessage: String?
    @FocusState private var focused: Bool

    private var trimmedToken: String { token.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Group {
                            if showToken {
                                TextField("ghp_...", text: $token)
                                    .autocorrectionDisabled()
                                    .textInputAutocapitalization(.never)
                            } else {
                                SecureField("ghp_...", text: $token)
                            }
                        }
                        .focused($focused)
                        .font(.system(.body, design: .monospaced))
                        .accessibilityLabel(String(localized: "Personal access token"))
                        .accessibilityIdentifier("patSignIn.token")

                        Button { showToken.toggle() } label: {
                            Image(systemName: showToken ? "eye.slash" : "eye")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(showToken ? String(localized: "Hide Token") : String(localized: "Show Token"))
                    }
                } header: {
                    Text(String(localized: "Token"))
                } footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        if let errorMessage {
                            Text(errorMessage)
                                .foregroundStyle(Tide.danger)
                                .accessibilityIdentifier("patSignIn.error")
                        }
                        Link(String(localized: "Create a PAT on GitHub"),
                             destination: URL(string: "https://github.com/settings/tokens/new?scopes=repo,user:email&description=GitSync.md")!)
                    }
                }

                Section {
                    Button {
                        submit()
                    } label: {
                        HStack {
                            if isSigningIn { ProgressView() }
                            Text(isSigningIn ? String(localized: "Signing in…") : String(localized: "Sign In"))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(trimmedToken.isEmpty || isSigningIn)
                    .e2eIdentifier("patSignIn.submit")
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) { dismiss() }
                        .e2eIdentifier("patSignIn.cancel")
                        .disabled(isSigningIn)
                }
            }
            .onAppear { focused = true }
        }
    }

    private func submit() {
        guard !trimmedToken.isEmpty, !isSigningIn else { return }
        isSigningIn = true
        errorMessage = nil
        Task {
            let result = await onSubmit(trimmedToken)
            isSigningIn = false
            switch result {
            case .signedIn: dismiss()
            case .cancelled: break
            case .failed(let message): errorMessage = message
            }
        }
    }
}
