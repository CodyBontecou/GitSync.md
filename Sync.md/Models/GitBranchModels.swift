import Foundation

enum GitBranchScope: String, Codable, Sendable {
    case local
    case remote
}

struct GitBranchInfo: Identifiable, Codable, Sendable, Equatable {
    let name: String
    let shortName: String
    let scope: GitBranchScope
    let isCurrent: Bool
    let upstreamShortName: String?
    let aheadBy: Int?
    let behindBy: Int?

    var id: String { "\(scope.rawValue):\(name)" }
}

struct BranchInventory: Codable, Sendable, Equatable {
    let local: [GitBranchInfo]
    let remote: [GitBranchInfo]
    let detachedHeadOID: String?

    static let empty = BranchInventory(local: [], remote: [], detachedHeadOID: nil)
}

extension GitBranchInfo {
    /// For a remote-tracking branch such as `origin/feature-x`, the name a
    /// local tracking branch gets (`feature-x`). `nil` for local branches and
    /// for refs without a `<remote>/` prefix.
    var localNameForRemote: String? {
        guard scope == .remote else { return nil }
        let parts = shortName.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return String(parts[1])
    }
}

extension BranchInventory {
    /// Remote branches (e.g. pushed from another machine) that have no local
    /// branch yet: no local branch has the same name or tracks them.
    var remoteOnly: [GitBranchInfo] {
        let localNames = Set(local.map(\.shortName))
        let trackedUpstreams = Set(local.compactMap(\.upstreamShortName))
        return remote.filter { branch in
            guard let localName = branch.localNameForRemote, localName != "HEAD" else { return false }
            return !localNames.contains(localName) && !trackedUpstreams.contains(branch.shortName)
        }
    }
}
