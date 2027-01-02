import XCTest
import UIKit

final class SyncMDUITests: XCTestCase {
    func testLaunch() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertEqual(app.state, .runningForeground)
    }

    func testFileBrowserNavigatesToDeeplyNestedFile() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-FileBrowserUITest",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US"
        ]
        app.launch()

        tap("second-brain", in: app)
        openFilesTab(in: app)
        tap("projects", in: app)
        tap("mobile", in: app)
        tap("client", in: app)
        tap("screens", in: app)

        XCTAssertTrue(
            app.staticTexts["deep-note.md"].waitForExistence(timeout: 5),
            "The browser should list files more than one folder deep"
        )
    }

    // MARK: - Git Tools Discoverability

    func testBrowserFolderRenameRejectsSeparatorsAndAllowsCorrection() throws {
        let app = launchGitToolsFixture("dirty")
        openFilesTab(in: app)
        let folder = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "notes, ")).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        folder.press(forDuration: 1)
        app.buttons["Rename"].firstMatch.tap()
        let field = app.textFields["File name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap(withNumberOfTaps: 3, numberOfTouches: 1)
        field.typeText("bad/name")
        let rename = app.buttons["Rename"].firstMatch
        XCTAssertFalse(rename.isEnabled, "Invalid path must be explained before dismissing the rename form")
        guard !rename.isEnabled else { return }
        field.tap(withNumberOfTaps: 3, numberOfTouches: 1)
        field.typeText("README.md")
        XCTAssertFalse(rename.isEnabled, "Existing file must not be replaced by a folder")
        field.tap(withNumberOfTaps: 3, numberOfTouches: 1)
        field.typeText("renamed-notes")
        XCTAssertTrue(rename.isEnabled)
        rename.tap()
        let worktree = try gitToolsWorktreeURL()
        XCTAssertTrue(waitUntil(timeout: 5) { FileManager.default.fileExists(atPath: worktree.appendingPathComponent("renamed-notes/hello.md").path) })
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.appendingPathComponent("notes").path))
        XCTAssertEqual(try String(contentsOf: worktree.appendingPathComponent("renamed-notes/hello.md"), encoding: .utf8), "# Hello\n\nBase remote note.\n")
    }

    func testNewNoteRejectsPastedTabThenCreatesCorrectedName() throws {
        let app = launchGitToolsFixture("dirty")
        openFilesTab(in: app)
        app.buttons["Create New File"].tap()
        let field = app.textFields["File name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        UIPasteboard.general.string = "bad\tname"
        field.press(forDuration: 1.2)
        let paste = app.menuItems["Paste"].exists ? app.menuItems["Paste"] : app.buttons["Paste"].firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "Paste menu must be available to exercise literal tab input")
        guard paste.exists else { return }
        paste.tap()
        XCTAssertEqual(field.value as? String, "bad\tname", "The literal tab must reach the form")
        let create = app.buttons["Create & open"]
        XCTAssertFalse(create.isEnabled, "Invisible control characters must not become file names")
        guard !create.isEnabled else { return }
        app.buttons["Folder"].tap()
        XCTAssertFalse(app.buttons["Create folder"].isEnabled, "Folder creation uses the same validation")
        app.buttons["Note"].tap()
        field.tap(withNumberOfTaps: 3, numberOfTouches: 1)
        field.typeText("corrected-note")
        XCTAssertTrue(create.isEnabled)
        create.tap()
        let file = try gitToolsWorktreeURL().appendingPathComponent("corrected-note.md")
        XCTAssertTrue(waitUntil(timeout: 5) { FileManager.default.fileExists(atPath: file.path) })
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().appendingPathComponent("bad\tname.md").path))
    }

    func testBrowserRenameFailureKeepsFormAndAllowsRetry() throws {
        let app = launchGitToolsFixture("dirty")
        openFilesTab(in: app)
        let folder = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "notes, ")).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        folder.press(forDuration: 1)
        app.buttons["Rename"].firstMatch.tap()
        let field = app.textFields["File name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap(withNumberOfTaps: 3, numberOfTouches: 1)
        field.typeText("retry-notes")
        let worktree = try gitToolsWorktreeURL()
        let source = worktree.appendingPathComponent("notes")
        let held = worktree.appendingPathComponent("held-notes")
        let fm = FileManager.default
        // Simulate another file provider moving the source while its form is open.
        try fm.moveItem(at: source, to: held)
        defer { if fm.fileExists(atPath: held.path) { try? fm.moveItem(at: held, to: source) } }
        let rename = app.buttons["Rename"].firstMatch
        rename.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "exist", "no such file")).firstMatch.exists })
        XCTAssertTrue(app.buttons["Cancel"].exists, "A failed move must keep the rename form")
        guard app.buttons["Cancel"].exists else { return }
        XCTAssertEqual(field.value as? String, "retry-notes")
        XCTAssertTrue(rename.isEnabled, "A transient failure must allow retry without losing the name")
        try fm.moveItem(at: held, to: source)
        rename.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { fm.fileExists(atPath: worktree.appendingPathComponent("retry-notes/hello.md").path) })
    }

    func testCloneFormRejectsInvalidBranchThenClonesSelectedBranch() throws {
        let app = XCUIApplication()
        app.launchArguments = signedOutLaunchArguments(extra: ["-UITestCloneFixture"])
        app.launch()
        XCTAssertTrue(app.staticTexts["No vaults yet."].waitForExistence(timeout: 10))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("clone-ui-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let remote = root.appendingPathComponent("qa-selected.git")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/tmp/syncmd-uitest-fixtures/bare-remote.git"), to: remote)
        let branchDir = remote.appendingPathComponent("refs/heads/qa")
        try FileManager.default.createDirectory(at: branchDir, withIntermediateDirectories: true)
        let sha = try String(contentsOf: remote.appendingPathComponent("refs/heads/main"), encoding: .utf8)
        try sha.write(to: branchDir.appendingPathComponent("selected"), atomically: true, encoding: .utf8)
        app.buttons["home.addRepository"].tap()
        app.buttons["addRepository.enterURL"].tap()
        let url = app.textFields["Repository URL"].firstMatch
        XCTAssertTrue(url.waitForExistence(timeout: 5))
        url.tap()
        url.typeText(remote.absoluteString)
        let branch = app.textFields.matching(NSPredicate(format: "placeholderValue IN %@", ["main", "Default branch"])).firstMatch
        for _ in 0..<6 where !branch.isHittable { app.swipeUp() }
        XCTAssertTrue(branch.isHittable)
        branch.tap(withNumberOfTaps: 3, numberOfTouches: 1)
        branch.typeText("bad..clone")
        let clone = app.buttons["addRepository.addAndClone"]
        XCTAssertFalse(clone.isEnabled, "Malformed branch must be rejected before preflight or clone")
        guard !clone.isEnabled else { return }
        branch.tap(withNumberOfTaps: 3, numberOfTouches: 1)
        branch.typeText("qa/selected")
        XCTAssertTrue(clone.isEnabled)
        for _ in 0..<6 where !clone.isHittable { app.swipeUp() }
        clone.tap()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "qa-selected, ")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        XCTAssertTrue(waitUntil(timeout: 10) { row.label.contains("qa/selected") }, row.label)
        row.tap()
        XCTAssertTrue(app.staticTexts["Branch qa/selected"].waitForExistence(timeout: 5))
    }

    func testGitToolsFailureKeepsSheetDraftAndRejectedBranch() {
        let app = launchGitToolsFixture("dirty")
        openGitTab(in: app)
        let gitToolsEntry = app.buttons["Git Tools"]
        XCTAssertTrue(reveal(gitToolsEntry, in: app), "Git Tools should be reachable from the Git tab")
        gitToolsEntry.tap()
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 5))
        let draft = app.descendants(matching: .any)["gitTools.commitMessage"].firstMatch
        XCTAssertTrue(reveal(draft, in: app), "Commit message draft must be reachable")
        draft.tap()
        draft.typeText("Draft must survive")
        dismissKeyboard(in: app)
        let branch = app.textFields["new-branch-name"]
        XCTAssertTrue(reveal(branch, in: app))
        branch.tap()
        branch.typeText("bad..draft")
        let create = app.buttons["Create"].firstMatch
        tapWhenHittable(create, in: app, message: "Create branch must be reachable")
        let alert = app.alerts["Error"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        guard alert.exists else { return }
        alert.buttons["OK"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Close"].exists, "Error must retain the Git Tools sheet")
        guard app.buttons["Close"].exists else { return }
        XCTAssertEqual(branch.value as? String, "bad..draft")
        dismissKeyboard(in: app)
        // The scrolled-away draft reports an infinite frame, which `reveal`
        // can't use to pick a direction, so scroll back to the top explicitly.
        for _ in 0..<6 where !draft.isHittable && app.buttons["Close"].exists { app.swipeDown() }
        XCTAssertTrue(draft.isHittable, "Commit message draft must be reachable")
        XCTAssertEqual(draft.value as? String, "Draft must survive")
        tapFirstHittableButton(labeled: "Close", in: app)
        XCTAssertFalse(alert.exists, "Handled sheet error must not replay on the vault")
    }

    func testSettingsRejectsInvalidBranchAndAllowsCorrection() {
        let app = launchGitToolsFixture("clean")
        app.buttons["More vault options"].tap()
        app.buttons["Vault settings"].tap()
        let branch = app.textFields["repositorySettings.branch"]
        XCTAssertTrue(reveal(branch, in: app))
        replaceText(in: branch, with: "bad..settings")
        app.buttons["Save"].firstMatch.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        guard alert.exists else { return }
        XCTAssertTrue(alert.staticTexts["Please enter a valid Git branch name."].exists)
        alert.buttons["OK"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Cancel"].exists, "Validation must keep Settings open")
        XCTAssertEqual(branch.value as? String, "bad..settings")
        replaceText(in: branch, with: "main")
        app.buttons["Save"].firstMatch.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { !app.buttons["Cancel"].exists })
        app.buttons["More vault options"].tap()
        app.buttons["Vault settings"].tap()
        XCTAssertTrue(reveal(branch, in: app))
        XCTAssertEqual(branch.value as? String, "main")
    }

    func testGitCreationErrorsAppearOnChildScreenAndPreserveInput() throws {
        let app = launchGitToolsFixture("clean")
        openGitTab(in: app)
        tap("Branches", in: app)
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("../bad.lock")
        app.buttons["Create"].tap()
        let alert = app.alerts["Error"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "Rejection must appear before navigating Back")
        guard alert.exists else { return }
        alert.buttons["OK"].tap()
        XCTAssertEqual(field.value as? String, "../bad.lock")
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "../bad.lock".count) + "qa-valid-branch")
        app.buttons["Create"].tap()
        XCTAssertTrue(app.staticTexts["qa-valid-branch"].waitForExistence(timeout: 5), "Correcting the rejected name must allow creation")
        app.navigationBars.buttons["Back"].firstMatch.tap()
        XCTAssertFalse(alert.exists, "Dismissed errors must not reappear on Back")
        tap("Tags", in: app)
        let tagField = app.textFields.firstMatch
        XCTAssertTrue(tagField.waitForExistence(timeout: 5))
        tagField.tap()
        tagField.typeText("bad..tag")
        app.buttons["Tag HEAD"].tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        guard alert.exists else { return }
        alert.buttons["OK"].tap()
        XCTAssertEqual(tagField.value as? String, "bad..tag")
        XCTAssertTrue(app.staticTexts["No tags"].exists)
    }

    func testCallbackErrorAppearsOverEditorPreviewWithoutGoingBack() throws {
        let app = launchGitToolsFixture("clean")
        let file = try gitToolsWorktreeURL().appendingPathComponent("README.md")
        try "# Callback test\n\n[odd link](syncmd://x-callback-url/unknown)\n".write(to: file, atomically: true, encoding: .utf8)
        openFilesTab(in: app)
        tap("README.md", in: app)
        app.buttons["Preview"].tap()
        let link = app.links["odd link"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        let alert = app.alerts["Error"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "Callback errors must appear over the active preview")
        guard alert.exists else { return }
        XCTAssertTrue(alert.staticTexts["Unknown action: unknown"].exists)
        alert.buttons["OK"].tap()
        XCTAssertTrue(app.buttons["Edit"].exists, "Dismissing the error must preserve preview navigation")
    }

    func testEditorRenameRejectsTraversalAndAllowsCorrection() throws {
        let app = launchGitToolsFixture("clean")
        openFilesTab(in: app)
        tap("README.md", in: app)
        app.buttons["More file options"].tap()
        app.buttons["Rename File"].tap()
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        let existing = field.value as? String ?? ""
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count) + "../escape.md")
        let rename = app.buttons["Rename"].firstMatch
        XCTAssertFalse(rename.isEnabled, "Traversal must be blocked in the rename modal")
        guard !rename.isEnabled else { return }
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "../escape.md".count) + "مرحبا 🌱.md")
        XCTAssertTrue(rename.isEnabled, "A corrected Unicode filename must permit retry")
        rename.tap()
        let worktree = try gitToolsWorktreeURL()
        XCTAssertTrue(waitUntil(timeout: 5) { FileManager.default.fileExists(atPath: worktree.appendingPathComponent("مرحبا 🌱.md").path) })
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.appendingPathComponent("README.md").path))
        XCTAssertEqual(try String(contentsOf: worktree.appendingPathComponent("مرحبا 🌱.md"), encoding: .utf8), "# Git Tools Fixture\n\nBase note.\n")
    }

    /// Unavailable grants need attention while preserving the real dirty fixture.
    func testUnavailableBookmarkIsAttentionAndOffersNonDestructiveRecovery() throws {
        let app = XCUIApplication()
        app.launchArguments = signedOutLaunchArguments(extra: ["-UITestGitToolsFixture", "bookmark-parent"])
        app.launch()
        XCTAssertTrue(app.buttons["home.addRepository"].waitForExistence(timeout: 10))
        let before = try gitToolsSnapshot()
        XCTAssertTrue(app.buttons["Attention 1"].waitForExistence(timeout: 5), "An unavailable folder must never be counted as in sync")
        let title = app.staticTexts.matching(identifier: "git-tools-fixture")
        XCTAssertEqual(title.count, 1)
        title.element.tap()
        let recovery = app.buttons["vault.reauthorizeFolder"]
        XCTAssertTrue(recovery.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(recovery.frame.height, 44)
        recovery.tap()
        XCTAssertTrue(app.staticTexts["Vault settings"].waitForExistence(timeout: 5))
        XCTAssertEqual(try gitToolsSnapshot(), before, "Unavailable access and opening recovery must not change any repository bytes")
    }

    /// The fixture has a real clean index, a second branch, and a saved stash.
    /// Opening and closing the sheet must not change any repository bytes.
    func testExternalCommitRefreshShowsActualHEADWithoutChangingWorkingCopy() throws {
        let app = launchGitToolsFixture("external-commit")
        let actualHEAD = String(decoding: try gitToolsHead(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let before = try gitToolsSnapshot()
        openObservedGitTools(in: app)
        let displayedHEAD = app.staticTexts["gitTools.observedHEAD"]
        XCTAssertTrue(displayedHEAD.waitForExistence(timeout: 5))
        XCTAssertTrue(displayedHEAD.label.hasPrefix(String(actualHEAD.prefix(7))), "Git Tools must display the external commit, not saved stale HEAD")
        XCTAssertEqual(try gitToolsSnapshot(), before, "Read-only refresh must preserve the working copy")
    }

    func testExternalBranchRefreshPreservesConfiguredSyncTargetAndWorkingCopy() throws {
        let app = launchGitToolsFixture("external-branch")
        XCTAssertTrue(app.staticTexts["Branch feature"].waitForExistence(timeout: 5))
        let before = try gitToolsSnapshot()
        openObservedGitTools(in: app)
        XCTAssertEqual(app.staticTexts["gitTools.observedBranch"].label, "feature")
        tapFirstHittableButton(labeled: "Close", in: app)
        tapWhenHittable(app.buttons["More vault options"], in: app, message: "Open repository settings")
        tapFirstHittableButton(labeled: "Vault settings", in: app)
        let configuredBranch = app.textFields["repositorySettings.branch"]
        XCTAssertTrue(reveal(configuredBranch, in: app))
        XCTAssertEqual(configuredBranch.value as? String, "main", "Observed branch must not rewrite the automatic-sync target")
        XCTAssertEqual(try gitToolsSnapshot(), before)
    }

    func testGitToolsCleanRepositoryExposesBranchesAndExistingStashesWithoutMutation() throws {
        let app = launchGitToolsFixture("clean")
        let commitPush = syncAction("Commit & Push", in: app)
        XCTAssertFalse(commitPush.exists && commitPush.isEnabled, "A clean vault offers no commit")
        let before = try gitToolsSnapshot()

        openGitTools(in: app)
        XCTAssertTrue(app.staticTexts["No local changes"].exists)
        let savedStash = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Saved Git Tools note")
        ).firstMatch
        XCTAssertTrue(reveal(savedStash, in: app), "Saved stashes should be reachable with no local changes")
        XCTAssertTrue(app.buttons["Apply"].isEnabled)
        XCTAssertTrue(app.buttons["Pop"].isEnabled)
        XCTAssertFalse(app.buttons["Save"].isEnabled, "Saving a new stash still requires changes")
        XCTAssertTrue(try gitToolsSnapshot() == before, "Opening must not stage, commit, push, or alter the stash")

        tapFirstHittableButton(labeled: "Close", in: app)
        XCTAssertTrue(app.staticTexts["vault.title"].waitForExistence(timeout: 5))
        XCTAssertTrue(try gitToolsSnapshot() == before, "Closing must also leave Git state untouched")
    }

    func testGitToolsDirtyRepositoryAndCommitActionOpenSameSheetWithoutStaging() throws {
        let app = launchGitToolsFixture("dirty")
        let before = try gitToolsSnapshot()
        openGitTools(in: app)
        XCTAssertTrue(reveal(app.buttons["Stage all"], in: app))
        XCTAssertTrue(app.buttons["Stage all"].isEnabled)
        XCTAssertTrue(reveal(app.buttons["Push 0 files"], in: app))
        XCTAssertFalse(app.buttons["Push 0 files"].isEnabled, "Opening must not auto-stage unstaged edits")
        XCTAssertTrue(try gitToolsSnapshot() == before, "Opening dirty Git Tools must not stage or publish")

        tapFirstHittableButton(labeled: "Close", in: app)
        tapWhenHittable(syncAction("Commit & Push", in: app), in: app, message: "Dirty Commit & Push should open the commit sheet")
        XCTAssertTrue(app.staticTexts["commitSheet.title"].waitForExistence(timeout: 5), "Commit & Push opens the commit sheet")
        XCTAssertTrue(app.buttons["Git Tools"].exists, "The commit sheet links back to Git Tools")
        XCTAssertTrue(try gitToolsSnapshot() == before, "Opening the commit sheet must not stage, commit or push by itself")
    }

    func testFileRevertThenPullToRefreshCompletesWithoutCancellationAlert() throws {
        let app = launchGitToolsFixture("dirty")
        let localHead = try gitToolsHead()
        let remoteHead = try gitToolsHead(remote: true)
        let worktree = try gitToolsWorktreeURL()
        let readme = worktree.appendingPathComponent("README.md")
        XCTAssertTrue(try String(contentsOf: readme, encoding: .utf8).contains("Unstaged local note"))

        // Per-file discard lives in the change row's long-press menu.
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "README.md,")).firstMatch
        XCTAssertTrue(reveal(row, in: app))
        row.press(forDuration: 1.0)
        let revert = app.buttons["Revert Changes"].firstMatch
        XCTAssertTrue(revert.waitForExistence(timeout: 5))
        revert.tap()
        XCTAssertTrue(app.staticTexts["Discard changes to this file?"].waitForExistence(timeout: 5))
        app.buttons["Discard changes"].tap()
        XCTAssertTrue(waitUntil(timeout: 5) {
            (try? String(contentsOf: readme, encoding: .utf8)) == "# Git Tools Fixture\n\nBase note.\n"
        }, "Revert must actually restore the file before refreshing")
        XCTAssertFalse(app.alerts["Error"].exists)
        // Discard stashes a safety copy first; refresh once the vault shows
        // the clean state so the pull isn't racing that work.
        XCTAssertTrue(
            app.staticTexts["No changes on this iPhone"].waitForExistence(timeout: 10),
            "The vault should settle on the clean state after the revert"
        )

        let scrollView = app.scrollViews.firstMatch
        let start = scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        let end = scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        // Pull the way a person does: drag down and hold briefly past the threshold.
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(app.staticTexts["Already up to date"].waitForExistence(timeout: 10), "Pull-to-refresh must complete after reverting")
        XCTAssertFalse(app.alerts["Error"].exists, "Revert then refresh must not display Swift.CancellationError")
        XCTAssertEqual(try gitToolsHead(), localHead, "Revert and a no-op pull must not create a commit")
        XCTAssertEqual(try gitToolsHead(remote: true), remoteHead, "Refresh must not publish changes")
        XCTAssertEqual(try String(contentsOf: readme, encoding: .utf8), "# Git Tools Fixture\n\nBase note.\n")
        attachScreenshot("Revert then pull-to-refresh", in: app)
    }

    func testGitToolsAheadRepositoryOpensWithoutPushingAndExistingPushRemainsDirect() throws {
        let app = launchGitToolsFixture("ahead")
        let localHead = try gitToolsHead()
        XCTAssertNotEqual(try gitToolsHead(remote: true), localHead, "Fixture must start ahead")
        let before = try gitToolsSnapshot()

        openGitTools(in: app)
        XCTAssertTrue(try gitToolsSnapshot() == before, "Opening ahead Git Tools must not push committed changes")
        tapFirstHittableButton(labeled: "Close", in: app)

        // The explicit sync action still pushes directly, only to the local
        // file:// bare remote — no provider credentials or live writes.
        tapWhenHittable(syncAction("Push Current Branch", in: app), in: app, message: "Ahead branch should remain directly pushable")
        XCTAssertTrue(waitUntil(timeout: 15) { (try? self.gitToolsHead(remote: true)) == localHead })
        XCTAssertEqual(try gitToolsHead(), localHead, "Direct push must not create another commit")
        XCTAssertFalse(app.buttons["Close"].exists, "Direct push must not present the Git sheet")
        XCTAssertTrue(app.staticTexts["vault.title"].exists)
    }

    func testGitToolsRemainsAvailableDuringSynchronizationWhileOperationsStayDisabled() throws {
        let app = launchGitToolsFixture("syncing")
        // While syncing the hero swaps its actions for progress.
        for title in ["Pull", "Commit & push"] {
            let action = syncAction(title, in: app)
            XCTAssertFalse(action.exists && action.isEnabled, "\(title) should be unavailable during sync")
        }
        XCTAssertFalse(syncAction("Pull with Rebase", in: app).isEnabled, "Pull with Rebase should stay disabled during sync")
        let before = try gitToolsSnapshot()
        openGitTools(in: app)
        // The Git tab's branch card and the sheet both offer Switch; neither may run.
        let switches = app.buttons.matching(NSPredicate(format: "label == %@", "Switch"))
        for index in 0..<switches.count {
            XCTAssertFalse(switches.element(boundBy: index).isEnabled, "Branch mutation must stay disabled")
        }
        XCTAssertTrue(reveal(app.buttons["Stage all"], in: app))
        XCTAssertFalse(app.buttons["Stage all"].isEnabled, "Staging must stay disabled")
        XCTAssertTrue(reveal(app.buttons["Apply"], in: app))
        XCTAssertFalse(app.buttons["Apply"].isEnabled, "Stash mutation must stay disabled")
        XCTAssertTrue(reveal(app.buttons["Push 0 files"], in: app))
        XCTAssertFalse(app.buttons["Push 0 files"].isEnabled, "Publication must stay disabled")
        XCTAssertTrue(try gitToolsSnapshot() == before, "Busy-state navigation must not mutate Git")
        tapFirstHittableButton(labeled: "Close", in: app)
        XCTAssertTrue(app.buttons["Git Tools"].isEnabled, "Tools navigation must remain available after dismissing")
    }

    func testExplicitPullCancellationPreservesNativeFilesAndAllowsManualRetry() throws {
        let app = launchGitToolsFixture("pull-cancel")
        let before = try gitToolsSnapshot()
        let originalHead = try gitToolsHead()
        tapWhenHittable(app.buttons["More vault options"], in: app)
        tapWhenHittable(app.buttons["qa44.holdLease"], in: app)
        let leaseStatus = app.staticTexts["qa44.leaseStatus"]
        XCTAssertTrue(leaseStatus.waitForExistence(timeout: 5))
        let held = NSPredicate(format: "label == %@", "QA repository lease held")
        expectation(for: held, evaluatedWith: leaseStatus)
        waitForExpectations(timeout: 10)

        tapWhenHittable(syncAction("Pull", in: app), in: app)
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), "Normal foreground Pull must expose its real cancellation control")
        tapWhenHittable(cancel, in: app)
        XCTAssertTrue(app.staticTexts["Pull interrupted"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Pull was interrupted. Try pulling again when you're ready."].exists)
        XCTAssertFalse(app.alerts["Error"].exists)
        XCTAssertEqual(try gitToolsSnapshot(), before, "Cancelling the real queued native operation must preserve all Git and note bytes")
        XCTAssertEqual(try gitToolsHead(), originalHead)
        attachScreenshot("Explicit native Pull interruption", in: app)

        tapWhenHittable(app.buttons["More vault options"], in: app)
        tapWhenHittable(app.buttons["qa44.releaseLease"], in: app)
        let released = NSPredicate(format: "label == %@", "QA repository lease released")
        expectation(for: released, evaluatedWith: leaseStatus)
        waitForExpectations(timeout: 10)
        tapWhenHittable(syncAction("Pull", in: app), in: app)
        XCTAssertTrue(app.staticTexts["Already up to date"].waitForExistence(timeout: 15))
        XCTAssertEqual(try gitToolsHead(), originalHead)
        XCTAssertEqual(try String(contentsOf: gitToolsWorktreeURL().appendingPathComponent("README.md"), encoding: .utf8),
                       "# Git Tools Fixture\n\nUnstaged local note.\n")
        XCTAssertFalse(app.alerts["Error"].exists)
    }

    func testIncompleteMarkdownCheckoutShowsCheckoutWarningAndPreservesConcurrentEdit() throws {
        let app = launchGitToolsFixture("checkout-incomplete")
        let remoteHead = try gitToolsHead(remote: true)
        XCTAssertNotEqual(try gitToolsHead(), remoteHead)
        tapWhenHittable(syncAction("Pull", in: app), in: app, message: "Start the real native checkout race")
        XCTAssertTrue(app.staticTexts["Working tree needs attention"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["Large files couldn't download"].exists)
        XCTAssertEqual(try gitToolsHead(), remoteHead, "Completed update must retain its advanced HEAD")
        let note = try gitToolsWorktreeURL().appendingPathComponent("notes/hello.md")
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "# Hello\n\nPR45 concurrent local edit preserved.\n")
        XCTAssertFalse(app.alerts["Error"].exists)
        attachScreenshot("Native incomplete Markdown checkout", in: app)
    }

    func testGitToolsBehindRepositoryAndExistingPullFastForward() throws {
        let app = launchGitToolsFixture("behind")
        let remoteHead = try gitToolsHead(remote: true)
        XCTAssertNotEqual(try gitToolsHead(), remoteHead)
        let before = try gitToolsSnapshot()
        openGitTools(in: app)
        XCTAssertTrue(try gitToolsSnapshot() == before, "Opening must not pull behind commits")
        tapFirstHittableButton(labeled: "Close", in: app)

        tapWhenHittable(syncAction("Pull", in: app), in: app, message: "Pull should still execute from the vault")
        XCTAssertTrue(app.staticTexts["Pulled latest changes (fast-forward)"].waitForExistence(timeout: 15))
        XCTAssertEqual(try gitToolsHead(), remoteHead)
        XCTAssertEqual(try gitToolsHead(remote: true), remoteHead, "Pull must not write to the remote")
        XCTAssertFalse(app.buttons["Close"].exists, "Pull must not open the Git sheet")
    }

    func testGitToolsExistingPullWithRebaseReplaysDivergedLocalCommit() throws {
        let app = launchGitToolsFixture("diverged")
        let localHead = try gitToolsHead()
        let remoteHead = try gitToolsHead(remote: true)
        tapWhenHittable(syncAction("Pull with Rebase", in: app), in: app, message: "Pull with Rebase should still execute from the vault")
        XCTAssertTrue(app.staticTexts["Rebased local commits onto origin/main"].waitForExistence(timeout: 15))
        XCTAssertNotEqual(try gitToolsHead(), localHead, "Rebase should replay the local commit")
        XCTAssertNotEqual(try gitToolsHead(), remoteHead, "Rebase must preserve the local commit, not just reset to remote")
        XCTAssertEqual(try gitToolsHead(remote: true), remoteHead, "Rebase must not publish")
        let worktree = try gitToolsWorktreeURL()
        XCTAssertTrue(try String(contentsOf: worktree.appendingPathComponent("README.md"), encoding: .utf8).contains("Committed local note"))
        XCTAssertTrue(try String(contentsOf: worktree.appendingPathComponent("notes/hello.md"), encoding: .utf8).contains("Updated remote note"))
        XCTAssertFalse(app.buttons["Close"].exists, "Rebase must not open the Git sheet")
    }

    private func launchGitToolsFixture(_ scenario: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = signedOutLaunchArguments(extra: ["-UITestGitToolsFixture", scenario])
        app.launch()
        tap("git-tools-fixture", in: app)
        XCTAssertTrue(app.staticTexts["vault.title"].waitForExistence(timeout: 10))
        return app
    }

    private func syncAction(_ title: String, in app: XCUIApplication) -> XCUIElement {
        // The hero carries the state's primary/secondary actions; the rest
        // live under the Git tab as rows whose label starts "<title>, ".
        if ["Pull with Rebase", "Push Current Branch"].contains(title) { openGitTab(in: app) }
        return app.buttons.matching(
            NSPredicate(format: "label ==[c] %@ OR label BEGINSWITH[c] %@", title, "\(title), ")
        ).firstMatch
    }

    private func openGitTab(in app: XCUIApplication) {
        let tab = app.buttons["Git"].firstMatch
        if tab.waitForExistence(timeout: 5) { tab.tap() }
    }

    private func openGitTools(in app: XCUIApplication) {
        openGitTab(in: app)
        let tools = app.buttons["Git Tools"]
        XCTAssertTrue(reveal(tools, in: app), "Git Tools should always be discoverable as a labelled button")
        XCTAssertTrue(tools.isEnabled, "Git Tools is navigation, not a gated Git operation")
        XCTAssertGreaterThanOrEqual(tools.frame.width, 44)
        XCTAssertGreaterThanOrEqual(tools.frame.height, 44)
        attachScreenshot("Git Tools entry", in: app)
        tools.tap()
        assertGitToolsSheet(in: app)
    }

    /// Metadata-only checks must not resolve `feature` by label: it appears
    /// both as the current branch and in the branch list after an external switch.
    private func openObservedGitTools(in app: XCUIApplication) {
        openGitTab(in: app)
        let tools = app.buttons["Git Tools"]
        XCTAssertTrue(reveal(tools, in: app), "Git Tools should be reachable from the Git tab")
        tools.tap()
        XCTAssertTrue(app.navigationBars.staticTexts["Git Tools"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["gitTools.observedHEAD"].waitForExistence(timeout: 5))
    }

    private func assertGitToolsSheet(in app: XCUIApplication) {
        XCTAssertTrue(app.navigationBars.staticTexts["Git Tools"].waitForExistence(timeout: 5), "Sheet should expose its renamed heading")
        XCTAssertTrue(app.buttons["Close"].exists)
        XCTAssertTrue(app.staticTexts["BRANCHES"].exists)
        XCTAssertTrue(reveal(app.staticTexts["feature"], in: app), "The sheet must load real branch controls")
        XCTAssertTrue(app.buttons["Switch"].exists)
        XCTAssertTrue(app.textFields["new-branch-name"].exists)
        attachScreenshot("Git Tools sheet", in: app)
    }

    private func attachScreenshot(_ name: String, in app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // Same shared /tmp convention as UITestGitFixtures in the app's DEBUG
    // seeder. Snapshots include the index, refs, objects, stash, and worktree;
    // any staging, commit creation, or push changes this byte-level oracle.
    private let gitToolsFixtureRoot = URL(fileURLWithPath: "/tmp/syncmd-uitest-fixtures", isDirectory: true)

    private func gitToolsWorktreeURL() throws -> URL {
        let path = try String(contentsOf: gitToolsFixtureRoot.appendingPathComponent("git-tools-worktree-path"), encoding: .utf8)
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func gitToolsHead(remote: Bool = false) throws -> Data {
        let root = remote ? gitToolsFixtureRoot.appendingPathComponent("git-tools-fixture.git") : try gitToolsWorktreeURL().appendingPathComponent(".git")
        return try Data(contentsOf: root.appendingPathComponent("refs/heads/main"))
    }

    private func gitToolsSnapshot() throws -> [String: Data] {
        var snapshot: [String: Data] = [:]
        let roots = [
            "worktree": try gitToolsWorktreeURL(),
            "remote": gitToolsFixtureRoot.appendingPathComponent("git-tools-fixture.git"),
        ]
        func captureFiles(at directory: URL, prefix: String) throws {
            // Build relative keys from components: simulator Foundation may
            // spell the same shared directory as /tmp or /private/tmp.
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey]
            for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) {
                let key = prefix + "/" + file.lastPathComponent
                let values = try file.resourceValues(forKeys: keys)
                if values.isDirectory == true {
                    try captureFiles(at: file, prefix: key)
                } else if values.isRegularFile == true {
                    snapshot[key] = try Data(contentsOf: file)
                }
            }
        }
        for (prefix, root) in roots {
            try captureFiles(at: root, prefix: prefix)
        }
        XCTAssertNotNil(snapshot["worktree/.git/index"], "Snapshot must include the real staging index")
        XCTAssertNotNil(snapshot["worktree/.git/refs/heads/main"], "Snapshot must include the local commit ref")
        XCTAssertNotNil(snapshot["remote/refs/heads/main"], "Snapshot must include the publication destination")
        return snapshot
    }

    private func tap(_ label: String, in app: XCUIApplication) {
        let element = app.staticTexts[label]
        guard element.waitForExistence(timeout: 5) else {
            XCTFail("Expected to find \(label)")
            return
        }

        for _ in 0..<4 where !element.isHittable {
            app.swipeUp()
        }
        guard element.isHittable else {
            XCTFail("Expected \(label) to be tappable")
            return
        }
        element.tap()
    }

    // MARK: - Onboarding Progression

    /// Issue #19 slice: every onboarding page's key controls (forward action,
    /// skip escape hatch, page copy) are discoverable as accessibility
    /// elements by label — not by visual position — and completing the flow
    /// (Continue without GitHub → Keep in GitSync.md) lands in the repo list.
    func testOnboardingProgressionExposesPageControlsAndLandsInRepoList() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-SignedOutUITest",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US"
        ]
        app.launch()

        // Welcome screen: GitHub sign-in, the other-ways entry and the demo
        // link are all labelled buttons on the first screen.
        XCTAssertTrue(
            button(app, labels: ["Continue with GitHub"]).waitForExistence(timeout: 10),
            "Welcome should offer GitHub sign-in directly"
        )
        let otherWays = button(app, labels: ["SSH, token or another host"])
        XCTAssertTrue(otherWays.exists, "Welcome should offer SSH, token or another host")
        XCTAssertTrue(
            button(app, labels: ["Look around with a demo vault →"]).exists,
            "First-run demo affordance should be discoverable as a labelled button"
        )
        otherWays.tap()

        // The other-ways step exposes each auth choice as a labelled button.
        XCTAssertTrue(
            button(app, labels: ["Personal Access Token", "PERSONAL ACCESS TOKEN"]).waitForExistence(timeout: 8),
            "PAT sign-in option should be discoverable as a labelled button"
        )
        XCTAssertTrue(
            button(app, labels: ["Continue without GitHub", "CONTINUE WITHOUT GITHUB"]).exists,
            "Continue-without-GitHub option should be discoverable as a labelled button"
        )

        let continueWithout = button(app, labels: ["Continue without GitHub", "CONTINUE WITHOUT GITHUB"])
        XCTAssertTrue(
            continueWithout.waitForExistence(timeout: 8),
            "Sign-in step should expose Continue without GitHub"
        )
        for _ in 0..<4 where !continueWithout.isHittable { app.swipeUp() }
        continueWithout.tap()

        // Save-location step: both controls discoverable before finishing.
        let skipForNow = button(app, labels: ["Keep in GitSync.md", "KEEP IN GITSYNC.MD"])
        XCTAssertTrue(
            skipForNow.waitForExistence(timeout: 8),
            "Save-location step should expose its Keep in GitSync.md control"
        )
        XCTAssertTrue(
            button(app, labels: ["Choose Obsidian folder", "CHOOSE OBSIDIAN FOLDER"]).exists,
            "Save-location step should expose its Choose Obsidian folder control"
        )
        skipForNow.tap()

        // Completing onboarding swaps in the repo list, whose signed-out
        // toolbar actions are labelled buttons.
        XCTAssertTrue(
            app.buttons["App Settings"].waitForExistence(timeout: 10),
            "Completing onboarding should land in the repository list"
        )
        XCTAssertTrue(
            app.buttons["Sign in with GitHub"].exists,
            "Signed-out repo list should expose the Sign In toolbar action"
        )
        XCTAssertTrue(
            app.staticTexts["No vaults yet."].exists,
            "Empty repo list state should be exposed to accessibility"
        )
    }

    // MARK: - Background Sync Behavior

    /// Exercises the installation-global Background Sync consent and action
    /// preferences without a repository, so no Git transport or publication
    /// can occur. The starting state is normalized through the UI because the
    /// simulator's UserDefaults intentionally survive UI-test launches.
    func testBackgroundSyncBehaviorPersistsAndResetsSafeDefaults() {
        let app = XCUIApplication()
        app.launchArguments = signedOutLaunchArguments()
        app.launch()
        finishSignedOutEmptyLaunch(in: app)

        var globalToggle = openBackgroundSyncSettings(in: app)
        normalizeBackgroundSyncOff(globalToggle: globalToggle, in: app)

        let pullToggle = backgroundSyncSwitch(
            in: app,
            labelPrefix: "Pull remote changes"
        )
        let pushToggle = backgroundSyncSwitch(
            in: app,
            labelPrefix: "Commit & push mine"
        )

        // First consent request is declined with "Not now": the sheet goes
        // away, global mode remains off, and action controls stay unavailable.
        cancelBackgroundSyncTurnOn(in: app)
        assertBackgroundSyncOff(in: app, "Declining the sheet should leave Background Sync off")
        XCTAssertFalse(pullToggle.exists, "Pull control should stay hidden after cancelled global consent")
        XCTAssertFalse(pushToggle.exists, "Push control should stay hidden after cancelled global consent")

        // Confirming global consent starts with fail-closed publishing:
        // automatic pull on, automatic commit/push off.
        globalToggle = turnOnBackgroundSync(in: app)
        assertSwitch(globalToggle, isOn: true, "Confirming should enable Background Sync")
        XCTAssertTrue(
            reveal(pullToggle, in: app),
            "Enabled Background Sync should expose the automatic pull control"
        )
        assertSwitch(pullToggle, isOn: true, "A fresh activation should default automatic pull on")
        XCTAssertTrue(
            reveal(pushToggle, in: app),
            "Enabled Background Sync should expose the automatic push control"
        )
        assertSwitch(pushToggle, isOn: false, "A fresh activation should default automatic push off")

        // Publishing has its own explicit consent. Cancel once, then request
        // again and confirm. The empty repository list makes this incapable of
        // publishing even after the preference turns on.
        tapWhenHittable(pushToggle, in: app, message: "Automatic push toggle should be tappable")
        assertBrandedConfirmation(
            title: "Automatically commit and push local changes?",
            in: app
        )
        tapFirstHittableButton(labeled: "Cancel", in: app)
        XCTAssertTrue(
            waitUntil(timeout: 5) {
                !app.staticTexts["Automatically commit and push local changes?"].exists
            },
            "Cancelling should dismiss the automatic push confirmation"
        )
        assertSwitch(pushToggle, isOn: false, "Cancelling publishing consent should leave push off")

        tapWhenHittable(pushToggle, in: app, message: "Automatic push toggle should remain tappable")
        assertBrandedConfirmation(
            title: "Automatically commit and push local changes?",
            in: app
        )
        tapFirstHittableButton(labeled: "Enable automatic push", in: app)
        assertSwitch(pushToggle, isOn: true, "Confirming publishing consent should turn push on")

        // Pull and push are independent. Push stays on when pull turns off;
        // with both actions off, the UI must expose the no-operation warning.
        tapWhenHittable(pullToggle, in: app, message: "Automatic pull toggle should be tappable")
        assertSwitch(pullToggle, isOn: false, "Automatic pull should turn off independently")
        assertSwitch(pushToggle, isOn: true, "Turning pull off must not revoke push consent")

        tapWhenHittable(pushToggle, in: app, message: "Enabled automatic push toggle should be tappable")
        assertSwitch(pushToggle, isOn: false, "Automatic push should turn off independently")
        assertSwitch(pullToggle, isOn: false, "Turning push off must leave pull off")
        let neitherActionWarning = app.staticTexts[
            "Both automatic actions are off. No background Git operation will run."
        ]
        XCTAssertTrue(
            reveal(neitherActionWarning, in: app),
            "The visible surface should warn when neither automatic action can run"
        )

        // Restore an intentionally non-default state so relaunch proves both
        // independent preferences, not merely the global bit, persisted.
        tapWhenHittable(pullToggle, in: app, message: "Automatic pull toggle should be restorable")
        assertSwitch(pullToggle, isOn: true, "Automatic pull should restore to on")
        XCTAssertTrue(
            waitUntil(timeout: 5) { !neitherActionWarning.exists },
            "The neither-action warning should clear once pull is restored"
        )
        tapWhenHittable(pushToggle, in: app, message: "Automatic push toggle should be restorable")
        assertBrandedConfirmation(
            title: "Automatically commit and push local changes?",
            in: app
        )
        tapFirstHittableButton(labeled: "Enable automatic push", in: app)
        assertSwitch(pushToggle, isOn: true, "Automatic push consent should restore to on")
        assertSwitch(pullToggle, isOn: true, "Restoring push must leave pull on")

        // UserDefaults persistence boundary: terminate, relaunch into another
        // UI-seeded empty signed-out state, and reopen the settings surface.
        app.terminate()
        app.launch()
        finishSignedOutEmptyLaunch(in: app)

        globalToggle = openBackgroundSyncSettings(in: app)
        let persistedPullToggle = backgroundSyncSwitch(
            in: app,
            labelPrefix: "Pull remote changes"
        )
        let persistedPushToggle = backgroundSyncSwitch(
            in: app,
            labelPrefix: "Commit & push mine"
        )
        assertSwitch(globalToggle, isOn: true, "Global Background Sync should persist across relaunch")
        XCTAssertTrue(reveal(persistedPullToggle, in: app), "Persisted pull control should be visible")
        assertSwitch(persistedPullToggle, isOn: true, "Automatic pull should persist across relaunch")
        XCTAssertTrue(reveal(persistedPushToggle, in: app), "Persisted push control should be visible")
        assertSwitch(persistedPushToggle, isOn: true, "Automatic push should persist across relaunch")

        // Return to a freshly presented sheet before tapping the global row;
        // the prior assertions leave the long action card scrolled near its
        // bottom, where iOS can report the offscreen global switch hittable.
        globalToggle = reopenBackgroundSyncFromAppSettings(in: app)
        assertSwitch(globalToggle, isOn: true, "Global preference should remain on before explicit disable")

        // Global disable revokes both action preferences. Re-enabling must
        // therefore return to the safe pull-on / push-off defaults.
        setSwitchDirectly(
            globalToggle,
            to: false,
            in: app,
            message: "Global disable should turn Background Sync off"
        )
        XCTAssertTrue(
            waitUntil(timeout: 5) { !persistedPullToggle.exists && !persistedPushToggle.exists },
            "Global disable should remove both reset action controls"
        )
        assertBackgroundSyncOff(in: app, "Global disable should return to the Turn on Background Sync state")

        // Reopen after the conditional pull/push rows collapse. This gives
        // XCUITest a fresh snapshot instead of tapping through a
        // just-mutated scroll hierarchy.
        _ = reopenBackgroundSyncFromAppSettings(in: app)
        assertBackgroundSyncOff(in: app, "Global disable should persist across reopening the sheet")
        globalToggle = turnOnBackgroundSync(in: app)
        assertSwitch(globalToggle, isOn: true, "Background Sync should re-enable")
        XCTAssertTrue(reveal(persistedPullToggle, in: app), "Re-enabled pull control should return")
        assertSwitch(persistedPullToggle, isOn: true, "Re-enable should restore the safe pull-on default")
        XCTAssertTrue(reveal(persistedPushToggle, in: app), "Re-enabled push control should return")
        assertSwitch(persistedPushToggle, isOn: false, "Re-enable should keep publishing default-off")

        // Fail-closed test cleanup: leave installation-global mode off. This
        // also resets both independent action preferences for later tests.
        globalToggle = reopenBackgroundSyncFromAppSettings(in: app)
        setSwitchDirectly(
            globalToggle,
            to: false,
            in: app,
            message: "Background Sync should be off at test completion"
        )
        XCTAssertTrue(
            waitUntil(timeout: 5) { !persistedPullToggle.exists && !persistedPushToggle.exists },
            "Cleanup should leave no automatic action control enabled"
        )
        closeBackgroundSyncAndAppSettings(in: app)
    }

    /// The local `file://` conflict fixture is used only as persisted settings
    /// data here. No Pull, Push, Sync now, merge, rebase, notification, or
    /// other transport control is touched.
    func testRepositoryBackgroundSyncExclusionPersistsAndRestoresWhileGlobalModeIsOff() {
        let app = XCUIApplication()

        // Normalize installation preferences before introducing any managed
        // repository, then relaunch into the local fixture with global mode off.
        app.launchArguments = signedOutLaunchArguments()
        app.launch()
        finishSignedOutEmptyLaunch(in: app)
        let emptyGlobalToggle = openBackgroundSyncSettings(in: app)
        normalizeBackgroundSyncOff(globalToggle: emptyGlobalToggle, in: app)
        closeBackgroundSyncAndAppSettings(in: app)
        app.terminate()

        app.launchArguments = signedOutLaunchArguments(extra: ["-UITestConflictFixture"])
        app.launch()
        finishConflictFixtureLaunch(in: app)

        // Verify the fixture arrived under the normalized global-off gate
        // before opening its repository settings.
        _ = openBackgroundSyncSettings(in: app)
        assertBackgroundSyncOff(in: app, "Fixture should start with global mode off")
        XCTAssertFalse(
            backgroundSyncSwitch(in: app, labelPrefix: "Pull remote changes").exists,
            "Global-off fixture should expose no automatic pull control"
        )
        XCTAssertFalse(
            backgroundSyncSwitch(in: app, labelPrefix: "Commit & push mine").exists,
            "Global-off fixture should expose no automatic push control"
        )
        closeBackgroundSyncAndAppSettings(in: app)

        tap("conflict-fixture", in: app)
        XCTAssertTrue(
            app.staticTexts["vault.title"].waitForExistence(timeout: 10),
            "Seeded local repository should open without a Git action"
        )

        var inclusionToggle = openRepositorySettingsAndRevealBackgroundSync(in: app)
        assertSwitch(inclusionToggle, isOn: true, "The new fixture should initially be included")
        tapWhenHittable(inclusionToggle, in: app, message: "Repository inclusion toggle should be tappable")
        assertSwitch(inclusionToggle, isOn: false, "Repository should be locally excluded")
        tapFirstHittableButton(labeled: "Save", in: app)
        XCTAssertTrue(
            app.staticTexts["vault.title"].waitForExistence(timeout: 15),
            "Saving exclusion should dismiss back to the repository"
        )

        inclusionToggle = openRepositorySettingsAndRevealBackgroundSync(in: app)
        assertSwitch(inclusionToggle, isOn: false, "Exclusion should persist after reopening Settings")
        tapWhenHittable(inclusionToggle, in: app, message: "Repository inclusion should be restorable")
        assertSwitch(inclusionToggle, isOn: true, "Repository inclusion should restore locally")
        tapFirstHittableButton(labeled: "Save", in: app)
        XCTAssertTrue(
            app.staticTexts["vault.title"].waitForExistence(timeout: 15),
            "Saving restored inclusion should dismiss back to the repository"
        )

        inclusionToggle = openRepositorySettingsAndRevealBackgroundSync(in: app)
        assertSwitch(inclusionToggle, isOn: true, "Restored inclusion should persist after reopening Settings")
        tapFirstHittableButton(labeled: "Cancel", in: app)
        XCTAssertTrue(
            app.staticTexts["vault.title"].waitForExistence(timeout: 10),
            "Cancel should close the final read-only Settings check"
        )

        let back = app.navigationBars.firstMatch.buttons.element(boundBy: 0)
        tapWhenHittable(back, in: app, message: "Repository view should expose labelled back navigation")
        XCTAssertTrue(
            app.staticTexts["conflict-fixture"].waitForExistence(timeout: 10),
            "Fixture should remain listed after restoring inclusion"
        )

        _ = openBackgroundSyncSettings(in: app)
        assertBackgroundSyncOff(in: app, "Per-repository test must leave global mode off")
        XCTAssertFalse(
            backgroundSyncSwitch(in: app, labelPrefix: "Pull remote changes").exists,
            "Per-repository cleanup should leave automatic pull unavailable"
        )
        XCTAssertFalse(
            backgroundSyncSwitch(in: app, labelPrefix: "Commit & push mine").exists,
            "Per-repository cleanup should leave automatic push unavailable"
        )
        closeBackgroundSyncAndAppSettings(in: app)
    }

    // MARK: - File Edit Flow

    /// Issue #19 slice: using the seeded `-FileBrowserUITest` vault, navigate
    /// to a file, edit it in the editor, and save — asserting the editor's
    /// chrome (title, Save) is discoverable by label, Save gates on the dirty
    /// state, and the saved edit persists across leaving and reopening the
    /// file. No network or credentials are involved.
    func testFileEditorSaveFlowPersistsEditToSeededFile() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-FileBrowserUITest",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US"
        ]
        app.launch()

        tap("second-brain", in: app)
        openFilesTab(in: app)
        tap("projects", in: app)
        tap("app-launch.md", in: app)

        // Editor chrome is discoverable by accessibility label.
        XCTAssertTrue(
            app.staticTexts["app-launch.md"].waitForExistence(timeout: 10),
            "Editor should expose the open file's name as its title"
        )
        let save = app.buttons["Save"]
        XCTAssertTrue(
            save.waitForExistence(timeout: 5),
            "Editor Save action should be discoverable as a labelled button"
        )
        usleep(300_000) // let the initial (clean) editor state settle
        XCTAssertFalse(save.isEnabled, "Save should start disabled while the document is clean")

        // Enter edit mode and modify the text.
        let editor = app.textViews.firstMatch
        XCTAssertTrue(
            editor.waitForExistence(timeout: 5),
            "Editor text surface should be exposed to accessibility"
        )
        editor.tap()
        let marker = "\nSaved by SyncMDUITests."
        editor.typeText(marker)

        // Save lights up only once the document is dirty.
        let saveEnabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isEnabled == true"),
            object: save
        )
        XCTAssertEqual(
            XCTWaiter().wait(for: [saveEnabled], timeout: 10),
            .completed,
            "Save should become enabled after an edit"
        )
        save.tap()

        // Save completes asynchronously and settles the editor back to its
        // clean state (the transient "SAVED" toast is too short-lived to
        // assert deterministically under XCUITest idle-waiting).
        let saveSettled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isEnabled == false"),
            object: save
        )
        XCTAssertEqual(
            XCTWaiter().wait(for: [saveSettled], timeout: 10),
            .completed,
            "Save should complete and return the editor to its clean state"
        )

        // Persisted state: leave the editor and reopen the file — the marker
        // survives because Save wrote through to the seeded vault.
        let back = app.navigationBars.firstMatch.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 5), "Editor should expose a back navigation control")
        back.tap()
        tap("app-launch.md", in: app)

        let reopened = app.textViews.firstMatch
        XCTAssertTrue(
            reopened.waitForExistence(timeout: 10),
            "Reopened file should expose its text to accessibility"
        )
        let reopenedContent = (reopened.value as? String) ?? ""
        XCTAssertTrue(
            reopenedContent.contains("Saved by SyncMDUITests."),
            "Reopened file should contain the saved edit (got: \(reopenedContent.prefix(120)))"
        )
    }

    // MARK: - Repo Clone Flow (Issue #19)

    /// Navigation alone exposes the publication scope and separate consent
    /// flow. The signed-out local fixture makes no GitHub requests, and this
    /// test intentionally never opens Files or starts a publication operation.
    func testPublishFolderEntryExplainsVisibilityChoiceBeforeFolderSelection() {
        let app = XCUIApplication()
        app.launchArguments = signedOutLaunchArguments(extra: ["-UITestCloneFixture"])
        app.launch()
        finishSignedOutEmptyLaunch(in: app)

        let addRepository = app.buttons["home.addRepository"].firstMatch
        tapWhenHittable(addRepository, in: app, message: "Add Repository should open the folder publication entry")
        XCTAssertTrue(app.staticTexts["Add a vault"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Open a repo folder"].exists, "Existing Git repositories retain their separate entry")

        let publication = app.buttons["addRepository.publishFolder"]
        tapWhenHittable(publication, in: app, message: "Publish a Folder should be discoverable separately from opening a repository")
        
        let chooseFolder = app.buttons["folderPublication.chooseFolder"]
        XCTAssertTrue(chooseFolder.waitForExistence(timeout: 5))
        XCTAssertTrue(chooseFolder.isEnabled, "Folder selection should be available before signing in")
        let scope = app.staticTexts["folderPublication.scope"]
        XCTAssertTrue(scope.exists)
        XCTAssertTrue(scope.label.contains("public or private repository"))
        XCTAssertTrue(scope.label.contains("personal GitHub account"))
        XCTAssertTrue(scope.label.contains("Nothing is uploaded until you tap"), "Opening this screen must not imply upload consent")
        XCTAssertTrue(app.staticTexts["folderPublication.localFiles"].label.contains("original folder"))
        XCTAssertFalse(app.buttons["folderPublication.prepare"].exists)
        XCTAssertFalse(app.buttons["folderPublication.publish"].exists, "No upload action is available before reviewing and preparing a folder")
        XCTAssertFalse(app.alerts["Error"].exists)
        attachScreenshot("Publish a Folder introduction", in: app)

        app.buttons["folderPublication.close"].tap()
        XCTAssertTrue(app.staticTexts["Add a vault"].waitForExistence(timeout: 5))
        tapFirstHittableButton(labeled: "Cancel", in: app)
        XCTAssertTrue(app.staticTexts["No vaults yet."].waitForExistence(timeout: 5), "Closing the publication entry must not register a repository")
    }

    /// Issue #19 clone-flow slice: from the signed-out repo list, add a
    /// repository by manual `file://` URL pointing at the `-UITestCloneFixture`
    /// bare remote (a REAL git repository seeded under /tmp), with `none`
    /// credentials — no network, no GitHub. Asserts the Add form's key controls
    /// are discoverable by label, the clone completes into the repo list, and
    /// the cloned repo's files are browsable.
    func testCloneFlowAddsRepositoryFromLocalFileRemote() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-SignedOutUITest",
            "-UITestCloneFixture",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US"
        ]
        app.launch()

        // Seeding completes in ContentView.onAppear, which may briefly flash
        // onboarding before the seeded (onboarded) state lands.
        if button(app, labels: ["SSH, token or another host"]).waitForExistence(timeout: 3) {
            completeOnboardingIfPresent(in: app)
            continueWithoutGitHubIfPresent(in: app)
        }

        // Signed-out empty repo list exposes its copy and Add action by label
        // (the label varies if a "previously cloned" ghost row is present).
        XCTAssertTrue(
            app.staticTexts["No vaults yet."].waitForExistence(timeout: 10),
            "Seeded signed-out repo list should expose the empty state copy"
        )
        let addRepository = app.buttons["home.addRepository"].firstMatch
        XCTAssertTrue(
            addRepository.waitForExistence(timeout: 10),
            "Repo list should expose the Add Repository action as a labelled button"
        )
        for _ in 0..<4 where !addRepository.isHittable { app.swipeUp() }
        addRepository.tap()

        // AddRepoView chrome is discoverable by label.
        XCTAssertTrue(
            app.staticTexts["Add a vault"].waitForExistence(timeout: 10),
            "Add Repository sheet should expose its titled chrome"
        )
        // Paste the local file remote into "Or paste a URL" and continue.
        // `GitRemoteURL.parse` accepts file:// URLs, so no invalid-URL note appears.
        let urlField = app.textFields["addRepository.url"]
        XCTAssertTrue(
            urlField.waitForExistence(timeout: 10),
            "Manual URL entry should expose a labelled text field"
        )
        for _ in 0..<4 where !urlField.isHittable { app.swipeUp() }
        urlField.tap()
        urlField.typeText("file:///tmp/syncmd-uitest-fixtures/bare-remote.git")
        urlField.typeText("\n") // submits the URL and moves to the remote step
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Invalid URL")).firstMatch
                .waitForExistence(timeout: 1),
            "A file:// remote URL should validate"
        )

        // Configuration and authentication sections surface by label. The
        // "No Authentication" method is the credential-free default for a
        // non-GitHub remote; author defaults arrive from the seeded state.
        XCTAssertTrue(
            app.staticTexts["BRANCH"].waitForExistence(timeout: 10),
            "Configuration section should expose the Branch field label"
        )
        let noAuthentication = app.buttons["None"]
        XCTAssertTrue(
            noAuthentication.waitForExistence(timeout: 10),
            "Credential-free (None) sign-in method should be discoverable by label"
        )
        for _ in 0..<6 where !noAuthentication.isHittable { app.swipeUp() }
        noAuthentication.tap()
        XCTAssertTrue(
            app.staticTexts["CLONE TO"].exists,
            "Clone location section should be exposed to accessibility"
        )

        // Submit: Add & Clone Repository runs a real libgit2 clone against the
        // local bare remote with `none` credentials.
        let addAndClone = app.buttons["addRepository.addAndClone"]
        XCTAssertTrue(
            addAndClone.waitForExistence(timeout: 10),
            "Add & Clone action should be discoverable as a labelled button"
        )
        let cloneEnabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isEnabled == true"),
            object: addAndClone
        )
        XCTAssertEqual(
            XCTWaiter().wait(for: [cloneEnabled], timeout: 10),
            .completed,
            "Add & Clone should be enabled for a valid file:// remote with no credentials"
        )
        for _ in 0..<6 where !addAndClone.isHittable { app.swipeUp() }
        addAndClone.tap()

        // The clone lands the repo in the list. Wait for the stable cloned
        // state (the transient syncing badge is too short-lived to assert).
        let repoCard = app.staticTexts["bare-remote"]
        XCTAssertTrue(
            repoCard.waitForExistence(timeout: 20),
            "Cloned repository should appear in the repo list"
        )
        let cloneSettled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: app.staticTexts["syncing"]
        )
        XCTAssertEqual(
            XCTWaiter().wait(for: [cloneSettled], timeout: 30),
            .completed,
            "Clone should settle (syncing indicator should clear)"
        )
        tap("bare-remote", in: app)

        // The cloned repo opens with its health card and file browser, and the
        // cloned files are browsable — proving the clone wrote real content.
        XCTAssertTrue(
            app.staticTexts["vault.title"].waitForExistence(timeout: 10),
            "Cloned repo should land in the vault view"
        )
        openFilesTab(in: app)
        XCTAssertTrue(
            app.staticTexts["README.md"].waitForExistence(timeout: 10),
            "File browser should list the cloned README.md"
        )
        XCTAssertTrue(
            app.staticTexts["notes"].exists,
            "File browser should list the cloned notes directory"
        )
    }

    // MARK: - Conflict Resolver (Issue #19)

    /// Issue #19 conflict-resolver slice: the `-UITestConflictFixture` launch
    /// arg seeds a real working copy whose local commit diverged from its
    /// local bare remote. Pull reports divergence, Merge produces a genuine
    /// conflict, and the resolver's controls (ours/theirs panes, USE
    /// OURS/THEIRS, RESOLVE, confirm) are discoverable by label. Resolving
    /// with theirs stages a real change and clears the conflict (Conflict
    /// Center: "All conflicts resolved") with the Abort escape hatch still
    /// discoverable. No network, no credentials, no pushes.
    func testConflictResolverControlsDiscoverableAndKeepTheirsClearsConflict() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestConflictFixture",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US"
        ]
        app.launch()

        // Seeded divergent repo is in the list; open it.
        tap("conflict-fixture", in: app)
        XCTAssertTrue(
            app.staticTexts["vault.title"].waitForExistence(timeout: 10),
            "Seeded repo should open into the vault view"
        )

        // The vault reads the fixture's ahead/behind on open and shows the
        // diverged state up front, with "Bring theirs in" (merge) and Rebase.
        let merge = app.buttons["Bring theirs in"].firstMatch
        XCTAssertTrue(
            merge.waitForExistence(timeout: 20),
            "Diverged vault should offer Bring theirs in as a labelled button"
        )
        XCTAssertTrue(
            app.buttons["Rebase"].firstMatch.exists,
            "Diverged vault should offer Rebase as a labelled button"
        )

        // Merging the diverged fixture produces a genuine conflict session.
        let mergeReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isEnabled == true AND isHittable == true"),
            object: merge
        )
        XCTAssertEqual(
            XCTWaiter().wait(for: [mergeReady], timeout: 10),
            .completed,
            "Bring theirs in should become enabled and tappable"
        )
        merge.tap()
        XCTAssertTrue(
            app.staticTexts[
                "Merge has conflicts — tap a conflicted file to resolve"
            ].waitForExistence(timeout: 20),
            "Merging the fixture should surface the conflict outcome"
        )

        // The conflicted file is listed; its row exposes the conflict state
        // through its accessibility label (path + status summary + CONFLICT
        // badge are combined by SwiftUI into the row button's label).
        let conflictedRowButton = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "notes/shared.md,")
        ).firstMatch
        XCTAssertTrue(
            conflictedRowButton.waitForExistence(timeout: 10),
            "Conflicted file should be listed in Changes as a labelled row"
        )
        XCTAssertTrue(
            conflictedRowButton.label.localizedCaseInsensitiveContains("conflict"),
            "Conflicted file row should expose its conflict state by label (got: \(conflictedRowButton.label))"
        )

        // Open the resolver by tapping the conflicted file.
        for _ in 0..<4 where !conflictedRowButton.isHittable { app.swipeUp() }
        conflictedRowButton.tap()

        // Both versions are discoverable by label.
        XCTAssertTrue(
            app.staticTexts["This iPhone"].waitForExistence(timeout: 10),
            "This iPhone's version should be discoverable by label"
        )
        // A file:// remote has no hosting service name, so its side reads "Remote".
        XCTAssertTrue(app.staticTexts["Remote"].exists, "Remote version should be discoverable by label")
        XCTAssertTrue(app.buttons["Keep both"].exists, "Each conflicting section offers Keep both")
        XCTAssertTrue(app.buttons["Keep this iPhone's version"].exists, "Ours picker should be labelled")
        XCTAssertTrue(app.buttons["Edit by hand"].exists, "Manual resolution should stay available")

        // Resolve by keeping the remote version (which differs from HEAD, so
        // the staged resolution surfaces as a change); it opens the confirmation.
        let useTheirs = app.buttons["Keep the remote version"]
        XCTAssertTrue(useTheirs.exists, "Theirs picker should be labelled")
        for _ in 0..<6 where !useTheirs.isHittable { app.swipeUp() }
        useTheirs.tap()

        XCTAssertTrue(
            app.staticTexts["Mark as resolved?"].waitForExistence(timeout: 10),
            "Resolve should present a discoverable confirmation modal"
        )
        // The toolbar RESOLVE and the modal's confirm share a label; the modal
        // button sits below the navigation bar, so pick the lower match.
        tapLowermostButton(labeled: "Resolve", in: app)

        // Resolution completes and dismisses back to the vault view. The
        // stable end state: the conflict is cleared (staged), verified via the
        // Git sheet's Conflict Center.
        XCTAssertTrue(
            app.staticTexts["vault.title"].waitForExistence(timeout: 15),
            "Resolving should dismiss back to the vault view"
        )
        // The staged resolution is an async change scan away; wait until the
        // Commit & Push row is actually enabled before opening the Git sheet.
        let commitPush = app.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] %@", "Commit & push")
        ).firstMatch
        XCTAssertTrue(
            commitPush.waitForExistence(timeout: 10),
            "Vault view should expose the Commit & Push action after resolving"
        )
        let commitPushEnabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isEnabled == true"),
            object: commitPush
        )
        XCTAssertEqual(
            XCTWaiter().wait(for: [commitPushEnabled], timeout: 15),
            .completed,
            "Commit & Push should become enabled once the staged resolution is scanned"
        )
        // Commit & push now opens the commit sheet; the Conflict Center
        // lives in Git Tools.
        openGitTab(in: app)
        let tools = app.buttons["Git Tools"]
        XCTAssertTrue(reveal(tools, in: app), "Git Tools should stay reachable from the Git tab")
        tools.tap()
        XCTAssertTrue(
            app.navigationBars.staticTexts["Git Tools"].waitForExistence(timeout: 10),
            "Git Tools should open the Git control sheet"
        )

        let allResolved = app.staticTexts["All conflicts resolved. Complete or abort the merge."]
        var found = allResolved.exists
        for _ in 0..<6 where !found {
            app.swipeUp()
            found = allResolved.exists
        }
        XCTAssertTrue(
            found,
            "Conflict Center should report all conflicts resolved after the keep-theirs resolution"
        )
        XCTAssertTrue(
            app.buttons["Abort merge"].exists,
            "Conflict Center should keep the Abort Merge escape hatch discoverable by label"
        )
    }

    func testConflictManualDraftSurvivesRepeatedEntryAndCancelledResolution() {
        let app = XCUIApplication()
        app.launchArguments = signedOutLaunchArguments(extra: ["-UITestConflictFixture"])
        app.launch()
        tap("conflict-fixture", in: app)
        let merge = app.buttons["Bring theirs in"]
        tapWhenHittable(merge, in: app, message: "Fixture should offer a local merge")
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "notes/shared.md,")).firstMatch
        XCTAssertTrue(reveal(row, in: app))
        row.tap()

        let manual = app.buttons["Edit by hand"]
        XCTAssertTrue(reveal(manual, in: app))
        manual.tap()
        let result = app.textViews.firstMatch
        XCTAssertTrue(reveal(result, in: app))
        result.tap()
        result.typeText("\nQA manual draft 20261107\n")
        let draft = result.value as? String
        XCTAssertTrue(draft?.contains("QA manual draft 20261107") == true)

        // This used to remain visible and silently regenerate the result.
        if manual.exists {
            XCTAssertTrue(reveal(manual, in: app))
            manual.tap()
        }
        XCTAssertEqual(result.value as? String, draft, "Entering manual mode again must not erase typed resolution text")
        XCTAssertFalse(manual.exists, "The mode-entry action should disappear once editing")
        XCTAssertFalse(app.buttons["Keep both"].isEnabled, "Section choices must not overwrite the manual draft")
        XCTAssertFalse(app.buttons["Keep the remote version"].isEnabled)
        XCTAssertFalse(app.buttons["Keep this iPhone's version"].isEnabled)

        // Opening and cancelling confirmation must also retain the exact draft.
        tapLowermostButton(labeled: "Resolve", in: app)
        XCTAssertTrue(app.staticTexts["Mark as resolved?"].waitForExistence(timeout: 5))
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertEqual(result.value as? String, draft)
        XCTAssertFalse(app.staticTexts["Mark as resolved?"].exists)

        app.buttons["Abort"].firstMatch.tap()
        let abort = app.buttons["Abort merge"]
        XCTAssertTrue(abort.waitForExistence(timeout: 5))
        abort.tap()
        XCTAssertTrue(app.staticTexts["vault.title"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Bring theirs in"].exists, "Aborting restores the original diverged state")
        XCTAssertFalse(app.staticTexts["Merge has conflicts — tap a conflicted file to resolve"].exists,
                       "A completed abort must not tell the user to resolve nonexistent conflicts")
    }

    // MARK: - Rebase Conflict Session (Issue #19)

    /// Issue #19 rebase-session slice (extends the merge conflict-resolver
    /// test): the same `-UITestConflictFixture` divergent working copy drives
    /// a genuine REBASE conflict session. Pull reports divergence, REBASE
    /// replays the local commit onto the diverged remote and conflicts on
    /// `notes/shared.md` with rebase-flavored outcome copy, the SAME resolver
    /// path (keep theirs) clears the conflict, and the Git sheet's Conflict
    /// Center reports "All conflicts resolved" with CONTINUE REBASE / ABORT
    /// REBASE escape hatches. ABORT REBASE (local `git rebase --abort`, never
    /// a push) is the sanctioned exit: it must return the vault to a stable,
    /// healthy state with the repository still listed. Continue Rebase,
    /// Complete Merge, and every push path are NEVER tapped.
    func testRebaseConflictSessionResolvableAndAbortReturnsCleanState() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestConflictFixture",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US"
        ]
        app.launch()

        // Seeded divergent repo is in the list; open it.
        tap("conflict-fixture", in: app)
        XCTAssertTrue(
            app.staticTexts["vault.title"].waitForExistence(timeout: 10),
            "Seeded repo should open into the vault view"
        )

        // The vault reads the fixture's ahead/behind on open and shows the
        // diverged state up front, with Rebase next to "Bring theirs in".
        let rebase = app.buttons["Rebase"].firstMatch
        XCTAssertTrue(
            rebase.waitForExistence(timeout: 20),
            "Diverged vault should expose the Rebase action as a labelled button"
        )

        // Wait for enabled, not merely hittable, while the open-time refresh runs.
        let rebaseReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isEnabled == true AND isHittable == true"),
            object: rebase
        )
        XCTAssertEqual(
            XCTWaiter().wait(for: [rebaseReady], timeout: 15),
            .completed,
            "Rebase action should become enabled and tappable"
        )
        rebase.tap()

        // Rebase replays the local commit onto origin/main and conflicts on
        // notes/shared.md — the rebase-flavored outcome copy surfaces.
        XCTAssertTrue(
            app.staticTexts[
                "Rebase has conflicts — resolve them, then continue rebase"
            ].waitForExistence(timeout: 20),
            "Rebasing the fixture should surface the rebase conflict outcome"
        )

        // The conflicted file is listed; its row exposes the conflict state
        // through its combined accessibility label (same technique as the
        // merge test).
        let conflictedRowButton = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "notes/shared.md,")
        ).firstMatch
        XCTAssertTrue(
            conflictedRowButton.waitForExistence(timeout: 10),
            "Conflicted file should be listed in Changes as a labelled row"
        )
        XCTAssertTrue(
            conflictedRowButton.label.localizedCaseInsensitiveContains("conflict"),
            "Conflicted file row should expose its conflict state by label (got: \(conflictedRowButton.label))"
        )

        // Open the resolver by tapping the conflicted file.
        for _ in 0..<4 where !conflictedRowButton.isHittable { app.swipeUp() }
        conflictedRowButton.tap()

        // Both versions are discoverable by label.
        XCTAssertTrue(
            app.staticTexts["This iPhone"].waitForExistence(timeout: 10),
            "This iPhone's version should be discoverable by label"
        )
        // A file:// remote has no hosting service name, so its side reads "Remote".
        XCTAssertTrue(app.staticTexts["Remote"].exists, "Remote version should be discoverable by label")
        XCTAssertTrue(app.buttons["Keep both"].exists, "Each conflicting section offers Keep both")
        XCTAssertTrue(app.buttons["Keep this iPhone's version"].exists, "Ours picker should be labelled")
        XCTAssertTrue(app.buttons["Edit by hand"].exists, "Manual resolution should stay available")

        // Resolve by keeping the remote version (which differs from HEAD, so
        // the staged resolution surfaces as a change); it opens the confirmation.
        let useTheirs = app.buttons["Keep the remote version"]
        XCTAssertTrue(useTheirs.exists, "Theirs picker should be labelled")
        for _ in 0..<6 where !useTheirs.isHittable { app.swipeUp() }
        useTheirs.tap()

        XCTAssertTrue(
            app.staticTexts["Mark as resolved?"].waitForExistence(timeout: 10),
            "Resolve should present a discoverable confirmation modal"
        )
        // The toolbar RESOLVE and the modal's confirm share a label; the modal
        // button sits below the navigation bar, so pick the lower match.
        tapLowermostButton(labeled: "Resolve", in: app)

        // Resolution completes and dismisses back to the vault view. Open the
        // Git control sheet via the vault's Commit & Push row (never tapped
        // inside the sheet); the staged theirs-resolution is an async change
        // scan away, so wait for the row to be enabled first (merge-test rule).
        XCTAssertTrue(
            app.staticTexts["vault.title"].waitForExistence(timeout: 15),
            "Resolving should dismiss back to the vault view"
        )
        let commitPush = app.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] %@", "Commit & push")
        ).firstMatch
        XCTAssertTrue(
            commitPush.waitForExistence(timeout: 10),
            "Vault view should expose the Commit & Push row after resolving"
        )
        let commitPushEnabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isEnabled == true"),
            object: commitPush
        )
        XCTAssertEqual(
            XCTWaiter().wait(for: [commitPushEnabled], timeout: 15),
            .completed,
            "Commit & Push row should become enabled once the staged resolution is scanned"
        )
        // Commit & push opens the commit sheet; the Conflict Center lives in Git Tools.
        openGitTab(in: app)
        let tools = app.buttons["Git Tools"]
        XCTAssertTrue(reveal(tools, in: app), "Git Tools should stay reachable from the Git tab")
        tools.tap()
        XCTAssertTrue(
            app.navigationBars.staticTexts["Git Tools"].waitForExistence(timeout: 10),
            "Git Tools should open the Git control sheet"
        )

        // Rebase-flavored stable state: the Conflict Center reports all
        // conflicts resolved with both Continue and Abort Rebase escape
        // hatches discoverable as labelled (uppercased) buttons. Continue
        // Rebase is asserted discoverable but NEVER tapped (it pushes).
        let allResolved = app.staticTexts["All conflicts resolved. Continue or abort the rebase."]
        var found = allResolved.exists
        for _ in 0..<8 where !found {
            app.swipeUp()
            found = allResolved.exists
        }
        XCTAssertTrue(
            found,
            "Conflict Center should report all conflicts resolved for the rebase session"
        )
        XCTAssertTrue(
            app.buttons["Continue rebase"].firstMatch.exists,
            "Conflict Center should expose Continue Rebase as a labelled button"
        )
        let abortRebase = app.buttons["Abort rebase"].firstMatch
        XCTAssertTrue(
            abortRebase.exists,
            "Conflict Center should expose Abort Rebase as a labelled button"
        )

        // Abort is the sanctioned escape hatch: a local `git rebase --abort`
        // that never pushes. It must clear the conflict session (Conflict
        // Center and its buttons disappear) and leave a stable state behind.
        for _ in 0..<6 where !abortRebase.isHittable { app.swipeUp() }
        let abortReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isEnabled == true AND isHittable == true"),
            object: abortRebase
        )
        XCTAssertEqual(
            XCTWaiter().wait(for: [abortReady], timeout: 15),
            .completed,
            "Abort Rebase should become enabled and tappable"
        )
        abortRebase.tap()

        let sessionCleared = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: allResolved
        )
        XCTAssertEqual(
            XCTWaiter().wait(for: [sessionCleared], timeout: 20),
            .completed,
            "Aborting the rebase should clear the Conflict Center"
        )
        XCTAssertFalse(
            app.buttons["Abort rebase"].exists,
            "Abort Rebase should disappear once the rebase session is cleared"
        )

        // Close the Git sheet; the vault returns healthy with the stable
        // post-abort diverged banner (abort restores the pre-rebase state —
        // local and remote still diverge, nothing was merged or pushed).
        tapFirstHittableButton(labeled: "Close", in: app)
        XCTAssertTrue(
            app.staticTexts["vault.title"].waitForExistence(timeout: 15),
            "Vault should remain healthy after aborting the rebase"
        )
        XCTAssertTrue(
            app.staticTexts["Rebase aborted. Local and remote still diverge."].waitForExistence(timeout: 10),
            "Post-abort state should surface the stable diverged banner copy"
        )

        // The repository list still lists the fixture repository.
        let back = app.navigationBars.firstMatch.buttons.element(boundBy: 0)
        XCTAssertTrue(
            back.waitForExistence(timeout: 10),
            "Vault should expose a back navigation control"
        )
        back.tap()
        XCTAssertTrue(
            app.staticTexts["conflict-fixture"].waitForExistence(timeout: 15),
            "Repo list should still list the conflict-fixture repository"
        )
    }

    // MARK: - Signed-Out App Settings Access

    /// Regression test for the simulator-QA finding: users who chose
    /// "Continue without GitHub" previously had no route to App Settings even
    /// though Background Sync and manual repository features support non-GitHub remotes.
    func testSignedOutUserCanOpenAppSettingsAndSeeBackgroundSync() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-SignedOutUITest",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US"
        ]
        app.launch()

        completeOnboardingIfPresent(in: app)
        continueWithoutGitHubIfPresent(in: app)

        // Signed-out toolbar exposes both 44pt actions.
        let signIn = app.buttons["Sign in with GitHub"]
        let appSettings = app.buttons["App Settings"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 10), "Signed-out Sign In toolbar action should exist")
        XCTAssertTrue(appSettings.waitForExistence(timeout: 10), "Signed-out App Settings toolbar action should exist")
        let appSettingsIsHittable = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isHittable == true"),
            object: appSettings
        )
        XCTAssertEqual(
            XCTWaiter().wait(for: [appSettingsIsHittable], timeout: 10),
            .completed,
            "Signed-out App Settings toolbar action should become tappable"
        )

        appSettings.tap()

        let settingsSignIn = app.buttons["Sign in with GitHub"]
        XCTAssertTrue(settingsSignIn.waitForExistence(timeout: 10), "App Settings should offer GitHub sign-in when signed out")
        XCTAssertTrue(
            app.staticTexts["BACKGROUND SYNC"].exists || app.buttons["Background Sync"].exists,
            "Background Sync should be available from signed-out App Settings"
        )

        let done = app.buttons["Done"]
        if done.waitForExistence(timeout: 3) {
            done.tap()
        }
    }

    // MARK: - Push Sync Settings Surface (Issue #19)

    /// Issue #19 Push Sync slice (assert-only): the per-repository Settings
    /// sheet exposes the Push Sync notification preference — its section
    /// header, the "Notify when GitHub changes" toggle, and the relay privacy
    /// disclosure — all discoverable by label, with the toggle off by default
    /// (the unset `pushSyncEnabled` UserDefaults key reads false). The Push
    /// Sync surface lives in SettingsView (the per-repo sheet opened from a
    /// vault's Settings gear; the installation-global surface is covered by a
    /// separate test below. This launches signed-out with the local conflict fixture, which seeds
    /// `isSignedIn == false` plus one credential-free local repository — no
    /// network, no sign-in, no APNs. The toggle is NEVER tapped: enabling it
    /// drives APNs registration (an external-service path).
    func testPushSyncSettingsSurfaceDiscoverableWithRelayDisclosure() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-SignedOutUITest",
            "-UITestConflictFixture",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US"
        ]
        app.launch()

        // Seeding completes in ContentView.onAppear, which may briefly flash
        // onboarding before the seeded (onboarded) state lands (clone-test
        // rule for the same launch-arg composition).
        if button(app, labels: ["SSH, token or another host"]).waitForExistence(timeout: 3) {
            completeOnboardingIfPresent(in: app)
            continueWithoutGitHubIfPresent(in: app)
        }

        // Open the seeded (signed-out, credential-free) repository.
        tap("conflict-fixture", in: app)
        XCTAssertTrue(
            app.staticTexts["vault.title"].waitForExistence(timeout: 10),
            "Seeded repo should open into the vault view"
        )

        // The vault's ⋯ menu opens the per-repo SettingsView sheet.
        let moreOptions = app.buttons["More vault options"]
        XCTAssertTrue(moreOptions.waitForExistence(timeout: 10), "Vault should expose its options menu")
        moreOptions.tap()
        let settingsGear = app.buttons["Vault settings"]
        XCTAssertTrue(
            settingsGear.waitForExistence(timeout: 10),
            "Vault should expose the per-repo Settings action as a labelled button"
        )
        settingsGear.tap()

        // Wait for the sheet's stable leading content: BSectionHeader
        // uppercases section titles, so the first section reads REPOSITORY.
        XCTAssertTrue(
            app.staticTexts["REPOSITORY"].waitForExistence(timeout: 10),
            "Settings sheet should expose its leading Repository section header"
        )

        // Push Sync sits below Repository / Authentication / Git Author /
        // Storage / Sync Info / Background Sync — scroll gently within the
        // sheet until its section header is exposed (label-based, never
        // positional).
        let pushSyncHeader = app.staticTexts["PUSH SYNC"]
        var found = pushSyncHeader.exists
        for _ in 0..<10 where !found {
            app.swipeUp()
            found = pushSyncHeader.exists
        }
        XCTAssertTrue(
            found,
            "Settings sheet should expose the PUSH SYNC section header to accessibility"
        )

        // The notification toggle is discoverable by its label (switch
        // elements carry the Toggle's text as their accessibility label).
        let notifyToggle = app.switches.matching(
            NSPredicate(format: "label BEGINSWITH 'Notify when GitHub changes'")
        ).firstMatch
        var toggleFound = notifyToggle.exists
        for _ in 0..<6 where !toggleFound {
            app.swipeUp()
            toggleFound = notifyToggle.exists
        }
        XCTAssertTrue(
            toggleFound,
            "Push Sync should expose the Notify when GitHub changes toggle by label"
        )

        // Off by default: PushSyncManager.isEnabled reads the
        // `pushSyncEnabled` UserDefaults key, and an unset key reads false.
        // Assert-only — the toggle is never tapped.
        let toggleValue = (notifyToggle.value as? String ?? "").lowercased()
        XCTAssertTrue(
            ["0", "off", "false"].contains(toggleValue),
            "Notify when GitHub changes should be off by default (got: \(toggleValue))"
        )

        // The relay privacy disclosure is present as static text (CONTAINS
        // query for the long multi-sentence copy, pinned-copy rule).
        let disclosure = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS 'The relay stores repository names, GitHub installation and account identifiers'")
        ).firstMatch
        var disclosureFound = disclosure.exists
        for _ in 0..<6 where !disclosureFound {
            app.swipeUp()
            disclosureFound = disclosure.exists
        }
        XCTAssertTrue(
            disclosureFound,
            "Push Sync should disclose the relay privacy copy as accessibility text"
        )

        // Close via Cancel — SettingsView's side-effect-free dismiss (Save
        // would write repo settings) — and confirm the stable return states:
        // back in the vault, then the repo list still lists the fixture.
        tapFirstHittableButton(labeled: "Cancel", in: app)
        XCTAssertTrue(
            app.staticTexts["vault.title"].waitForExistence(timeout: 15),
            "Cancel should close the settings sheet back to the vault"
        )
        let back = app.navigationBars.firstMatch.buttons.element(boundBy: 0)
        XCTAssertTrue(
            back.waitForExistence(timeout: 10),
            "Vault should expose a back navigation control"
        )
        back.tap()
        XCTAssertTrue(
            app.staticTexts["conflict-fixture"].waitForExistence(timeout: 15),
            "Repo list should still list the conflict-fixture repository"
        )
    }

    // MARK: - Push Sync Global Settings Surface

    /// The Push Sync toggle is installation-global (`PushSyncManager.shared`),
    /// while a GitHub App installation authorizes push events once per account
    /// or organization. App Settings exposes it even for signed-out
    /// users with no repositories yet. Assert-only: the toggle is NEVER tapped
    /// (enabling drives APNs registration, an external-service path).
    func testPushSyncGlobalSurfaceInAppSettings() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-SignedOutUITest",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US"
        ]
        app.launch()

        completeOnboardingIfPresent(in: app)
        continueWithoutGitHubIfPresent(in: app)

        let appSettings = app.buttons["App Settings"]
        XCTAssertTrue(
            appSettings.waitForExistence(timeout: 10),
            "Signed-out App Settings toolbar action should exist"
        )
        appSettings.tap()

        XCTAssertTrue(
            app.buttons["Sign in with GitHub"].waitForExistence(timeout: 10),
            "App Settings should offer GitHub sign-in when signed out"
        )

        // Push Sync lives behind the "Push notifications from GitHub" row.
        let pushRow = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Push notifications from GitHub")
        ).firstMatch
        XCTAssertTrue(
            reveal(pushRow, in: app),
            "App Settings should expose the Push notifications from GitHub row"
        )
        pushRow.tap()

        let toggle = app.switches.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Notify when GitHub changes")
        ).firstMatch
        XCTAssertTrue(
            toggle.waitForExistence(timeout: 10),
            "Global Push Sync toggle should be discoverable by label"
        )
        let toggleValue = (toggle.value as? String ?? "").lowercased()
        XCTAssertTrue(
            ["0", "off", "false"].contains(toggleValue),
            "Push Sync should be off by default (got \(toggleValue))"
        )

        let disclosure = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "The relay stores repository names, GitHub installation and account identifiers")
        ).firstMatch
        XCTAssertTrue(
            reveal(disclosure, in: app),
            "Relay disclosure copy should be present on the global surface"
        )
        let scopeDisclosure = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Choose all repositories to include future repositories automatically")
        ).firstMatch
        XCTAssertTrue(
            reveal(scopeDisclosure, in: app),
            "Global surface should state it covers all cloned GitHub repositories"
        )

        // Back out of the Push Sync screen, then close via Done and confirm
        // the stable return to the repo list.
        let back = app.buttons["BackButton"].firstMatch
        if back.waitForExistence(timeout: 3) { back.tap() }
        tapFirstHittableButton(labeled: "Done", in: app)
        XCTAssertTrue(
            app.buttons["App Settings"].waitForExistence(timeout: 10),
            "Done should close App Settings back to the repo list"
        )
    }

    private func signedOutLaunchArguments(extra: [String] = []) -> [String] {
        [
            "-SignedOutUITest",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US"
        ] + extra
    }

    private func finishSignedOutEmptyLaunch(in app: XCUIApplication) {
        let emptyState = app.staticTexts["No vaults yet."]
        if !emptyState.waitForExistence(timeout: 3) {
            completeOnboardingIfPresent(in: app)
            continueWithoutGitHubIfPresent(in: app)
        }
        XCTAssertTrue(
            emptyState.waitForExistence(timeout: 10)
                || app.staticTexts["No Repositories"].exists,
            "Background Sync behavior must run with no managed repositories"
        )
    }

    private func finishConflictFixtureLaunch(in app: XCUIApplication) {
        if button(app, labels: ["SSH, token or another host"]).waitForExistence(timeout: 3) {
            completeOnboardingIfPresent(in: app)
            continueWithoutGitHubIfPresent(in: app)
        }
        XCTAssertTrue(
            app.staticTexts["conflict-fixture"].waitForExistence(timeout: 15),
            "The local file:// conflict fixture should be present"
        )
    }

    /// Opens App Settings and its Background Sync sheet using only labelled
    /// controls, scrolling whichever duplicate-free row is currently hidden.
    @discardableResult
    private func openBackgroundSyncSettings(in app: XCUIApplication) -> XCUIElement {
        let appSettings = app.buttons["App Settings"].firstMatch
        tapWhenHittable(appSettings, in: app, message: "App Settings should be available")
        XCTAssertTrue(
            app.buttons["Sign in with GitHub"].waitForExistence(timeout: 10),
            "Signed-out App Settings should finish presenting"
        )

        let row = app.buttons.matching(
            NSPredicate(format: "label == %@", "Background Sync")
        ).firstMatch
        tapWhenHittable(row, in: app, message: "Background Sync row should be tappable by label")
        XCTAssertTrue(
            app.buttons["Done"].firstMatch.waitForExistence(timeout: 10),
            "Background Sync settings should expose its Done toolbar control"
        )

        // On: the global switch. Off: the "Turn on Background Sync" card,
        // which opens the upgrade sheet instead of a switch.
        let globalToggle = backgroundSyncSwitch(
            in: app,
            labelPrefix: "Enable Background Sync"
        )
        XCTAssertTrue(
            waitUntil(timeout: 10) { globalToggle.exists || self.backgroundSyncTurnOnCard(in: app).exists },
            "Background Sync settings should show its global switch or the Turn on card"
        )
        return globalToggle
    }

    private func backgroundSyncTurnOnCard(in app: XCUIApplication) -> XCUIElement {
        app.buttons["backgroundSync.turnOn"].firstMatch
    }

    private func assertBackgroundSyncOff(in app: XCUIApplication, _ message: String) {
        XCTAssertTrue(reveal(backgroundSyncTurnOnCard(in: app), in: app), message)
        XCTAssertFalse(
            backgroundSyncSwitch(in: app, labelPrefix: "Enable Background Sync").exists,
            "\(message) (no global switch while off)"
        )
    }

    /// Opens the upgrade sheet from the off state and declines with "Not now".
    private func cancelBackgroundSyncTurnOn(in app: XCUIApplication) {
        tapWhenHittable(backgroundSyncTurnOnCard(in: app), in: app, message: "Turn on Background Sync should be tappable")
        let confirm = app.buttons["backgroundSyncUpgrade.turnOn"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 10), "Turning on should present the Background Sync sheet")
        tapFirstHittableButton(labeled: "Not now", in: app)
        XCTAssertTrue(waitUntil(timeout: 5) { !confirm.exists }, "Not now should dismiss the Background Sync sheet")
    }

    /// Opens the upgrade sheet, confirms with its defaults (pull on, push
    /// off) and answers the notification prompt it raises.
    @discardableResult
    private func turnOnBackgroundSync(in app: XCUIApplication) -> XCUIElement {
        tapWhenHittable(backgroundSyncTurnOnCard(in: app), in: app, message: "Turn on Background Sync should be tappable")
        let confirm = app.buttons["backgroundSyncUpgrade.turnOn"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 10), "Turning on should present the Background Sync sheet")
        tapWhenHittable(confirm, in: app, message: "The sheet's Turn on Background Sync should be tappable")
        dismissNotificationPromptIfPresent()
        let globalToggle = backgroundSyncSwitch(in: app, labelPrefix: "Enable Background Sync")
        XCTAssertTrue(reveal(globalToggle, in: app), "Turning on should reveal the global switch")
        return globalToggle
    }

    /// Background Sync asks for notification permission when it turns on.
    private func dismissNotificationPromptIfPresent() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for label in ["Don’t Allow", "Don't Allow"] {
            let button = springboard.buttons[label]
            if button.waitForExistence(timeout: 3) {
                button.tap()
                return
            }
        }
    }

    private func closeBackgroundSyncAndAppSettings(in app: XCUIApplication) {
        tapFirstHittableButton(labeled: "Done", in: app)
        XCTAssertTrue(
            app.buttons["Background Sync"].firstMatch.waitForExistence(timeout: 10),
            "Done should close Background Sync settings back to App Settings"
        )
        tapFirstHittableButton(labeled: "Done", in: app)
        XCTAssertTrue(
            app.buttons["App Settings"].firstMatch.waitForExistence(timeout: 10),
            "Done should close App Settings"
        )
    }

    private func reopenBackgroundSyncFromAppSettings(in app: XCUIApplication) -> XCUIElement {
        tapFirstHittableButton(labeled: "Done", in: app)
        let row = app.buttons["Background Sync"].firstMatch
        XCTAssertTrue(
            row.waitForExistence(timeout: 10),
            "Done should close Background Sync settings back to App Settings"
        )
        tapWhenHittable(row, in: app, message: "Background Sync row should reopen by label")
        XCTAssertTrue(
            app.buttons["Done"].firstMatch.waitForExistence(timeout: 10),
            "Reopened Background Sync settings should expose Done"
        )
        let globalToggle = backgroundSyncSwitch(in: app, labelPrefix: "Enable Background Sync")
        XCTAssertTrue(
            waitUntil(timeout: 10) { globalToggle.exists || self.backgroundSyncTurnOnCard(in: app).exists },
            "Reopened Background Sync settings should show its global switch or the Turn on card"
        )
        return globalToggle
    }

    private func openRepositorySettingsAndRevealBackgroundSync(in app: XCUIApplication) -> XCUIElement {
        // Vault settings live in the vault's ⋯ menu.
        let menu = app.buttons["More vault options"].firstMatch
        tapWhenHittable(menu, in: app, message: "The vault's options menu should be tappable by label")
        let settings = app.buttons["Vault settings"].firstMatch
        tapWhenHittable(settings, in: app, message: "Repository Settings should be tappable by label")
        XCTAssertTrue(
            app.staticTexts["REPOSITORY"].waitForExistence(timeout: 10),
            "Repository Settings should finish presenting"
        )
        let inclusionToggle = backgroundSyncSwitch(
            in: app,
            labelPrefix: "Include in Background Sync"
        )
        XCTAssertTrue(
            reveal(inclusionToggle, in: app),
            "Repository Settings should expose inclusion by accessibility label"
        )
        return inclusionToggle
    }

    private func backgroundSyncSwitch(in app: XCUIApplication, labelPrefix: String) -> XCUIElement {
        app.switches.matching(
            NSPredicate(format: "label BEGINSWITH %@", labelPrefix)
        ).firstMatch
    }

    /// Forces the runtime through its public UI disable path. If global mode
    /// already appears off, it is enabled (with consent) and disabled once so
    /// stale hidden pull/push defaults cannot leak in from an earlier run.
    private func normalizeBackgroundSyncOff(globalToggle: XCUIElement, in app: XCUIApplication) {
        // Reach the on state first (through the sheet when off), then turn
        // off: disabling resets both action preferences to known defaults.
        var toggle = globalToggle
        if !toggle.exists {
            toggle = turnOnBackgroundSync(in: app)
        }
        assertSwitch(toggle, isOn: true, "Normalization should reach the enabled state")

        setSwitchDirectly(
            toggle,
            to: false,
            in: app,
            message: "Normalization should finish with global mode off"
        )
        let pull = backgroundSyncSwitch(in: app, labelPrefix: "Pull remote changes")
        let push = backgroundSyncSwitch(in: app, labelPrefix: "Commit & push mine")
        XCTAssertTrue(
            waitUntil(timeout: 5) { !pull.exists && !push.exists },
            "Normalization should reset and remove both automatic action controls"
        )
        assertBackgroundSyncOff(in: app, "Normalization should end on the Turn on Background Sync state")
    }

    private func assertBrandedConfirmation(title: String, in app: XCUIApplication) {
        XCTAssertTrue(
            app.staticTexts[title].waitForExistence(timeout: 10),
            "Expected branded confirmation titled: \(title)"
        )
        XCTAssertTrue(
            app.buttons["Cancel"].firstMatch.exists,
            "Branded confirmation should expose a labelled Cancel button"
        )
    }

    private func switchState(of element: XCUIElement) -> Bool? {
        guard element.exists else { return nil }
        if let number = element.value as? NSNumber {
            return number.boolValue
        }
        guard let value = element.value as? String else { return nil }
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "on", "true", "yes": return true
        case "0", "off", "false", "no": return false
        default: return nil
        }
    }

    private func assertSwitch(
        _ element: XCUIElement,
        isOn expected: Bool,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(
            waitUntil(timeout: 10) { switchState(of: element) == expected },
            "\(message) (accessibility value: \(String(describing: element.value)))",
            file: file,
            line: line
        )
    }

    @discardableResult
    private func setSwitchDirectly(
        _ element: XCUIElement,
        to expected: Bool,
        in app: XCUIApplication,
        message: String
    ) -> Bool {
        if switchState(of: element) == expected { return true }

        for attempt in 0..<3 {
            tapWhenHittable(element, in: app, message: message)
            // A switch that hides itself when turned off (Background Sync's
            // global switch gives way to its Turn on card) counts as off.
            if waitUntil(timeout: 5, condition: {
                switchState(of: element) == expected || (!expected && !element.exists)
            }) {
                return true
            }
            if attempt < 2 {
                // Refresh the scroll position before retrying an accessibility
                // element that iOS considered hittable but whose tap was lost.
                app.swipeDown()
                _ = reveal(element, in: app)
            }
        }
        XCTFail("\(message) (accessibility value: \(String(describing: element.value)))")
        return false
    }

    private func tapWhenHittable(_ element: XCUIElement, in app: XCUIApplication, message: String = "Expected UI control to be available") {
        guard reveal(element, in: app) else {
            XCTFail(message)
            return
        }
        guard waitUntil(timeout: 10, condition: {
            element.exists && element.isEnabled && element.isHittable
        }) else {
            XCTFail("\(message) (element did not become enabled)")
            return
        }
        element.tap()
    }

    /// Reveals elements in either direction based on their accessibility
    /// frame. Taps still target the element itself; frames are never used as
    /// tap coordinates.
    private func reveal(_ element: XCUIElement, in app: XCUIApplication, maxSwipes: Int = 16) -> Bool {
        if element.waitForExistence(timeout: 2), element.isHittable { return true }

        for _ in 0..<maxSwipes {
            let window = app.windows.firstMatch
            let viewportMidY = window.exists ? window.frame.midY : app.frame.midY
            if element.exists, !element.frame.isEmpty, element.frame.midY < viewportMidY {
                app.swipeDown()
            } else {
                app.swipeUp()
            }
            if element.waitForExistence(timeout: 0.5), element.isHittable { return true }
        }
        return element.exists && element.isHittable
    }

    /// Replaces a text field's contents deterministically. Triple-tap
    /// selection is unreliable on the simulator and appends to the old value.
    private func replaceText(in field: XCUIElement, with text: String) {
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
        if let current = field.value as? String, !current.isEmpty {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        field.typeText(text)
    }

    /// Scroll-dismisses the keyboard so fields beneath it become hittable. The
    /// drag goes up: a downward drag would dismiss a sheet instead.
    private func dismissKeyboard(in app: XCUIApplication) {
        guard app.keyboards.count > 0 else { return }
        let top = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        let bottom = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        bottom.press(forDuration: 0.05, thenDragTo: top)
    }

    private func waitUntil(timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            RunLoop.current.run(until: min(deadline, Date().addingTimeInterval(0.1)))
        } while Date() < deadline
        return condition()
    }

    private func completeOnboardingIfPresent(in app: XCUIApplication) {
        let skip = button(app, labels: ["SSH, token or another host"])
        guard skip.waitForExistence(timeout: 8) else { return }
        for _ in 0..<4 where !skip.isHittable { app.swipeUp() }
        skip.tap()
        // Wait for onboarding to disappear; retry once if the first tap was
        // swallowed by a page transition.
        let gone = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: gone, object: skip)
        let result = XCTWaiter().wait(for: [expectation], timeout: 5)
        if result == .timedOut, skip.exists, skip.isHittable {
            skip.tap()
        }
    }

    private func continueWithoutGitHubIfPresent(in app: XCUIApplication) {
        let continueWithout = button(app, labels: ["Continue without GitHub", "CONTINUE WITHOUT GITHUB"])
        if continueWithout.waitForExistence(timeout: 8) {
            for _ in 0..<4 where !continueWithout.isHittable { app.swipeUp() }
            continueWithout.tap()
        }
        // Setup flow's second step: default save location.
        let skipLocation = button(app, labels: ["Keep in GitSync.md", "KEEP IN GITSYNC.MD"])
        if skipLocation.waitForExistence(timeout: 8) {
            for _ in 0..<4 where !skipLocation.isHittable { app.swipeUp() }
            skipLocation.tap()
        }
    }

    private func button(_ app: XCUIApplication, labels: [String]) -> XCUIElement {
        let query = app.descendants(matching: .button).matching(
            NSPredicate(format: "label IN %@", labels)
        )
        return query.firstMatch
    }

    /// Taps the first hittable button with the given label — used when a
    /// presented sheet and its presenting view both expose the same control
    /// (e.g. the two "Done" toolbar buttons around the premium sheet).
    private func tapFirstHittableButton(labeled label: String, in app: XCUIApplication) {
        let candidates = app.buttons.matching(NSPredicate(format: "label == %@", label))
        for index in 0..<max(candidates.count, 1) {
            let candidate = candidates.element(boundBy: index)
            if candidate.exists, candidate.isHittable {
                candidate.tap()
                return
            }
        }
        XCTFail("Expected a tappable \(label) button")
    }

    /// Taps the vertically-lowest button with the given label — used when a
    /// confirmation modal and the toolbar behind it expose the same label
    /// (e.g. the conflict editor's "RESOLVE" toolbar action vs. the modal's
    /// confirm button); the modal button always sits below the nav bar.
    /// Pulls from the vault: the hero's pull action when it shows one,
    /// otherwise pull-to-refresh (which always pulls).
    private func pullFromVault(in app: XCUIApplication) {
        for title in ["Check for changes", "Pull"] {
            let action = app.buttons[title].firstMatch
            if action.waitForExistence(timeout: 2), action.isHittable {
                action.tap()
                return
            }
        }
        let scrollView = app.scrollViews.firstMatch
        scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            .press(forDuration: 0.1, thenDragTo: scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)))
    }

    /// The vault root listing lives inline under the Files tab.
    private func openFilesTab(in app: XCUIApplication) {
        let files = app.buttons["Files"].firstMatch
        if files.waitForExistence(timeout: 10) { files.tap() }
    }

    private func tapLowermostButton(labeled label: String, in app: XCUIApplication) {
        let candidates = app.buttons.matching(NSPredicate(format: "label == %@", label))
        var best: XCUIElement?
        var bestY: CGFloat = -1
        for index in 0..<max(candidates.count, 1) {
            let candidate = candidates.element(boundBy: index)
            guard candidate.exists, candidate.isHittable else { continue }
            let y = candidate.frame.midY
            if y > bestY {
                bestY = y
                best = candidate
            }
        }
        guard let best else {
            XCTFail("Expected a tappable \(label) button")
            return
        }
        best.tap()
    }
}
