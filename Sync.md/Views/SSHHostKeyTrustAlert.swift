import SwiftUI

/// The "Trust SSH Host?" prompt, shown by whichever modal host is on top.
///
/// Same ownership model as `AppErrorAlert`: modal hosts register while they
/// are visible, the topmost one owns the prompt, and the root owns it when
/// none is registered. A trust request often arrives while a sheet is being
/// dismissed (Check & clone starts the clone and closes the add-repo flow in
/// one step). An alert presented then is silently dropped by SwiftUI, so
/// ownership moving down as each host disappears is what presents it after
/// the dismissal.
///
/// Each request is presented on its own: when the owned request changes
/// (a new attempt, or a new owner), the binding goes false and then true
/// again, so a request that was lost earlier never blocks the next one.
private struct SSHHostKeyTrustAlert: ViewModifier {
    @Environment(AppState.self) private var state
    @State private var presenterID = UUID()
    @State private var presentedRequestID: UUID?
    var isRoot: Bool
    var isEnabled: Bool

    private var owns: Bool {
        isEnabled && (isRoot
            ? state.sshHostKeyTrustPresenters.isEmpty
            : state.sshHostKeyTrustPresenters.last == presenterID)
    }

    private var ownedRequestID: UUID? {
        owns ? state.pendingSSHHostKeyTrustRequest?.id : nil
    }

    func body(content: Content) -> some View {
        content
            .alert(
                state.pendingSSHHostKeyTrustRequest?.title ?? String(localized: "Trust SSH Host?"),
                isPresented: Binding(
                    get: { presentedRequestID != nil && presentedRequestID == ownedRequestID },
                    set: { _ in
                        // Do not clear the pending trust request from the
                        // alert's dismissal write-back. SwiftUI dismisses the
                        // alert before running the button action, so clearing
                        // here can make "Trust Host" a no-op. The explicit
                        // Cancel button handles rejection.
                    }
                )
            ) {
                Button(String(localized: "Cancel"), role: .cancel) {
                    state.cancelPendingSSHHostKeyTrust()
                }
                Button(state.pendingSSHHostKeyTrustRequest?.confirmButtonTitle ?? String(localized: "Trust Host")) {
                    Task { await state.trustPendingSSHHostKeyAndRetry() }
                }
            } message: {
                Text(state.pendingSSHHostKeyTrustRequest?.message ?? "")
            }
            .onChange(of: ownedRequestID, initial: true) { _, requestID in
                presentedRequestID = nil
                guard let requestID else { return }
                // Present in a later main-actor turn so the false → true
                // change reaches SwiftUI as a new presentation.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(50))
                    if ownedRequestID == requestID { presentedRequestID = requestID }
                }
            }
            .onAppear { register() }
            .onChange(of: isEnabled) { _, _ in register() }
            .onDisappear { state.sshHostKeyTrustPresenters.removeAll { $0 == presenterID } }
    }

    private func register() {
        guard !isRoot else { return }
        if !isEnabled {
            state.sshHostKeyTrustPresenters.removeAll { $0 == presenterID }
        } else if !state.sshHostKeyTrustPresenters.contains(presenterID) {
            state.sshHostKeyTrustPresenters.append(presenterID)
        }
    }
}

extension View {
    /// Hosts the SSH host-key trust prompt. Use `isRoot: true` once, on the
    /// app's root view; add it to every modal (sheet or cover) that can start
    /// a clone, pull or push.
    func sshHostKeyTrustAlert(isRoot: Bool = false, isEnabled: Bool = true) -> some View {
        modifier(SSHHostKeyTrustAlert(isRoot: isRoot, isEnabled: isEnabled))
    }
}
