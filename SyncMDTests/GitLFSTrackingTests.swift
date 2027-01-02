import Clibgit2
import Clibgit2Sys
import Foundation
import libgit2
import XCTest
@testable import Sync_md

/// Issue #575: reviewed LFS / regular-Git choices, missing contents and forced
/// unlocks. The expected `.gitattributes` texts are Android's own output for
/// the same files (`LfsTracking`, `LfsExtensionTracking`).
final class GitLFSTrackingTests: XCTestCase {
    private let lfs = "filter=lfs diff=lfs merge=lfs -text"
    private var root: URL!
    private var git: LocalGitService!

    override func setUp() async throws {
        _ = clibgit2_init()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("lfs-tracking-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var repo: OpaquePointer?
        XCTAssertEqual(git_repository_init(&repo, root.path, 0), 0)
        git_repository_free(repo)
        git = LocalGitService(localURL: root)
        try write("start\n", to: "start.md")
        try await commit()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ text: String, to path: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func attributes() -> String? {
        (try? Data(contentsOf: root.appendingPathComponent(".gitattributes"))).map { String(decoding: $0, as: UTF8.self) }
    }

    private func candidates() async throws -> [GitLFSAutoTrackingCandidate] {
        try await git.lfsAutoTrackingCandidates(paths: git.repoInfo().statusEntries.map(\.path))
    }

    private func plan() async throws -> GitLFSTrackingPlan {
        try GitLFSTracking.plan(repositoryURL: root, candidates: try await candidates())
    }

    private func commit() async throws {
        try await git.stageAll()
        _ = try await git.commitLocal(message: "c", authorName: "T", authorEmail: "t@example.com")
    }

    private func stagedBlob(_ path: String) throws -> Data {
        var repo: OpaquePointer?
        defer { git_repository_free(repo) }
        XCTAssertEqual(git_repository_open(&repo, root.path), 0)
        var index: OpaquePointer?
        defer { git_index_free(index) }
        XCTAssertEqual(git_repository_index(&index, repo), 0)
        var oid = try XCTUnwrap(git_index_get_bypath(index, path, 0)).pointee.id
        var blob: OpaquePointer?
        defer { git_blob_free(blob) }
        XCTAssertEqual(git_blob_lookup(&blob, repo, &oid), 0)
        return Data(bytes: git_blob_rawcontent(blob), count: Int(git_blob_rawsize(blob)))
    }

    // MARK: Patterns

    func testExactPatternsMatchAndroid() {
        let expected = [
            "a.pdf": "/a.pdf",
            "a [draft]*?.pdf": #""/a \\\133draft\\\135\\*\\?.pdf""#,
            "名\u{e9}.pdf": #""/\345\220\215\303\251.pdf""#,
            "q\"t.pdf": #""/q\"t.pdf""#,
            "tab\tx.pdf": #""/tab\tx.pdf""#,
            "#h.pdf": #""/\043h.pdf""#,
            "!b.pdf": #""/\041b.pdf""#,
            "a'b&c(1),~=+@^|$%{}<>;`.pdf": #""/a\047b&c\0501\051,~=+@^|$%\173\175\074\076;\140.pdf""#,
            "nl\nx.pdf": #""/nl\nx.pdf""#,
            "del\u{7f}\u{1}.pdf": #""/del\177\001.pdf""#,
            "Docs/My File.pdf": #""/Docs/My File.pdf""#,
        ]
        for (path, pattern) in expected {
            XCTAssertEqual(GitLFSTracking.exactPattern(path), pattern, path)
            let rules = GitLFSAttributes(text: "*.pdf \(lfs)\n\(GitLFSTracking.exactPattern(path)) -filter\n")
            XCTAssertEqual(rules.lfsTrackingDecision(path: path), false, path)
            XCTAssertEqual(rules.lfsTrackingDecision(path: "other.pdf"), true)
        }
    }

    func testAttributesReadCRLFBinaryMacroAndOtherFilters() {
        let rules = GitLFSAttributes(text: "*.md text\r\n*.pdf \(lfs)\r\n/keep.pdf binary -filter\r\n*.key filter=git-crypt\r\n/reset.pdf !filter\r\n")
        XCTAssertEqual(rules.lfsTrackingDecision(path: "a.pdf"), true)
        XCTAssertEqual(rules.lfsTrackingDecision(path: "keep.pdf"), false)
        XCTAssertEqual(rules.attribute("diff", path: "keep.pdf"), "-diff")
        XCTAssertEqual(rules.lfsTrackingDecision(path: "a.key"), false)
        XCTAssertNil(rules.lfsTrackingDecision(path: "reset.pdf"))
        XCTAssertNil(rules.lfsTrackingDecision(path: "a.md"))
    }

    /// The expected values are what `git check-attr filter` (Git 2.54) printed
    /// for these files: true is `lfs`, false `unset`, nil `unspecified`.
    func testRulesMatchGitCheckAttr() throws {
        try write(#"""
        *.mov \#(lfs)
        /paper.pdf \#(lfs)
        /keep.zip -filter
        Docs/deep.pdf \#(lfs)
        *.psd -filter
        *.psd \#(lfs)
        *.wav \#(lfs)
        /loud.wav -filter
        "/My File.pdf" \#(lfs)
        "/a\\[1\\]\\*.pdf" \#(lfs)
        Docs/**/all.bin \#(lfs)
        folder/ \#(lfs)
        [attr]media \#(lfs)
        *.flac media
        """#, to: ".gitattributes")
        try write("/paper.pdf -filter\n*.mov !filter\n/only.key \(lfs)\n", to: "Docs/.gitattributes")
        let expected: [(String, Bool?)] = [
            // A leading slash, or one in the middle, anchors the pattern.
            ("paper.pdf", true), ("Docs/paper.pdf", false), ("Docs/sub/paper.pdf", nil),
            ("keep.zip", false), ("Docs/keep.zip", nil),
            ("deep.pdf", nil), ("Docs/deep.pdf", true), ("x/Docs/deep.pdf", nil),
            // No slash: the name at any depth, unless a closer file says otherwise.
            ("clip.mov", true), ("x/y/clip.mov", true), ("Docs/clip.mov", nil), ("Docs/sub/clip.mov", nil),
            // The last matching line wins.
            ("a.psd", true), ("a.wav", true), ("loud.wav", false), ("x/loud.wav", true),
            // Spaces and escaped glob characters.
            ("My File.pdf", true), ("My", nil), ("x/My File.pdf", nil), ("a[1]*.pdf", true), ("a1x.pdf", nil),
            ("Docs/all.bin", true), ("Docs/x/y/all.bin", true), ("x/Docs/all.bin", nil),
            ("folder/a.bin", nil), ("b.flac", true),
            // In a subfolder's file, a leading slash means that subfolder.
            ("Docs/only.key", true), ("Docs/sub/only.key", nil), ("only.key", nil),
        ]
        let rules = GitLFSAttributes.load(from: root)
        for (path, decision) in expected {
            XCTAssertEqual(rules.lfsTrackingDecision(path: path), decision, path)
        }
    }

    // MARK: Exact rules

    func testRootExactLFSChoiceLeavesSameNameInSubfoldersAlone() async throws {
        for path in ["paper.pdf", "Docs/paper.pdf", "Docs/sub/paper.pdf"] { try write("bytes of \(path)", to: path) }
        try GitLFSTracking.decide(try await plan(), selected: ["paper.pdf"], useLFS: true)

        let undecided = try await candidates()
        XCTAssertEqual(Set(undecided.map(\.path)), ["Docs/paper.pdf", "Docs/sub/paper.pdf"])

        try await commit()
        XCTAssertNotNil(GitLFSPointer(data: try stagedBlob("paper.pdf")))
        XCTAssertEqual(try stagedBlob("Docs/paper.pdf"), Data("bytes of Docs/paper.pdf".utf8))
        XCTAssertEqual(try stagedBlob("Docs/sub/paper.pdf"), Data("bytes of Docs/sub/paper.pdf".utf8))
        XCTAssertEqual(try VaultInsightsService.lfsTrackedFiles(repositoryURL: root).map(\.path), ["paper.pdf"])
    }

    func testRootRegularGitChoiceLeavesSameNameInSubfoldersUndecided() async throws {
        for path in ["paper.pdf", "Docs/paper.pdf"] { try write(path, to: path) }
        try GitLFSTracking.decide(try await plan(), selected: ["paper.pdf"], useLFS: false)

        let undecided = try await candidates()
        XCTAssertEqual(undecided.map(\.path), ["Docs/paper.pdf"])
        // An extension review neither keeps nor rewrites the nested file's choice.
        let review = try GitLFSTracking.reviewExtensions(try await plan(), selected: ["Docs/paper.pdf"])
        XCTAssertEqual(review.affected.map(\.path), ["Docs/paper.pdf"])
        XCTAssertEqual(review.retained, ["paper.pdf"])
        try GitLFSTracking.applyExtensions(review)
        try await commit()
        XCTAssertEqual(try stagedBlob("paper.pdf"), Data("paper.pdf".utf8))
        XCTAssertNotNil(GitLFSPointer(data: try stagedBlob("Docs/paper.pdf")))
    }

    func testNestedExactChoiceLeavesRootFileAlone() async throws {
        for path in ["paper.pdf", "Docs/paper.pdf"] { try write(path, to: path) }
        try GitLFSTracking.decide(try await plan(), selected: ["Docs/paper.pdf"], useLFS: true)
        XCTAssertEqual(attributes(), "/Docs/paper.pdf \(lfs)\n")
        try await commit()
        XCTAssertNotNil(GitLFSPointer(data: try stagedBlob("Docs/paper.pdf")))
        XCTAssertEqual(try stagedBlob("paper.pdf"), Data("paper.pdf".utf8))
    }

    func testLargeBlobGuardStillStopsSameNameInSubfolder() async throws {
        for path in ["large.pdf", "Docs/large.pdf"] {
            try write("", to: path)
            let handle = try FileHandle(forWritingTo: root.appendingPathComponent(path))
            try handle.truncate(atOffset: 11 * 1024 * 1024)
            try handle.close()
        }
        try await git.stageAll()
        try GitLFSTracking.decide(try await plan(), selected: ["large.pdf"], useLFS: false)
        XCTAssertThrowsError(try validateStagedBlobs()) {
            XCTAssertTrue($0.localizedDescription.contains(": Docs/large.pdf ("), $0.localizedDescription)
        }
    }

    func testNoPointerIsStagedWhereGitDoesNotUseLFS() async throws {
        try write("*.pdf \(lfs)\n", to: ".gitattributes")
        try write("*.pdf -filter\n*.mov !filter\n", to: "Docs/.gitattributes")
        try write("nested rule", to: "Docs/a.pdf")
        try write("no rule can reach it from the root", to: "Docs/clip.mov")
        try write("lfs", to: "b.pdf")
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link.pdf").path, withDestinationPath: "b.pdf")
        try await git.stageAll(lfsAutoTrack: true)
        XCTAssertEqual(attributes(), "*.pdf \(lfs)\n", "no rule is left behind for a file it can't reach")
        XCTAssertEqual(try stagedBlob("Docs/a.pdf"), Data("nested rule".utf8))
        XCTAssertEqual(try stagedBlob("Docs/clip.mov"), Data("no rule can reach it from the root".utf8))
        XCTAssertEqual(try stagedBlob("link.pdf"), Data("b.pdf".utf8))
        XCTAssertNotNil(GitLFSPointer(data: try stagedBlob("b.pdf")))
        XCTAssertEqual(try VaultInsightsService.lfsTrackedFiles(repositoryURL: root).map(\.path), ["b.pdf"])
    }

    func testAutomaticRulesGoBetweenCatchAllRulesAndRegularGitChoices() async throws {
        try write("* text=auto\n/keep.pdf -filter\n", to: ".gitattributes")
        try write("keep", to: "keep.pdf")
        try write("track", to: "track.pdf")
        try await git.stageAll(lfsAutoTrack: true)
        XCTAssertEqual(attributes(), "* text=auto\n*.pdf \(lfs)\n*.PDF \(lfs)\n/keep.pdf -filter\n")
        XCTAssertEqual(GitLFSAttributes.load(from: root).attribute("text", path: "track.pdf"), "-text")
        XCTAssertEqual(try stagedBlob("keep.pdf"), Data("keep".utf8))
        XCTAssertNotNil(GitLFSPointer(data: try stagedBlob("track.pdf")))
    }

    func testKeepInRegularGitWritesExactOptOutAndStagesContents() async throws {
        try write("*.md text", to: ".gitattributes")
        try write("one", to: "Docs/My File.pdf")
        try write("two", to: "clip.mov")
        try write("three", to: "other.pdf")
        let reviewed = try await plan()
        XCTAssertEqual(Set(reviewed.candidates.map(\.path)), ["Docs/My File.pdf", "clip.mov", "other.pdf"])

        try GitLFSTracking.decide(reviewed, selected: ["clip.mov", "Docs/My File.pdf"], useLFS: false)

        XCTAssertEqual(attributes(), "*.md text\n\"/Docs/My File.pdf\" -filter\n/clip.mov -filter\n")
        let remaining = try await candidates()
        XCTAssertEqual(remaining.map(\.path), ["other.pdf"])
        try await git.stageAll(lfsAutoTrack: true)
        XCTAssertEqual(try stagedBlob("Docs/My File.pdf"), Data("one".utf8))
        XCTAssertNotNil(GitLFSPointer(data: try stagedBlob("other.pdf")))
        // The extension rule for other.pdf must not undo the earlier choice.
        let after = GitLFSAttributes.load(from: root)
        XCTAssertEqual(after.lfsTrackingDecision(path: "clip.mov"), false)
        XCTAssertEqual(after.lfsTrackingDecision(path: "Docs/My File.pdf"), false)
    }

    func testTrackExactFileLeavesSiblingsUndecided() async throws {
        try write("one", to: "a b.pdf")
        try write("two", to: "sibling.pdf")
        try GitLFSTracking.decide(try await plan(), selected: ["a b.pdf"], useLFS: true)

        XCTAssertEqual(attributes(), "\"/a b.pdf\" \(lfs)\n")
        let remaining = try await candidates()
        XCTAssertEqual(remaining.map(\.path), ["sibling.pdf"])
        try await git.stage(path: "a b.pdf")
        XCTAssertNotNil(GitLFSPointer(data: try stagedBlob("a b.pdf")))
    }

    func testChoiceIsRefusedWhenAnythingReviewedChanged() async throws {
        try write("x", to: "README.md")
        try await commit()
        try write("one", to: "a.pdf")

        let withoutRules = try await plan()
        try write("*.txt text\n", to: ".gitattributes")
        XCTAssertThrowsError(try GitLFSTracking.decide(withoutRules, selected: ["a.pdf"], useLFS: false)) {
            XCTAssertEqual($0 as? GitLFSTrackingError, .reviewChanged)
        }
        XCTAssertEqual(attributes(), "*.txt text\n")

        let withRules = try await plan()
        try write("*.txt -text\n", to: ".gitattributes")
        XCTAssertThrowsError(try GitLFSTracking.decide(withRules, selected: ["a.pdf"], useLFS: true))
        XCTAssertEqual(attributes(), "*.txt -text\n")

        let beforeEdit = try await plan()
        try write("edited", to: "a.pdf")
        XCTAssertThrowsError(try GitLFSTracking.decide(beforeEdit, selected: ["a.pdf"], useLFS: false))

        let beforeSwitch = try await plan()
        try await git.createBranch(name: "other")
        try write("ref: refs/heads/other\n", to: ".git/HEAD")
        XCTAssertThrowsError(try GitLFSTracking.decide(beforeSwitch, selected: ["a.pdf"], useLFS: false))
        XCTAssertEqual(attributes(), "*.txt -text\n")
    }

    func testNonUTF8AttributesAreNotRewritten() async throws {
        let bytes = Data([0x23, 0xFF, 0xFE, 0x0A])
        try bytes.write(to: root.appendingPathComponent(".gitattributes"))
        try write("one", to: "a.pdf")
        let reviewed = try await plan()
        XCTAssertThrowsError(try GitLFSTracking.decide(reviewed, selected: ["a.pdf"], useLFS: false)) {
            XCTAssertEqual($0 as? GitLFSTrackingError, .attributesNotEditable)
        }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(".gitattributes")), bytes)
    }

    func testRegularGitChoiceAllowsPushUpTo100MiB() async throws {
        let large = root.appendingPathComponent("large.pdf")
        XCTAssertTrue(FileManager.default.createFile(atPath: large.path, contents: nil))
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: 11 * 1024 * 1024)
        try await git.stageAll()
        XCTAssertThrowsError(try validateStagedBlobs())
        try GitLFSTracking.decide(try await plan(), selected: ["large.pdf"], useLFS: false)
        try validateStagedBlobs()

        try handle.truncate(atOffset: 100 * 1024 * 1024 + 1)
        try handle.close()
        try FileManager.default.removeItem(at: root.appendingPathComponent(".gitattributes"))
        let tooLarge = try await plan()
        XCTAssertThrowsError(try GitLFSTracking.decide(tooLarge, selected: ["large.pdf"], useLFS: false)) {
            XCTAssertEqual($0 as? GitLFSTrackingError, .tooLargeForGit("large.pdf"))
        }
        XCTAssertNil(attributes())
    }

    private func validateStagedBlobs() throws {
        var repo: OpaquePointer?
        defer { git_repository_free(repo) }
        XCTAssertEqual(git_repository_open(&repo, root.path), 0)
        var index: OpaquePointer?
        defer { git_index_free(index) }
        XCTAssertEqual(git_repository_index(&index, repo), 0)
        try GitLFSService.validateNoLargeNonLFSBlobs(repo: repo, index: index)
    }

    // MARK: Extension rules

    func testExtensionRulesMatchAndroidAndKeepExistingChoices() async throws {
        for path in ["Docs/Myfile.pdf", "keep.pdf", "b2.pdf", "Z.PdF", "clip.mov"] { try write("x", to: path) }
        let original = "/keep.pdf -filter diff=custom merge=union text\n/b2.pdf -filter"
        try write(original, to: ".gitattributes")

        let review = try GitLFSTracking.reviewExtensions(try await plan(), selected: ["Docs/Myfile.pdf", "Z.PdF"])

        XCTAssertEqual(attributes(), original, "a review writes nothing")
        XCTAssertEqual(review.patterns, ["*.pdf", "*.PDF", "*.PdF"])
        XCTAssertEqual(review.affected.map(\.path), ["Docs/Myfile.pdf", "Z.PdF"])
        XCTAssertEqual(review.retained, ["b2.pdf", "keep.pdf"])
        try GitLFSTracking.applyExtensions(review)
        XCTAssertEqual(attributes(), """
        *.pdf \(lfs)
        *.PDF \(lfs)
        *.PdF \(lfs)
        /b2.pdf -filter !diff !merge !text
        /keep.pdf -filter diff=custom merge=union text
        /keep.pdf -filter diff=custom merge=union text
        /b2.pdf -filter
        /Docs/Myfile.pdf \(lfs)
        /Z.PdF \(lfs)

        """)
        let remaining = try await candidates()
        XCTAssertEqual(remaining.map(\.path), ["clip.mov"])
    }

    func testExtensionReviewListsTrackedSiblingsNotIgnoredFilesAndNoticesNewOnes() async throws {
        try write("old", to: "old.pdf")
        try write("ignored.pdf\nbuild/\n", to: ".gitignore")
        try await commit()
        for path in ["ignored.pdf", "build/out.pdf", "new.pdf", "notes.txt"] { try write("x", to: path) }

        let review = try GitLFSTracking.reviewExtensions(try await plan(), selected: ["new.pdf"])
        XCTAssertEqual(review.affected.map(\.path), ["new.pdf", "old.pdf"])

        try write("later", to: "later.pdf")
        XCTAssertThrowsError(try GitLFSTracking.applyExtensions(review)) {
            XCTAssertEqual($0 as? GitLFSTrackingError, .reviewChanged)
        }
        XCTAssertNil(attributes())
    }

    /// On an iPhone the vault is under /var, and enumerating it returns
    /// /private/var URLs. /private/tmp shows the same mismatch on a simulator.
    func testExtensionReviewFindsFilesWhenTheRootIsBelowPrivate() async throws {
        let moved = URL(fileURLWithPath: "/private/tmp/\(root.lastPathComponent)", isDirectory: true)
        try FileManager.default.moveItem(at: root, to: moved)
        root = moved
        git = LocalGitService(localURL: moved)
        try write("build/\n", to: ".gitignore")
        for path in ["new.pdf", "Docs/sibling.pdf", "build/out.pdf"] { try write("x", to: path) }

        for path in [moved.path, moved.path.replacingOccurrences(of: "/private/tmp", with: "/tmp")] {
            let plan = try GitLFSTracking.plan(repositoryURL: URL(fileURLWithPath: path, isDirectory: true), candidates: try await candidates())
            let review = try GitLFSTracking.reviewExtensions(plan, selected: ["new.pdf"])
            XCTAssertEqual(review.affected.map(\.path), ["Docs/sibling.pdf", "new.pdf"], path)
            try write("x", to: "later.pdf")
            XCTAssertThrowsError(try GitLFSTracking.applyExtensions(review), path)
            try FileManager.default.removeItem(at: moved.appendingPathComponent("later.pdf"))
        }
    }

    // MARK: Rules from older app versions

    /// Exactly what the app wrote before issue #575 for a large file.
    private func legacyRule(_ path: String) -> String {
        "/" + path.map { #" "*?[]#"#.contains($0) || $0 == "\t" ? "\\\($0)" : String($0) }.joined() + " " + lfs
    }

    /// The upgrade: an existing user's vault with a rule Git can't read.
    func testLegacyRuleKeepsFileInLFSAndIsRepairedWithItsNextCommit() async throws {
        let path = "My File.epub"
        XCTAssertEqual(legacyRule(path), #"/My\ File.epub \#(lfs)"#)
        let original = "# Books\n\(legacyRule(path))\n"
        try write(original, to: ".gitattributes")
        let pointer = GitLFSPointer(oid: GitLFSPointer.sha256Hex(for: Data("v1".utf8)), size: 2)
        try write(pointer.serializedString, to: path)
        try await commitWithoutLFS([".gitattributes", path])
        try write("v1", to: path)

        // Reading never rewrites the file, and staging an unchanged file
        // doesn't either, so no commit appears on its own.
        XCTAssertEqual(try VaultInsightsService.lfsTrackedFiles(repositoryURL: root).map(\.path), [path])
        XCTAssertEqual(GitLFSAttributes.load(from: root).lfsTrackingDecision(path: path), true)
        let undecided = try GitLFSService.autoTrackingCandidates(repositoryURL: root, candidatePaths: [path])
        XCTAssertEqual(undecided, [])
        try await git.stageAll()
        XCTAssertEqual(attributes(), original)
        let unchanged = try await git.repoInfo().statusEntries
        XCTAssertEqual(unchanged.map(\.path), [])

        // Over the 10 MiB limit, so the push guard would stop a normal blob.
        let edited = Data(repeating: 0, count: 11 * 1024 * 1024)
        try edited.write(to: root.appendingPathComponent(path))
        try await git.stage(path: path)
        XCTAssertEqual(GitLFSPointer(data: try stagedBlob(path))?.size, Int64(edited.count))
        try validateStagedBlobs()
        let repaired = "# Books\n\"/My File.epub\" \(lfs)\n"
        XCTAssertEqual(attributes(), repaired)
        XCTAssertEqual(try stagedBlob(".gitattributes"), Data(repaired.utf8), "the repair goes into the same commit")

        _ = try await git.commitLocal(message: "c", authorName: "T", authorEmail: "t@example.com")
        let left = try await git.repoInfo().statusEntries
        XCTAssertEqual(left.map(\.path), [])
        XCTAssertEqual(GitLFSAttributes.load(from: root).lfsTrackingDecision(path: path), true)
    }

    /// Commits files as they are, like an older version's finished commit.
    private func commitWithoutLFS(_ paths: [String]) async throws {
        var repo: OpaquePointer?
        defer { git_repository_free(repo) }
        XCTAssertEqual(git_repository_open(&repo, root.path), 0)
        var index: OpaquePointer?
        defer { git_index_free(index) }
        XCTAssertEqual(git_repository_index(&index, repo), 0)
        for path in paths { XCTAssertEqual(git_index_add_bypath(index, path), 0) }
        XCTAssertEqual(git_index_write(index), 0)
        _ = try await git.commitLocal(message: "c", authorName: "T", authorEmail: "t@example.com")
    }

    func testLegacyRepairChangesOnlyLegacyLinesAndIsIdempotent() {
        let untouched: [String] = [
            "# a comment about /My\\ File.epub \(lfs)",
            "*.zip  \(lfs)\tlockable",
            "",
            #"/plain.bin \#(lfs)"#,
            "/a\\#b\\[1\\].bin \(lfs)", // No space, so Git reads it.
            // Hand-written lines that only look like the old form.
            #"/My\ File.epub filter=lfs"#,
            #"/My\ File.epub filter=lfs diff=lfs merge=lfs -text lockable"#,
            #"/My\ File.epub diff=lfs filter=lfs merge=lfs -text"#,
            #"/My\ File.epub  filter=lfs diff=lfs merge=lfs -text"#,
            #" /My\ File.epub \#(lfs)"#,
            #"My\ File.epub \#(lfs)"#,
            #"/My\ *.epub \#(lfs)"#,
            #"/My\ \File.epub \#(lfs)"#,
            #"/My File.epub \#(lfs)"#,
            #""/My\\ File.epub" \#(lfs)"#,
            "/My\\ File.epub -filter",
        ]
        for line in untouched {
            let data = Data(line.utf8)
            XCTAssertEqual(GitLFSAttributes.repairingLegacyRules(in: data).data, data, line)
        }

        let before = untouched[0] + "\r\n" + legacyRule("My File.epub") + "\r\n"
            + untouched.dropFirst().joined(separator: "\n") + "\n"
            + legacyRule("Docs/A B/Long  name [1]#.epub") + "\n*.epub -filter\n" + legacyRule("tab\tx é.bin")
        let after = untouched[0] + "\r\n\"/My File.epub\" \(lfs)\r\n"
            + untouched.dropFirst().joined(separator: "\n") + "\n"
            + #""/Docs/A B/Long  name \\\1331\\\135\043.epub" \#(lfs)"# + "\n*.epub -filter\n" + #""/tab\tx \303\251.bin" \#(lfs)"#
        let repaired = GitLFSAttributes.repairingLegacyRules(in: Data(before.utf8))
        XCTAssertEqual(String(decoding: repaired.data, as: UTF8.self), after)
        XCTAssertEqual(repaired.paths, ["My File.epub", "Docs/A B/Long  name [1]#.epub", "tab\tx é.bin"])
        let again = GitLFSAttributes.repairingLegacyRules(in: repaired.data)
        XCTAssertEqual(again.data, repaired.data)
        XCTAssertEqual(again.paths, [])

        // The same answers before and after the repair, and order still counts.
        for text in [before, after] {
            let rules = GitLFSAttributes(text: text)
            XCTAssertEqual(rules.lfsTrackingDecision(path: "tab\tx é.bin"), true)
            XCTAssertEqual(rules.lfsTrackingDecision(path: "My File.epub"), false, "a later rule wins")
            XCTAssertNil(rules.lfsTrackingDecision(path: "Docs/My File.bin"))
        }
    }

    func testLegacyRulesForNestedPathsStageAPointerAndOnlyTheirFile() async throws {
        let path = "Docs/A B/Long  name here.epub"
        try write(legacyRule(path) + "\n", to: ".gitattributes")
        try write("book", to: path)
        try write("other", to: "Long  name here.epub")
        try await git.stageAll()
        XCTAssertNotNil(GitLFSPointer(data: try stagedBlob(path)))
        XCTAssertEqual(try stagedBlob("Long  name here.epub"), Data("other".utf8))
        XCTAssertEqual(try stagedBlob(".gitattributes"), Data("\"/\(path)\" \(lfs)\n".utf8))
    }

    func testKeepInRegularGitWinsOverLegacyRule() async throws {
        let path = "My File.epub"
        try write("book", to: path)
        for rule in [legacyRule(path), "\"/My File.epub\" \(lfs)"] {
            try write(rule + "\n", to: ".gitattributes")
            let candidate = GitLFSAutoTrackingCandidate(path: path, sizeBytes: 4, patterns: [], reason: .largeBinary)
            let plan = try GitLFSTracking.plan(repositoryURL: root, candidates: [candidate])
            try GitLFSTracking.decide(plan, selected: [path], useLFS: false)
            XCTAssertEqual(attributes(), "\"/My File.epub\" \(lfs)\n\"/My File.epub\" -filter\n")
            try await git.stageAll()
            XCTAssertEqual(try stagedBlob(path), Data("book".utf8))
        }
        // Also when the older rule is still unrepaired.
        try write(legacyRule(path) + "\n\"/My File.epub\" -filter\n", to: ".gitattributes")
        XCTAssertEqual(GitLFSAttributes.load(from: root).lfsTrackingDecision(path: path), false)
    }

    func testOtherRuleWritesRepairLegacyRulesToo() async throws {
        try write(legacyRule("My Scan.pdf") + "\n/keep.pdf -filter\n", to: ".gitattributes")
        for path in ["My Scan.pdf", "keep.pdf", "new.pdf"] { try write(path, to: path) }
        let review = try GitLFSTracking.reviewExtensions(try await plan(), selected: ["new.pdf"])
        XCTAssertEqual(review.retained, ["My Scan.pdf", "keep.pdf"])
        XCTAssertEqual(review.affected.map(\.path), ["new.pdf"])
        XCTAssertTrue(review.attributes.contains("\n\"/My Scan.pdf\" \(lfs)\n/keep.pdf -filter\n"), review.attributes)
        XCTAssertFalse(review.attributes.contains("\\ "), review.attributes)

        try await git.stage(path: "new.pdf", oldPath: nil, lfsAutoTrack: true)
        XCTAssertEqual(attributes(), "\"/My Scan.pdf\" \(lfs)\n*.pdf \(lfs)\n*.PDF \(lfs)\n/keep.pdf -filter\n")
    }

    func testExtensionRulesGoAfterAByteOrderMark() async throws {
        try write("\u{FEFF}/keep.pdf -filter\n", to: ".gitattributes")
        for path in ["keep.pdf", "new.pdf"] { try write(path, to: path) }
        let review = try GitLFSTracking.reviewExtensions(try await plan(), selected: ["new.pdf"])
        try GitLFSTracking.applyExtensions(review)
        let written = try Data(contentsOf: root.appendingPathComponent(".gitattributes"))
        XCTAssertTrue(written.starts(with: Data("\u{FEFF}*.pdf \(lfs)\n".utf8)))
        XCTAssertNil(written.dropFirst(3).range(of: Data("\u{FEFF}".utf8)))
        XCTAssertEqual(GitLFSAttributes.load(from: root).lfsTrackingDecision(path: "keep.pdf"), false)
    }

    // MARK: Commit prompt

    @MainActor
    private func appStateWithVault() throws -> (AppState, RepoConfig) {
        let state = AppState(loadPersistedState: false)
        let repo = RepoConfig(
            repoURL: "file:///none", branch: "main", authorName: "T", authorEmail: "t@example.com",
            vaultFolderName: root.lastPathComponent,
            authMethod: .none,
            gitState: GitState(commitSHA: "x", treeSHA: "", branch: "main", blobSHAs: [:], lastSyncDate: .distantPast)
        )
        state.repos = [repo]
        // Move the test repository to where the app keeps this vault.
        let vault = try XCTUnwrap(state.vaultURL(for: repo.id))
        try FileManager.default.createDirectory(at: vault.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: vault)
        try FileManager.default.moveItem(at: root, to: vault)
        root = vault
        git = LocalGitService(localURL: vault)
        return (state, repo)
    }

    @MainActor
    func testCommitKeepingFileInRegularGitRecordsTheChoice() async throws {
        let (state, repo) = try appStateWithVault()
        try write("x", to: "README.md")
        try await commit()
        try write("pdf bytes", to: "paper.pdf")
        try write("same name", to: "Docs/paper.pdf")
        state.statusEntriesByRepo[repo.id] = try await git.repoInfo().statusEntries
        let reviewed = try await state.lfsTrackingPlan(repoID: repo.id, paths: ["paper.pdf"])

        let ok = await state.commitSelected(
            repoID: repo.id, included: ["paper.pdf"], message: "Add paper", push: false,
            keepInRegularGit: try XCTUnwrap(reviewed)
        )

        XCTAssertTrue(ok, state.lastError ?? "")
        XCTAssertEqual(try stagedBlob("paper.pdf"), Data("pdf bytes".utf8))
        XCTAssertEqual(try stagedBlob(".gitattributes"), Data("/paper.pdf -filter\n".utf8))
        let left = try await git.repoInfo().statusEntries.map(\.path)
        XCTAssertEqual(left, ["Docs/paper.pdf"])
        // The same name in a folder still gets the prompt.
        let nested = try await state.lfsTrackingPlan(repoID: repo.id, paths: ["Docs/paper.pdf"])
        XCTAssertEqual(nested?.candidates.map(\.path), ["Docs/paper.pdf"])
    }

    /// "(" sorts before ".gitattributes", so unticking the latter must not take
    /// the repaired rule out of the commit again.
    @MainActor
    func testRepairedLegacyRuleStaysInTheCommitWhenAttributesWereUnticked() async throws {
        let (state, repo) = try appStateWithVault()
        let path = "(draft) My File.epub"
        try write(legacyRule(path) + "\n", to: ".gitattributes")
        try await git.stage(path: ".gitattributes")
        try write("book", to: path)
        state.statusEntriesByRepo[repo.id] = try await git.repoInfo().statusEntries

        let ok = await state.commitSelected(repoID: repo.id, included: [path], message: "Add book", push: false)

        XCTAssertTrue(ok, state.lastError ?? "")
        XCTAssertNotNil(GitLFSPointer(data: try stagedBlob(path)))
        XCTAssertEqual(try stagedBlob(".gitattributes"), Data((#""/\050draft\051 My File.epub" "# + lfs + "\n").utf8))
    }

    @MainActor
    func testFailedCandidateCheckIsReportedInsteadOfSkippingThePrompt() async throws {
        let (state, repo) = try appStateWithVault()
        let file = root.appendingPathComponent("unreadable.bin")
        try Data(repeating: 0, count: 11 * 1024 * 1024).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        do {
            let plan = try await state.lfsTrackingPlan(repoID: repo.id, paths: ["unreadable.bin"])
            XCTFail("Expected an error, got \(String(describing: plan))")
        } catch {}
    }

    func testAutomaticRulesNeverFollowALinkedAttributesFile() async throws {
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)")
        try Data("private\n".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let link = root.appendingPathComponent(".gitattributes")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        try write("pdf", to: "a.pdf")

        do {
            try await git.stage(path: "a.pdf", oldPath: nil, lfsAutoTrack: true)
            XCTFail("Expected the linked file to be refused")
        } catch {
            XCTAssertEqual(error as? GitLFSTrackingError, .attributesNotEditable)
        }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), outside.path)
        XCTAssertEqual(try Data(contentsOf: outside), Data("private\n".utf8))
    }

    // MARK: Missing contents

    func testFailedDownloadKeepsFinishedObjectsAndRetryFetchesTheRest() async throws {
        try write("[remote \"origin\"]\n\turl = https://git.example.com/vault.git\n", to: ".git/config")
        let contents = ["a.pdf": Data("small".utf8), "b.pdf": Data("a larger object".utf8)]
        let pointers = contents.mapValues { GitLFSPointer(oid: GitLFSPointer.sha256Hex(for: $0), size: Int64($0.count)) }
        for (path, pointer) in pointers { try write(pointer.serializedString, to: path) }
        let transport = TransportStub()
        transport.objects = Dictionary(uniqueKeysWithValues: contents.map { (pointers[$0.key]!.oid, $0.value) })
        transport.failing = [pointers["b.pdf"]!.oid]
        let service = GitLFSService(localURL: root, credentials: .none, transport: transport)

        do {
            _ = try await service.hydrateWorktree(candidatePaths: ["a.pdf", "b.pdf"])
            XCTFail("Expected the second object to fail")
        } catch {}
        for (path, pointer) in pointers {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), Data(pointer.serializedString.utf8))
        }

        transport.failing = []
        transport.downloaded = []
        let events = EventLog()
        let result = try await service.hydrateWorktree(candidatePaths: ["a.pdf", "b.pdf"]) { events.append($0) }
        XCTAssertEqual(transport.downloaded, [pointers["b.pdf"]!.oid])
        XCTAssertEqual(result.checkedOutCount, 2)
        for (path, data) in contents {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), data)
        }
        XCTAssertEqual(events.all.last, .lfsDownloadProgress(
            completedObjects: 1, totalObjects: 1,
            completedBytes: pointers["b.pdf"]!.size, totalBytes: pointers["b.pdf"]!.size
        ))
    }

    // MARK: Forced unlock

    func testUnlockRefusedForAnotherOwnerNeedsForce() async throws {
        try write("[remote \"origin\"]\n\turl = https://git.example.com/vault.git\n", to: ".git/config")
        let transport = TransportStub()
        transport.theirLock = "7"
        let service = GitLFSService(localURL: root, credentials: .none, transport: transport)

        let refused = try await service.releaseLock(id: "7")
        XCTAssertEqual(refused, .heldBySomeoneElse)
        XCTAssertFalse(transport.forceFlags.isEmpty)
        XCTAssertFalse(transport.forceFlags.contains(true), "nothing is forced without the user")

        _ = try await service.unlockLock(id: "7", force: true)
        XCTAssertEqual(transport.forceFlags.last, true)

        // A refusal that isn't about ownership stays an error.
        transport.theirLock = nil
        transport.refusesUnlock = true
        do {
            _ = try await service.releaseLock(id: "8")
            XCTFail("Expected the refusal to be thrown")
        } catch LocalGitError.lfsFailed {}
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [GitTransferEvent] = []
    var all: [GitTransferEvent] { lock.withLock { events } }
    func append(_ event: GitTransferEvent) { lock.withLock { events.append(event) } }
}

/// A small LFS server; each test uses it from one task at a time.
private final class TransportStub: GitLFSHTTPTransport, @unchecked Sendable {
    var objects: [String: Data] = [:]
    var failing: Set<String> = []
    var downloaded: [String] = []
    var theirLock: String?
    var refusesUnlock = false
    var forceFlags: [Bool] = []

    func response(for request: URLRequest, body: Data?) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        let json = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        var status = 200
        var data = Data()
        if url.path.hasSuffix("/objects/batch") {
            let wanted = json["objects"] as? [[String: Any]] ?? []
            let items = wanted.map { object -> String in
                let oid = object["oid"] as! String
                return #"{"oid":"\#(oid)","size":\#(object["size"]!),"actions":{"download":{"href":"https://objects.example.com/\#(oid)"}}}"#
            }
            data = Data(#"{"objects":[\#(items.joined(separator: ","))]}"#.utf8)
        } else if url.path.hasSuffix("/locks/verify") {
            let theirs = theirLock.map { #"{"id":"\#($0)","path":"a.pdf"}"# } ?? ""
            data = Data(#"{"ours":[],"theirs":[\#(theirs)]}"#.utf8)
        } else if url.path.hasSuffix("/unlock") {
            let force = json["force"] as? Bool == true
            forceFlags.append(force)
            status = !force && (theirLock != nil || refusesUnlock) ? 403 : 200
            data = Data(#"{"lock":{"id":"7","path":"a.pdf"}}"#.utf8)
        } else {
            let oid = url.lastPathComponent
            downloaded.append(oid)
            status = failing.contains(oid) ? 500 : 200
            data = objects[oid] ?? Data()
        }
        return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}
