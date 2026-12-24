import SwiftUI

/// "Reset branch to here" / "Reset to remote" sheet. Soft and mixed keep the
/// person's work; hard needs an explicit, plain-language warning of what is
/// lost and offers a stash first. Resetting commits that are already on the
/// remote gets its own warning.
struct ResetBranchModal: View {
    @Environment(AppState.self) private var state

    let repoID: UUID
    /// nil resets to the remote-tracking branch (always hard).
    let targetOID: String?
    /// Short description of the target: a commit's short SHA or "origin/main".
    let targetLabel: String
    let onFinished: () -> Void
    let onCancel: () -> Void

    @AppStorage("reset.stashCopyFirst") private var stashFirst = true
    @State private var mode: GitResetMode = .mixed
    @State private var preview: LocalGitService.ResetPreview?
    @State private var working = false

    private var toRemote: Bool { targetOID == nil }
    private var effectiveMode: GitResetMode { toRemote ? .hard : mode }

    private var headline: String {
        toRemote
            ? String(localized: "Make this branch match \(targetLabel)?")
            : String(localized: "Reset branch to \(targetLabel)?")
    }

    private var droppedText: String? {
        guard let preview, preview.droppedCommitCount > 0 else { return nil }
        let n = preview.droppedCommitCount
        return n == 1
            ? String(localized: "1 commit after this point is removed from the branch.")
            : String(localized: "\(n) commits after this point are removed from the branch.")
    }

    var body: some View {
        TideModalSheet(onDismiss: { if !working { onCancel() } }) {
            TideModalIcon(systemImage: "arrow.counterclockwise")

            Text(headline)
                .tideDisplay(26)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 16)
                .accessibilityAddTraits(.isHeader)

            if toRemote {
                Text(String(localized: "Your local commits and uncommitted edits on this branch are thrown away, and it is set to the last fetched copy of \(targetLabel)."))
                    .font(TideFont.sans(15, relativeTo: .subheadline))
                    .foregroundStyle(Tide.inkMid)
                    .padding(.top, 8)
            } else {
                VStack(spacing: 8) {
                    ForEach(GitResetMode.allCases) { option in modeRow(option) }
                }
                .padding(.top, 14)
            }

            if let droppedText {
                Text(droppedText)
                    .font(TideFont.sans(14, .medium, relativeTo: .footnote))
                    .foregroundStyle(Tide.inkMid)
                    .padding(.top, 12)
            }
            if preview?.dropsPushedCommits == true {
                Text(String(localized: "Some of these commits are already on the remote. Your branch will no longer match it, and the remote still has them."))
                    .font(TideFont.sans(14, .semibold, relativeTo: .footnote))
                    .foregroundStyle(Tide.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
            }
            if effectiveMode == .hard {
                Text(String(localized: "Uncommitted edits to tracked files, staged or not, are lost from this device. Commits removed from the branch can only be found again through the reflog."))
                    .font(TideFont.sans(14, .semibold, relativeTo: .footnote))
                    .foregroundStyle(Tide.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                Toggle(isOn: $stashFirst) {
                    Text(String(localized: "Stash my uncommitted edits first"))
                        .font(TideFont.sans(15, .medium, relativeTo: .subheadline))
                        .foregroundStyle(Tide.ink)
                }
                .tint(Tide.synced)
                .padding(.top, 10)
                .e2eIdentifier("reset.stashToggle")
            }

            VStack(spacing: 8) {
                Group {
                    if effectiveMode == .hard {
                        BDestructiveButton(title: confirmTitle, isLoading: working, action: confirm)
                    } else {
                        BPrimaryButton(title: confirmTitle, isLoading: working, action: confirm)
                    }
                }
                .e2eIdentifier("reset.confirm")
                BGhostButton(title: String(localized: "Cancel"), role: .cancel, action: onCancel)
                    .frame(maxWidth: .infinity)
                    .disabled(working)
                    .e2eIdentifier("reset.cancel")
            }
            .padding(.top, 18)
        }
        .task(id: targetOID) {
            if let targetOID { preview = await state.resetPreview(repoID: repoID, to: targetOID) }
        }
    }

    private var confirmTitle: String {
        switch effectiveMode {
        case .soft: String(localized: "Reset, keep changes staged")
        case .mixed: String(localized: "Reset, keep changes unstaged")
        case .hard: String(localized: "Reset and discard everything")
        }
    }

    private func confirm() {
        working = true
        Task {
            let ok = await state.resetBranch(repoID: repoID, to: targetOID, mode: effectiveMode, stashFirst: stashFirst)
            working = false
            if ok { onFinished() }
        }
    }

    private func modeRow(_ option: GitResetMode) -> some View {
        let (title, detail): (String, String) = switch option {
        case .soft: (String(localized: "Keep changes staged"),
                     String(localized: "Soft: the files stay as they are and the removed commits' changes are staged, ready to commit again."))
        case .mixed: (String(localized: "Keep changes unstaged"),
                      String(localized: "Mixed: the files stay as they are, with nothing staged."))
        case .hard: (String(localized: "Discard everything"),
                     String(localized: "Hard: files go back to exactly how they were at this commit. Edits are lost."))
        }
        return Button { mode = option } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: mode == option ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(option == .hard ? Tide.danger : Tide.ink)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(TideFont.sans(15, .semibold, relativeTo: .subheadline)).foregroundStyle(Tide.ink)
                    Text(detail).font(TideFont.sans(13, relativeTo: .footnote)).foregroundStyle(Tide.inkMid)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Tide.card))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(mode == option ? .isSelected : [])
        .e2eIdentifier("reset.mode.\(option.rawValue)")
    }
}
