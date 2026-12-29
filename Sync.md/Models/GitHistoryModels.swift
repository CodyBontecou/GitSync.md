import Foundation

struct GitCommitSummary: Identifiable, Codable, Sendable, Equatable {
    let oid: String
    let shortOID: String
    let message: String
    let authorName: String
    let authorEmail: String
    let authoredDate: Date

    var id: String { oid }
}

struct GitCommitFileChange: Codable, Sendable, Equatable {
    let path: String
    let oldPath: String?
    let newPath: String?
    let changeType: GitDiffChangeType
}

struct GitCommitDetail: Codable, Sendable, Equatable {
    let oid: String
    let message: String
    let authorName: String
    let authorEmail: String
    let authoredDate: Date
    let committerName: String
    let committerEmail: String
    let committedDate: Date
    let parentOIDs: [String]
    let changedFiles: [GitCommitFileChange]
}

/// How far `git reset` goes when it moves the current branch.
enum GitResetMode: String, Sendable, CaseIterable, Identifiable {
    /// Move the branch only; the undone commits' changes stay staged.
    case soft
    /// Move the branch and unstage; the changes stay in the files.
    case mixed
    /// Move the branch and make the files match; uncommitted work is lost.
    case hard

    var id: String { rawValue }
}
