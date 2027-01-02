import Clibgit2
import Clibgit2Sys
import Foundation
import libgit2

/// Why a tracking choice wasn't written. Nothing is changed when one is thrown.
enum GitLFSTrackingError: LocalizedError, Equatable {
    case reviewChanged
    case attributesNotEditable
    case tooLargeForGit(String)
    case noKnownExtension
    case choicesNotPreserved
    case unresolvedConflict

    var errorDescription: String? {
        switch self {
        case .reviewChanged:
            return String(localized: "Files, branch or tracking rules changed. Nothing was written. Review the files and try again.")
        case .attributesNotEditable:
            return String(localized: "The .gitattributes file can't be edited safely as text.")
        case .tooLargeForGit(let path):
            return String(localized: "\(path) is over 100 MiB and needs Git LFS.")
        case .noKnownExtension:
            return String(localized: "None of these files has a known large-file extension. Track them as exact files instead.")
        case .choicesNotPreserved:
            return String(localized: "These extension rules would change an existing tracking choice. Track the files as exact files instead.")
        case .unresolvedConflict:
            return String(localized: "Resolve conflicts before changing extension tracking.")
        }
    }
}

/// Undecided large files as they were when shown to the user. Applying a
/// choice checks that the files, branch and `.gitattributes` are still the
/// reviewed ones.
struct GitLFSTrackingPlan: Equatable, Sendable {
    struct FileIdentity: Equatable, Sendable {
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
    }

    let repositoryURL: URL
    let candidates: [GitLFSAutoTrackingCandidate]
    /// Candidate paths Git doesn't track yet.
    let untracked: Set<String>
    fileprivate let head: String
    /// Exact reviewed bytes, nil when there was no `.gitattributes`.
    fileprivate let attributes: Data?
    fileprivate let identities: [String: FileIdentity]
}

/// Extension rules worked out for a selection, and every file they affect.
struct GitLFSExtensionReview: Equatable, Sendable {
    struct AffectedFile: Equatable, Sendable, Identifiable {
        let path: String
        let size: Int64
        var id: String { path }
    }

    let plan: GitLFSTrackingPlan
    let selected: Set<String>
    let patterns: [String]
    let affected: [AffectedFile]
    /// Matching files that keep the choice they already have.
    let retained: [String]
    let attributes: String
}

/// Reviewed LFS / regular-Git choices. Only `.gitattributes` is written, with
/// the same rules as Android's `LfsTracking` and `LfsExtensionTracking`.
enum GitLFSTracking {
    /// Above this a file can't go into regular Git (Android's commit limit).
    static let regularGitLimitBytes: Int64 = 100 * 1024 * 1024

    // MARK: Review

    static func plan(
        repositoryURL: URL,
        candidates: [GitLFSAutoTrackingCandidate],
        untracked: Set<String> = []
    ) throws -> GitLFSTrackingPlan {
        var identities: [String: GitLFSTrackingPlan.FileIdentity] = [:]
        for candidate in candidates {
            guard let identity = identity(of: repositoryURL.appendingPathComponent(candidate.path)) else {
                throw GitLFSTrackingError.reviewChanged
            }
            identities[candidate.path] = identity
        }
        return GitLFSTrackingPlan(
            repositoryURL: repositoryURL,
            candidates: candidates,
            untracked: untracked.intersection(candidates.map(\.path)),
            head: try headState(repositoryURL),
            attributes: try attributesData(repositoryURL),
            identities: identities
        )
    }

    /// Works out extension rules for `selected` without writing anything.
    static func reviewExtensions(_ plan: GitLFSTrackingPlan, selected: Set<String>) throws -> GitLFSExtensionReview {
        try verify(plan, selected: selected)
        let policy = GitLFSAutoTrackingPolicy.default
        let chosen = sorted(selected)
        var patterns: [String] = []
        for path in chosen {
            let known = policy.extensionPatterns(forPath: path)
            for pattern in known.isEmpty ? [exactPattern(path)] : known where !patterns.contains(pattern) {
                patterns.append(pattern)
            }
        }
        guard patterns.contains(where: { $0.hasPrefix("*.") }) else { throw GitLFSTrackingError.noKnownExtension }

        var original = try text(of: plan)
        // A byte order mark only counts at the very start of the file.
        let mark = original.unicodeScalars.first == "\u{FEFF}" ? "\u{FEFF}" : ""
        original.unicodeScalars.removeFirst(mark.isEmpty ? 0 : 1)
        let before = GitLFSAttributes(text: original, repositoryURL: plan.repositoryURL)
        let extensionSet = Set(patterns)
        let matching = try repositoryFiles(plan.repositoryURL) { path in
            selected.contains(path) || extensionSet.contains("*." + URL(fileURLWithPath: path).pathExtension)
        }.filter { identity(of: plan.repositoryURL.appendingPathComponent($0)) != nil }

        // Extension rules go first, so every rule already in the file still
        // wins. Files that already have a choice also get it as an exact rule.
        let retained = matching.filter { before.lfsTrackingDecision(path: $0) != nil }
        var lines = patterns.map { "\($0) \(GitLFSAutoTrackingPolicy.lfsAttributes)" }
        lines += retained.map { path in
            exactPattern(path) + " " + GitLFSAttributes.trackingKeys.map { before.attribute($0, path: path) }.joined(separator: " ")
        }
        let updated = mark + lines.joined(separator: "\n") + "\n" + terminated(original)
            + chosen.map { "\(exactPattern($0)) \(GitLFSAutoTrackingPolicy.lfsAttributes)\n" }.joined()

        let after = GitLFSAttributes(text: updated, repositoryURL: plan.repositoryURL)
        guard retained.allSatisfy({ path in
            GitLFSAttributes.trackingKeys.allSatisfy { before.attribute($0, path: path) == after.attribute($0, path: path) }
        }), selected.allSatisfy({ after.isLFSTracked(path: $0) }) else {
            throw GitLFSTrackingError.choicesNotPreserved
        }
        let affected = matching
            .filter { !before.isLFSTracked(path: $0) && after.isLFSTracked(path: $0) }
            .map { path in
                GitLFSExtensionReview.AffectedFile(
                    path: path,
                    size: identity(of: plan.repositoryURL.appendingPathComponent(path))?.size ?? 0
                )
            }
        return GitLFSExtensionReview(
            plan: plan, selected: selected, patterns: patterns,
            affected: affected, retained: retained, attributes: updated
        )
    }

