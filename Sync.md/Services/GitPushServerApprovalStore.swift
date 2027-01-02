import Foundation

/// The one separate push server a user approved per repository. Kept in the
/// app's own storage, never in the working copy, so a repository can't approve
/// its own push address.
final class GitPushServerApprovalStore: @unchecked Sendable {
    static let shared = GitPushServerApprovalStore(defaults: .standard)

    private let defaults: UserDefaults
    private let lock = NSLock()
    private let storageKey = "gitApprovedPushServers"

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func approvedEndpoint(repoID: UUID) -> String? {
        lock.lock(); defer { lock.unlock() }
        return load()[repoID.uuidString]
    }

    func approve(_ endpoint: GitRemoteEndpoint, repoID: UUID) {
        update { $0[repoID.uuidString] = endpoint.description }
    }

    func revoke(repoID: UUID) {
        update { $0[repoID.uuidString] = nil }
    }

    private func update(_ change: (inout [String: String]) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var all = load()
        change(&all)
        defaults.set(all, forKey: storageKey)
    }

    private func load() -> [String: String] {
        defaults.dictionary(forKey: storageKey) as? [String: String] ?? [:]
    }
}
