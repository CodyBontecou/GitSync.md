import SwiftUI

// MARK: - Navigation Destination

struct ConflictEditorDestination: Hashable {
    let repoID: UUID
    let path: String
}

// MARK: - View

struct ConflictEditorView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    let repoID: UUID
    /// The conflicted file on screen; ↑/↓ step through the others in place.
    @State private var path: String

    @State private var detail: ConflictFileDetail?
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var resultText: String = ""
    @State private var keepPath: String
    @State private var showResolveConfirm = false
    @State private var showResolved = false
    @State private var showManualEditor = false
    /// diff3 split of the file: stable runs plus the hunks both sides edited.
    @State private var chunks: [TideTextDiff.Chunk] = []
    @State private var choices: [Int: TideTextDiff.Choice] = [:]
    @State private var remoteCommit: GitCommitSummary?
    @State private var localModified: Date?
    @State private var showAbortConfirm = false
    @State private var isResolving = false

    private var hunks: [TideTextDiff.ConflictHunk] {
        chunks.compactMap { if case .conflict(let hunk) = $0 { return hunk } else { return nil } }
    }
    /// Section-by-section resolution is available.
    private var usesHunks: Bool { !hunks.isEmpty }
    private var allHunksChosen: Bool { hunks.allSatisfy { choices[$0.id] != nil } }
    private var remoteLabel: String { state.remoteHostLabel(repoID: repoID) }
    private var sessionKind: ConflictSessionKind { state.conflictSessionByRepo[repoID]?.kind ?? .none }

    init(repoID: UUID, path: String) {
        self.repoID = repoID
        self._path = State(initialValue: path)
        self._keepPath = State(initialValue: path)
    }

    private enum Side { case ours, theirs }

    private var oursText: String { detail?.ours?.content.flatMap { String(data: $0, encoding: .utf8) } ?? "" }
    private var theirsText: String { detail?.theirs?.content.flatMap { String(data: $0, encoding: .utf8) } ?? "" }
    private var oursIsBinary: Bool { detail?.ours?.isBinary ?? false }
    private var theirsIsBinary: Bool { detail?.theirs?.isBinary ?? false }

    /// A sync, or this file's own resolution, is running: nothing that changes the result may be tapped.
    private var isBusy: Bool { state.isSyncing || isResolving }

    private var canResolve: Bool {
        guard let detail else { return false }
        if oursIsBinary || theirsIsBinary { return false }
        if usesHunks && !showManualEditor && !allHunksChosen { return false }
        if detail.isRenameRename {
            return !keepPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return true
    }

    /// Which version the current result matches, if either.
    private var selectedSide: Side? {
        if resultText == oursText { return .ours }
        if resultText == theirsText { return .theirs }
        return nil
    }

    /// Position of this file among the vault's conflicted paths ("1 of 2").
    private var conflictedPaths: [String] {
        (state.statusEntriesByRepo[repoID] ?? []).filter(\.isConflicted).map(\.path)
    }

    private var conflictPosition: (index: Int, total: Int)? {
        let conflicted = conflictedPaths
        guard let i = conflicted.firstIndex(of: path) else { return nil }
        return (i + 1, conflicted.count)
    }

    /// Moves to the previous (-1) or next (+1) conflicted file, wrapping around.
    private func step(_ offset: Int) {
        let conflicted = conflictedPaths
        guard !isResolving, conflicted.count > 1, let i = conflicted.firstIndex(of: path) else { return }
        open(conflicted[(i + offset + conflicted.count) % conflicted.count])
    }

    private func open(_ next: String) {
        detail = nil
        chunks = []
        choices = [:]
        resultText = ""
        loadError = nil
        showResolved = false
        showManualEditor = false
        showResolveConfirm = false
        isLoading = true
        keepPath = next
        path = next
    }

    /// Board "DuoConflict": one choice for every section of the file.
    private func chooseAll(_ choice: TideTextDiff.Choice) {
        for hunk in hunks { choices[hunk.id] = choice }
        resultText = assembledText
        if canResolve { showResolveConfirm = true }
    }

    var body: some View {
        ZStack {
            Tide.paper.ignoresSafeArea()

            if isLoading {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(Tide.ink)
            } else if let error = loadError {
                BEmptyState(
                    title: String(localized: "Could not load conflict"),
                    subtitle: error
                )
            } else if showResolved || detail == nil {
                BEmptyState(
                    title: String(localized: "Conflict resolved"),
                    subtitle: String(localized: "All edits for this path have been staged.")
                )
            } else if let detail {
                editorBody(detail: detail)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 10) {
                    if let pos = conflictPosition, pos.total > 1 {
                        Button { step(-1) } label: {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 14, weight: .semibold))
                                .frame(width: 32, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "Previous conflict"))
                    }
                    progressDashes
                    if let pos = conflictPosition, pos.total > 1 {
                        Button { step(1) } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 14, weight: .semibold))
                                .frame(width: 32, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "Next conflict"))
                    }
                }
                .foregroundStyle(Tide.ink)
            }
            ToolbarItem(placement: .topBarTrailing) {
                if sessionKind == .merge || sessionKind == .rebase {
                    Button {
                        showAbortConfirm = true
                    } label: {
                        Text(String(localized: "Abort"))
                            .font(TideFont.sans(15, .medium, relativeTo: .subheadline))
                            .foregroundStyle(Tide.inkMid)
                            .padding(.horizontal, 6)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                    .e2eIdentifier("conflict.abort")
                    .accessibilityHint(sessionKind == .rebase
                        ? String(localized: "Stops the rebase and puts your branch back")
                        : String(localized: "Stops the merge and puts your branch back"))
                }
            }
        }
        // Finishing the file is the primary action once a version is chosen.
        .safeAreaInset(edge: .bottom) {
            // Wide layouts (iPad, iPhone Duo open): one bar decides the whole file.
            if horizontalSizeClass == .regular, usesHunks, !showManualEditor, !showResolved,
               !showResolveConfirm, detail != nil, !canResolve {
                wholeFileChoiceBar
            }
            if canResolve, !showResolved, !showResolveConfirm, detail != nil {
                Button {
                    showResolveConfirm = true
                } label: {
                    HStack(spacing: 10) {
                        if isResolving {
                            ProgressView()
                                .progressViewStyle(.circular)
                                .tint(Tide.paper)
                        }
                        Text(isResolving ? String(localized: "Resolving…") : String(localized: "Resolve"))
                    }
                    .font(TideFont.button)
                    .foregroundStyle(Tide.paper)
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(Capsule().fill(Tide.ink))
                    .opacity(isResolving ? 0.7 : 1)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
                .accessibilityLabel(isResolving ? String(localized: "Resolving conflict") : String(localized: "Resolve"))
                .e2eIdentifier(isResolving ? "conflict.resolve.busy" : "conflict.resolve")
                .padding(.horizontal, Tide.gutter)
                .padding(.bottom, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .confirmationDialog(
            sessionKind == .rebase ? String(localized: "Abort the rebase?") : String(localized: "Abort the merge?"),
            isPresented: $showAbortConfirm,
            titleVisibility: .visible
        ) {
            Button(sessionKind == .rebase ? String(localized: "Abort rebase") : String(localized: "Abort merge"), role: .destructive) {
                Task { await performAbort() }
            }
            Button(String(localized: "Keep resolving"), role: .cancel) {}
        } message: {
            Text(String(localized: "Every file goes back to how it was before the remote changes came in. Nothing is lost on the remote."))
        }
        .task(id: path) { await loadDetail() }
        .overlay {
            if showResolveConfirm, let detail {
                BConfirmModal(
                    title: String(localized: "Mark as resolved?"),
                    message: confirmMessage(for: detail),
                    confirmLabel: String(localized: "Resolve"),
                    isDestructive: false,
                    confirmIdentifier: "conflict.confirm",
                    onConfirm: {
                        showResolveConfirm = false
                        Task { await performResolve(detail: detail) }
                    },
                    onCancel: { showResolveConfirm = false }
                )
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeOut(duration: 0.15), value: showResolveConfirm)
    }

    /// One dash per conflicted file, the current one in ink.
    @ViewBuilder
    private var progressDashes: some View {
        if let pos = conflictPosition, pos.total > 1 {
            HStack(spacing: 5) {
                ForEach(1...min(pos.total, 8), id: \.self) { i in
                    Capsule()
                        .fill(i == pos.index ? Tide.ink : Color.brutalBorderSoft)
                        .frame(width: 22, height: 4)
                }
            }
            .accessibilityElement()
            .accessibilityLabel(String(localized: "Conflict \(pos.index) of \(pos.total)"))
        } else {
            Text(String(localized: "Resolve conflict"))
                .font(TideFont.sans(15, .semibold, relativeTo: .headline))
                .foregroundStyle(Tide.ink)
        }
    }

    @ViewBuilder
    private func editorBody(detail: ConflictFileDetail) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header(detail: detail)
                    .padding(.horizontal, 4)
                    .padding(.top, 8)

                VStack(spacing: 10) {
                    if detail.isRenameRename {
                        renamePicker(detail: detail)
                    }

                    if oursIsBinary || theirsIsBinary {
                        binaryNotice
                    } else if usesHunks {
                        ForEach(hunks) { hunk in
                            hunkSection(hunk, detail: detail)
                        }
                        if !showManualEditor {
                            outlinePill(String(localized: "Edit by hand")) {
                                guard !showManualEditor else { return }
                                resultText = assembledText
                                showManualEditor = true
                            }
                            .padding(.top, 4)
                            .e2eIdentifier("conflict.edit-by-hand")
                        }
                        if showManualEditor {
                            resultEditor
                                .padding(.top, 4)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    } else {
                        // Side by side when there's room (iPad, iPhone Duo open).
                        let cards = horizontalSizeClass == .regular
                            ? AnyLayout(HStackLayout(alignment: .top, spacing: 12))
                            : AnyLayout(VStackLayout(spacing: 10))
                        cards {
                            versionCard(.ours, detail: detail)
                            versionCard(.theirs, detail: detail)
                        }
                        if !showManualEditor {
                            secondaryActions(detail: detail)
                                .padding(.top, 4)
                        }
                        if showManualEditor {
                            resultEditor
                                .padding(.top, 4)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                }
                .padding(.top, 18)
            }
            .padding(.horizontal, Tide.gutter)
            .padding(.bottom, 40)
            .animation(.easeOut(duration: 0.2), value: showManualEditor)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    // MARK: - Header

    private func header(detail: ConflictFileDetail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if let pos = conflictPosition {
                    Text(String(localized: "Conflict \(pos.index) of \(pos.total)") + " · " + path)
                } else {
                    Text(conflictKindLabel(detail) + " · " + path)
                }
            }
            .font(TideFont.mono(11.5))
            .foregroundStyle(Tide.ahead)
            .lineLimit(2)
            .truncationMode(.middle)

            Text(headline(for: detail))
                .tideDisplay(30)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            Text(String(localized: "Pick the version to keep, or keep both and tidy up after."))
                .font(TideFont.sans(14, relativeTo: .subheadline))
                .foregroundStyle(Tide.inkMid)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func headline(for detail: ConflictFileDetail) -> String {
        if detail.isRenameRename { return String(localized: "Renamed two different ways.") }
        if usesHunks && !oursIsBinary && !theirsIsBinary {
            if hunks.count == 1 {
                if let heading = hunks[0].heading {
                    return String(localized: "Both sides edited “\(TideTextDiff.headingTitle(heading))”.")
                }
                return String(localized: "Both sides edited the same lines.")
            }
            return String(localized: "Both sides edited \(hunks.count) sections.")
        }
        if detail.isDeleteModify { return String(localized: "Deleted on one side, edited on the other.") }
        if detail.ancestor == nil { return String(localized: "Added on both sides.") }
        return String(localized: "Both sides edited this file.")
    }

    // MARK: - Version cards

    private func versionCard(_ side: Side, detail: ConflictFileDetail) -> some View {
        let isOurs = side == .ours
        let fileSide = isOurs ? detail.ours : detail.theirs
        let text = isOurs ? oursText : theirsText
        let tint = isOurs ? Tide.ahead : Tide.behind
        let selected = selectedSide == side

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Group {
                    if isOurs {
                        Circle().fill(tint)
                    } else {
                        Circle().strokeBorder(tint, lineWidth: 2)
                    }
                }
                .frame(width: 9, height: 9)
                .accessibilityHidden(true)

                Text(isOurs ? String(localized: "This iPhone").forThisDevice : remoteLabel)
                    .font(TideFont.sans(14, .semibold, relativeTo: .subheadline))
                    .foregroundStyle(Tide.ink)
                Spacer(minLength: 8)
                Text(detail.isRenameRename || fileSide == nil
                     ? sideMeta(fileSide, text: text, detail: detail)
                     : timeMeta(isOurs ? .ours : .theirs))
                    .font(TideFont.mono(11))
                    .foregroundStyle(Tide.inkFaint)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            ScrollView {
                Text(previewText(fileSide, text: text))
                    .font(TideFont.mono(12.5, relativeTo: .footnote))
                    .foregroundStyle(fileSide == nil || text.isEmpty ? Tide.inkFaint : Tide.ink)
                    .lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 200)
            .fixedSize(horizontal: false, vertical: true)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tint.opacity(0.07)))

            Button {
                resultText = text
                if canResolve { showResolveConfirm = true }
            } label: {
                HStack(spacing: 8) {
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .bold))
                            .accessibilityHidden(true)
                    }
                    Text(String(localized: "Keep this version"))
                        .font(TideFont.sans(15, .semibold))
                }
                .foregroundStyle(selected ? Tide.paper : Tide.ink)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(
                    Capsule().fill(selected ? Tide.ink : Color.clear)
                )
                .overlay(
                    Capsule().strokeBorder(selected ? Color.clear : Color.brutalBorderSoft, lineWidth: 1)
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isBusy || showManualEditor)
            .accessibilityLabel(isOurs
                ? String(localized: "Keep this iPhone's version").forThisDevice
                : String(localized: "Keep the remote version"))
            .e2eIdentifier(isOurs ? "conflict.keep.ours" : "conflict.keep.theirs")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Tide.radiusCard, style: .continuous).fill(Tide.card))
        .overlay(
            RoundedRectangle(cornerRadius: Tide.radiusCard, style: .continuous)
                .strokeBorder(selected ? Tide.ink : Color.clear, lineWidth: 2)
        )
    }

    /// Right-hand meta: the side's path for rename conflicts, else its size.
    private func sideMeta(_ side: ConflictFileSide?, text: String, detail: ConflictFileDetail) -> String {
        guard let side else { return String(localized: "deleted") }
        if detail.isRenameRename { return side.path }
        let lines = text.isEmpty ? 0 : text.components(separatedBy: "\n").count
        return lines == 1 ? String(localized: "1 line") : String(localized: "\(lines) lines")
    }

    private func previewText(_ side: ConflictFileSide?, text: String) -> String {
        if side == nil { return String(localized: "(deleted on this side)") }
        return text.isEmpty ? String(localized: "(empty)") : text
    }

    /// "edited 40m ago" for this iPhone, "from Cody · 14m ago" for the remote.
    private func timeMeta(_ side: Side) -> String {
        switch side {
        case .ours:
            guard let localModified else { return String(localized: "your version") }
            return String(localized: "edited \(relativeTime(localModified))")
        case .theirs:
            guard let remoteCommit else { return String(localized: "remote version") }
            let who = remoteCommit.authorName.isEmpty ? remoteCommit.shortOID : remoteCommit.authorName
            return String(localized: "from \(who)") + " · " + relativeTime(remoteCommit.authoredDate)
        }
    }

    private func relativeTime(_ date: Date) -> String {
        if date.timeIntervalSinceNow > -60 { return String(localized: "just now") }
        let fmt = RelativeDateTimeFormatter()
        fmt.unitsStyle = .abbreviated
        return fmt.localizedString(for: date, relativeTo: Date())
    }

    // MARK: - Hunks

    /// One conflicting section: both versions of just those lines, words
    /// that differ highlighted, and a per-section choice.
    private func hunkSection(_ hunk: TideTextDiff.ConflictHunk, detail: ConflictFileDetail) -> some View {
        let runs = TideTextDiff.blockRuns(old: hunk.theirs, new: hunk.ours)
        let choice = choices[hunk.id]
        return VStack(alignment: .leading, spacing: 10) {
            if hunks.count > 1 {
                HStack(spacing: 6) {
                    TideSectionLabel(title: String(localized: "Section \(hunk.id + 1) of \(hunks.count)"))
                    if let heading = hunk.heading {
                        Text("· " + TideTextDiff.headingTitle(heading))
                            .font(TideFont.section)
                            .foregroundStyle(Tide.inkFaint)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(String(localized: "line \(hunk.oursStartLine)"))
                        .font(TideFont.section)
                        .foregroundStyle(Tide.inkFaint)
                }
                .padding(.horizontal, 4)
                .padding(.top, hunk.id == 0 ? 0 : 8)
            }
            // Regular width (iPad, iPhone Duo open): the two versions sit side by side.
            let cards = horizontalSizeClass == .regular
                ? AnyLayout(HStackLayout(alignment: .top, spacing: 12))
                : AnyLayout(VStackLayout(spacing: 10))
            cards {
                hunkCard(.ours, hunk: hunk, runs: runs.new, selected: choice == .ours)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                hunkCard(.theirs, hunk: hunk, runs: runs.old, selected: choice == .theirs)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            outlinePill(choice == .both ? String(localized: "✓ Keeping both") : String(localized: "Keep both")) {
                choose(.both, for: hunk)
            }
            .disabled(showManualEditor || isBusy)
            .e2eIdentifier("conflict.keep.both")
        }
    }

    private func hunkCard(_ side: Side, hunk: TideTextDiff.ConflictHunk, runs: [(String, Bool)], selected: Bool) -> some View {
        let isOurs = side == .ours
        let tint = isOurs ? Tide.ahead : Tide.behind
        let lines = isOurs ? hunk.ours : hunk.theirs
        // Show the section heading above the hunk when it isn't part of it.
        let context = hunk.heading.flatMap { lines.contains($0) ? nil : $0 }

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Group {
                    if isOurs { Circle().fill(tint) } else { Circle().strokeBorder(tint, lineWidth: 2) }
                }
                .frame(width: 9, height: 9)
                .accessibilityHidden(true)
                Text(isOurs ? String(localized: "This iPhone").forThisDevice : remoteLabel)
                    .font(TideFont.sans(14, .semibold, relativeTo: .subheadline))
                    .foregroundStyle(Tide.ink)
                Spacer(minLength: 8)
                Text(timeMeta(side))
                    .font(TideFont.mono(11))
                    .foregroundStyle(Tide.inkFaint)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Group {
                if lines.isEmpty {
                    Text(isOurs ? String(localized: "(removed on this iPhone)").forThisDevice : String(localized: "(removed on \(remoteLabel))"))
                        .foregroundStyle(Tide.inkFaint)
                } else {
                    (context.map { Text($0 + "\n").foregroundColor(Tide.inkMid) } ?? Text(""))
                        + Text(highlighted(runs, tint: tint))
                }
            }
            .font(TideFont.mono(12.5, relativeTo: .footnote))
            .lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tint.opacity(0.07)))
            .textSelection(.enabled)

            Button {
                choose(isOurs ? .ours : .theirs, for: hunk)
            } label: {
                HStack(spacing: 8) {
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .bold))
                            .accessibilityHidden(true)
                    }
                    Text(String(localized: "Keep this version"))
                        .font(TideFont.sans(15, .semibold))
                }
                .foregroundStyle(selected ? Tide.paper : Tide.ink)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(Capsule().fill(selected ? Tide.ink : Color.clear))
                .overlay(Capsule().strokeBorder(selected ? Color.clear : Color.brutalBorderSoft, lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isBusy || showManualEditor)
            .accessibilityLabel(isOurs
                ? String(localized: "Keep this iPhone's version").forThisDevice
                : String(localized: "Keep the remote version"))
            .e2eIdentifier(isOurs ? "conflict.keep.ours" : "conflict.keep.theirs")
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Tide.radiusCard, style: .continuous).fill(Tide.card))
        .overlay(
            RoundedRectangle(cornerRadius: Tide.radiusCard, style: .continuous)
                .strokeBorder(selected ? Tide.ink : Color.clear, lineWidth: 2)
        )
    }

    private func highlighted(_ runs: [(String, Bool)], tint: Color) -> AttributedString {
        var result = AttributedString()
        for (text, changed) in runs {
            var run = AttributedString(text)
            run.foregroundColor = Tide.ink
            if changed, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                run.backgroundColor = tint.opacity(0.22)
            }
            result += run
        }
        return result
    }

    private var assembledText: String {
        TideTextDiff.assemble(chunks, choices: choices, trailingNewline: oursText.hasSuffix("\n") || theirsText.hasSuffix("\n"))
    }

    private func choose(_ choice: TideTextDiff.Choice, for hunk: TideTextDiff.ConflictHunk) {
        // Once editing starts, only the explicit "Start from…" actions may
        // replace the draft. Section choices regenerate the entire result.
        guard !showManualEditor else { return }
        choices[hunk.id] = choice
        resultText = assembledText
        if allHunksChosen && !showManualEditor && canResolve {
            showResolveConfirm = true
        }
    }

    private func performAbort() async {
        if sessionKind == .rebase {
            await state.abortRebase(repoID: repoID)
        } else {
            await state.abortMerge(repoID: repoID)
        }
        if state.conflictSessionByRepo[repoID]?.isActive != true { dismiss() }
    }

    // MARK: - Keep both / Edit by hand

    private func secondaryActions(detail: ConflictFileDetail) -> some View {
        HStack(spacing: 10) {
            outlinePill(String(localized: "Keep both")) {
                resultText = combinedText
                showManualEditor = true
            }
            .disabled(detail.ours == nil || detail.theirs == nil || isBusy)
            .opacity(detail.ours == nil || detail.theirs == nil ? 0.4 : 1)

            outlinePill(String(localized: "Edit by hand")) {
                showManualEditor = true
            }
        }
    }

    /// Both versions, this iPhone's first, for tidying up by hand.
    private var combinedText: String {
        let ours = oursText.hasSuffix("\n") ? oursText : oursText + "\n"
        return ours + "\n" + theirsText
    }

    /// Board "DuoConflict": the ink bar that decides the whole file —
    /// "Keep mine" in the push tint, "Keep both" filled, "Keep theirs" in the pull tint.
    private var wholeFileChoiceBar: some View {
        HStack(spacing: 10) {
            Text(String(localized: "Pick a side, or keep both and tidy up after."))
                .font(TideFont.sans(14, relativeTo: .subheadline))
                .foregroundStyle(Tide.heroMeta)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            barChoice(String(localized: "Keep mine"), fg: Color(hex: 0xFFB088), border: Color(hex: 0x5A3220)) {
                chooseAll(.ours)
            }
            barChoice(String(localized: "Keep both"), fg: Tide.heroBg, fill: Tide.heroText) {
                chooseAll(.both)
            }
            barChoice(String(localized: "Keep theirs"), fg: Color(hex: 0xAFC0FF), border: Color(hex: 0x2A3566)) {
                chooseAll(.theirs)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 14)
        .padding(.bottom, 14)
        .background(Tide.heroBg.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Rectangle().fill(Tide.heroBorder).frame(height: 1) }
    }

    private func barChoice(_ title: String, fg: Color, fill: Color = .clear, border: Color = .clear,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(TideFont.sans(14, .semibold, relativeTo: .subheadline))
                .foregroundStyle(fg)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 18)
                .frame(minHeight: 46)
                .background(Capsule().fill(fill))
                .overlay(Capsule().strokeBorder(border, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
    }

    private func outlinePill(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(TideFont.sans(14, .medium, relativeTo: .subheadline))
                .foregroundStyle(Tide.ink)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(Capsule().strokeBorder(Color.brutalBorderSoft, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
    }

    private var resultEditor: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                TideSectionLabel(title: String(localized: "Result"))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text(String(localized: "this is what gets staged"))
                    .font(TideFont.mono(11))
                    .foregroundStyle(Tide.inkFaint)
            }

            TextEditor(text: $resultText)
                .font(TideFont.mono(13, relativeTo: .footnote))
                .foregroundStyle(Tide.ink)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 220)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Tide.well))
                .disabled(isBusy)
                .e2eIdentifier("conflict.result-editor")

            HStack(spacing: 8) {
                smallPill(String(localized: "Start from this iPhone").forThisDevice, tint: Tide.ahead) { resultText = oursText }
                smallPill(String(localized: "Start from remote"), tint: Tide.behind) { resultText = theirsText }
            }

            BPrimaryButton(
                title: String(localized: "Resolve with this result"),
                isDisabled: !canResolve || isBusy
            ) {
                showResolveConfirm = true
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Tide.radiusCard, style: .continuous).fill(Tide.card))
    }

    private func smallPill(_ title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(TideFont.sans(13, .semibold, relativeTo: .footnote))
                .foregroundStyle(tint)
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .background(Capsule().fill(tint.opacity(0.12)))
                .frame(minHeight: 44)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Rename picker / binary

    private func renamePicker(detail: ConflictFileDetail) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "Pick a filename"))
                .font(TideFont.sans(15, .semibold))
                .foregroundStyle(Tide.ink)
                .accessibilityAddTraits(.isHeader)
            Text(String(localized: "This file was renamed differently on each side. Choose which name to keep — the other will be removed."))
                .font(TideFont.sans(13, relativeTo: .footnote))
                .foregroundStyle(Tide.inkMid)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 0) {
                if let ours = detail.ours {
                    pathOption(label: String(localized: "This iPhone").forThisDevice, candidate: ours.path)
                }
                if detail.ours != nil, detail.theirs != nil {
                    Rectangle().fill(Tide.line).frame(height: 1)
                }
                if let theirs = detail.theirs {
                    pathOption(label: String(localized: "Remote"), candidate: theirs.path)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Tide.radiusCard, style: .continuous).fill(Tide.card))
    }

    private func pathOption(label: String, candidate: String) -> some View {
        let selected = keepPath == candidate
        return Button {
            keepPath = candidate
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 18))
                    .foregroundStyle(selected ? Tide.ink : Tide.inkFaint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(TideFont.body)
                        .foregroundStyle(Tide.ink)
                    Text(candidate)
                        .font(TideFont.mono(11))
                        .foregroundStyle(Tide.inkFaint)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                Spacer()
            }
            .padding(.vertical, 11)
            // Full option row is a ≥44pt-tall pick target.
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var binaryNotice: some View {
        TideCard(padding: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "doc.badge.ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Tide.ahead)
                    .frame(width: 26, height: 26)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Tide.ahead.opacity(0.12)))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(String(localized: "Binary file"))
                        .font(TideFont.sans(15, .semibold))
                        .foregroundStyle(Tide.ink)
                    Text(String(localized: "Binary content can't be merged in-app. Use the Conflict Center to pick Ours or Theirs at the file level."))
                        .font(TideFont.sans(13, relativeTo: .footnote))
                        .foregroundStyle(Tide.inkMid)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - Logic

    private func conflictKindLabel(_ detail: ConflictFileDetail) -> String {
        if detail.isRenameRename { return String(localized: "Rename/rename") }
        if detail.isDeleteModify { return String(localized: "Delete/modify") }
        if detail.ancestor == nil { return String(localized: "Add/add") }
        return String(localized: "Conflict")
    }

    private func confirmMessage(for detail: ConflictFileDetail) -> String {
        if detail.isRenameRename {
            let removed = detail.allPaths.filter { $0 != keepPath }
            let removedList = removed.joined(separator: ", ")
            return String(localized: "Save the result as \"\(keepPath)\" and remove \(removedList)?")
        }
        return String(localized: "Save the result and mark this file resolved?")
    }

    private func loadDetail() async {
        isLoading = true
        loadError = nil

        let result = await state.loadConflictDetail(repoID: repoID, path: path)

        if let result {
            detail = result
            // Seed result with ours by default; user can switch to theirs or edit.
            if let oursContent = result.ours?.content,
               let oursString = String(data: oursContent, encoding: .utf8) {
                resultText = oursString
            } else if let theirsContent = result.theirs?.content,
                      let theirsString = String(data: theirsContent, encoding: .utf8) {
                resultText = theirsString
            }
            // Default keep-path: prefer ours-side path for rename/rename.
            if result.isRenameRename, let ours = result.ours {
                keepPath = ours.path
            }
            // Split a text/text conflict into the sections both sides edited.
            if result.isContentConflict,
               let ours = result.ours, !ours.isBinary, let oursString = ours.content.flatMap({ String(data: $0, encoding: .utf8) }),
               let theirs = result.theirs, !theirs.isBinary, let theirsString = theirs.content.flatMap({ String(data: $0, encoding: .utf8) }) {
                let base = result.ancestor?.content.flatMap { String(data: $0, encoding: .utf8) }
                chunks = TideTextDiff.merge(base: base, ours: oursString, theirs: theirsString)
            }
            if let root = state.vaultURL(for: repoID) {
                let fileURL = root.appendingPathComponent(path)
                localModified = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            } else {
                localModified = nil
            }
            if state.conflictSessionByRepo[repoID] == nil {
                await state.loadConflictSession(repoID: repoID)
            }
            remoteCommit = await state.remoteSideCommit(repoID: repoID)
            isLoading = false
        } else {
            isLoading = false
            // No detail returned could mean the conflict is already gone.
            showResolved = true
        }
    }

    private func performResolve(detail: ConflictFileDetail) async {
        guard !isResolving else { return }
        guard let data = resultText.data(using: .utf8) else {
            loadError = String(localized: "Result text could not be encoded as UTF-8.")
            return
        }

        let extras: [String]
        if detail.isRenameRename {
            extras = detail.allPaths.filter { $0 != keepPath }
        } else {
            extras = detail.allPaths.filter { $0 != path }
        }

        isResolving = true
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Resolving conflict"))
        let succeeded = await state.resolveConflictWithContent(
            repoID: repoID,
            path: keepPath,
            content: data,
            additionalPathsToRemove: extras
        )
        isResolving = false
        // On failure the error is already shown; keep the screen and the user's choices as they were.
        guard succeeded else { return }

        // Carry on with the next conflicted file; back to the vault when none remain.
        let resolved = Set([path, keepPath] + extras)
        if let next = conflictedPaths.first(where: { !resolved.contains($0) }) {
            open(next)
        } else {
            dismiss()
        }
    }
}