    // MARK: Apply

    /// Adds one exact-path rule per selected file: LFS, or `-filter` to keep
    /// it in regular Git.
    static func decide(_ plan: GitLFSTrackingPlan, selected: Set<String>, useLFS: Bool) throws {
        try verify(plan, selected: selected)
        if !useLFS, let tooLarge = plan.candidates.first(where: {
            selected.contains($0.path) && $0.sizeBytes > regularGitLimitBytes
        }) {
            throw GitLFSTrackingError.tooLargeForGit(tooLarge.path)
        }
        let rule = useLFS ? GitLFSAutoTrackingPolicy.lfsAttributes : "-filter"
        let updated = terminated(try text(of: plan))
            + sorted(selected).map { "\(exactPattern($0)) \(rule)\n" }.joined()
        try write(Data(updated.utf8), replacing: plan.attributes, in: plan.repositoryURL)
    }

    static func applyExtensions(_ review: GitLFSExtensionReview) throws {
        guard try reviewExtensions(review.plan, selected: review.selected) == review else {
            throw GitLFSTrackingError.reviewChanged
        }
        try write(Data(review.attributes.utf8), replacing: review.plan.attributes, in: review.plan.repositoryURL)
    }

    // MARK: Patterns

    /// A root-anchored rule for exactly this path. Glob characters are escaped,
    /// and the pattern is C-quoted when Git needs it, which includes a path
    /// with a space. Byte for byte what Android writes.
    static func exactPattern(_ path: String) -> String {
        var escaped = "/"
        for scalar in path.unicodeScalars {
            if "*?[]\\".unicodeScalars.contains(scalar) { escaped.unicodeScalars.append("\\") }
            escaped.unicodeScalars.append(scalar)
        }
        let plain = Set("$%&*+,-./:;=?@_^|~ ".utf8)
        let named: [UInt8: Character] = [
            0x07: "a", 0x08: "b", 0x09: "t", 0x0A: "n", 0x0B: "v", 0x0C: "f", 0x0D: "r", 0x22: "\"", 0x5C: "\\",
        ]
        var needsQuotes = false
        var quoted = ""
        for byte in escaped.utf8 {
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A:
                quoted.append(Character(UnicodeScalar(byte)))
            case _ where plain.contains(byte):
                quoted.append(Character(UnicodeScalar(byte)))
                if byte == 0x20 { needsQuotes = true }
            default:
                needsQuotes = true
                quoted.append("\\")
                if let name = named[byte] {
                    quoted.append(name)
                } else {
                    let octal = String(byte, radix: 8)
                    quoted.append(String(repeating: "0", count: 3 - octal.count) + octal)
                }
            }
        }
        return needsQuotes ? "\"\(quoted)\"" : escaped
    }

    // MARK: Helpers

    /// `text` ending in a newline, unless empty. Looks at bytes because Swift
    /// treats CRLF as one character that isn't "\n".
    private static func terminated(_ text: String) -> String {
        text.isEmpty || text.utf8.last == 0x0A ? text : text + "\n"
    }

    /// Kotlin's string order, so both apps write rules in the same order.
    private static func sorted(_ paths: some Sequence<String>) -> [String] {
        paths.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
    }

    private static func verify(_ plan: GitLFSTrackingPlan, selected: Set<String>) throws {
        guard !selected.isEmpty, selected.isSubset(of: plan.candidates.map(\.path)),
              try headState(plan.repositoryURL) == plan.head,
              try attributesData(plan.repositoryURL) == plan.attributes,
              selected.allSatisfy({
                  identity(of: plan.repositoryURL.appendingPathComponent($0)) == plan.identities[$0]
              }) else {
            throw GitLFSTrackingError.reviewChanged
        }
    }

    /// Replaces the root `.gitattributes` atomically, but only while it still
    /// holds the bytes the new contents were worked out from. Refuses a link:
    /// Git ignores its target, which may be outside the repository.
    static func write(_ data: Data, replacing reviewed: Data?, in repositoryURL: URL) throws {
        let url = attributesURL(repositoryURL)
        var info = stat()
        guard lstat(url.path, &info) != 0 || identity(of: url) != nil else {
            throw GitLFSTrackingError.attributesNotEditable
        }
        do {
            if let reviewed {
                try CoordinatedFileMutation.replace(itemAt: url, expected: .bytes(reviewed), with: data)
            } else {
                try CoordinatedFileMutation.create(itemAt: url, with: data)
            }
        } catch is CoordinatedFileMutationError {
            throw GitLFSTrackingError.reviewChanged
        }
    }

    private static func attributesURL(_ repositoryURL: URL) -> URL {
        repositoryURL.appendingPathComponent(".gitattributes")
    }

    private static func attributesData(_ repositoryURL: URL) throws -> Data? {
        let url = attributesURL(repositoryURL)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return try Data(contentsOf: url)
    }

    /// The reviewed text to add rules to, with rules from older app versions
    /// repaired.
    private static func text(of plan: GitLFSTrackingPlan) throws -> String {
        guard let data = plan.attributes else { return "" }
        guard identity(of: attributesURL(plan.repositoryURL)) != nil,
              data.elementsEqual(String(decoding: data, as: UTF8.self).utf8) else {
            throw GitLFSTrackingError.attributesNotEditable
        }
        return String(decoding: GitLFSAttributes.repairingLegacyRules(in: data).data, as: UTF8.self)
    }

    /// Nil for anything but a regular file.
    private static func identity(of url: URL) -> GitLFSTrackingPlan.FileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return .init(
            inode: UInt64(info.st_ino), size: Int64(info.st_size),
            modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec
        )
    }

    private static func withRepository<T>(_ url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        _ = clibgit2_init()
        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        guard git_repository_open(&repo, url.path) == 0, let repo else { throw LocalGitError.notCloned }
        return try body(repo)
    }

    /// Branch name and commit, so a switch to another branch at the same
    /// commit also counts as a change.
    private static func headState(_ repositoryURL: URL) throws -> String {
        try withRepository(repositoryURL) { repo in
            var head: OpaquePointer?
            defer { if let head { git_reference_free(head) } }
            guard git_reference_lookup(&head, repo, "HEAD") == 0, let head else { return "" }
            let branch = git_reference_symbolic_target(head).map { String(cString: $0) } ?? ""
            var oid = git_oid()
            guard git_reference_name_to_id(&oid, repo, "HEAD") == 0 else { return branch }
            var buffer = [CChar](repeating: 0, count: 41)
            git_oid_tostr(&buffer, buffer.count, &oid)
            return branch + " " + String(cString: buffer)
        }
    }

    /// Regular files in the index, plus files on disk that Git would offer to
    /// add, that satisfy `matches`. Reads no file contents: a status scan
    /// could hash every downloaded LFS file (issue #520).
    private static func repositoryFiles(_ repositoryURL: URL, matches: (String) -> Bool) throws -> [String] {
        try withRepository(repositoryURL) { repo in
            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            guard git_repository_index(&index, repo) == 0, let index else { throw LocalGitError.notCloned }
            guard git_index_has_conflicts(index) == 0 else { throw GitLFSTrackingError.unresolvedConflict }
            var paths = Set<String>()
            for position in 0..<git_index_entrycount(index) {
                guard let entry = git_index_get_byindex(index, position), let rawPath = entry.pointee.path,
                      entry.pointee.mode & UInt32(S_IFMT) == UInt32(S_IFREG) else { continue }
                let path = String(cString: rawPath)
                if matches(path) { paths.insert(path) }
            }

            func isIgnored(_ path: String) -> Bool {
                var ignored: Int32 = 0
                return git_ignore_path_is_ignored(&ignored, repo, path) == 0 && ignored == 1
            }
            // Relative paths straight from the enumerator: on a device its URLs
            // can start with /private/var for a folder opened as /var.
            let files = FileManager.default.enumerator(atPath: repositoryURL.path)
            while let path = files?.nextObject() as? String {
                if files?.fileAttributes?[.type] as? FileAttributeType == .typeDirectory {
                    let git = repositoryURL.appendingPathComponent(path).appendingPathComponent(".git")
                    let isOtherRepository = FileManager.default.fileExists(atPath: git.path)
                    if path == ".git" || isOtherRepository || isIgnored(path + "/") { files?.skipDescendants() }
                } else if matches(path), !paths.contains(path), !isIgnored(path) {
                    paths.insert(path)
                }
            }
            return sorted(paths)
        }
    }
}
