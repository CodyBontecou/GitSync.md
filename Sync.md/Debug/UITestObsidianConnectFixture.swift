#if DEBUG
import Foundation
import CryptoKit

/// Seeds one signed-in GitHub vault (sample data, a placeholder token, no
/// network) with a pending Obsidian connection request and a recipient key, so
/// an e2e test can open `syncmd://obsidian/connect` and observe the result.
@MainActor
enum UITestObsidianConnectFixture {
    static let repoID = UUID(uuidString: "0B51D1A0-0000-4000-8000-00000000A001")!
    static let requestID = "0B51D1A0-0000-4000-8000-00000000B002"
    static let remote = "https://github.com/syncmd-uitest-fixtures/obsidian-connect.git"
    static let folder = "obsidian-connect-fixture"

    private static var vaultURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(folder, isDirectory: true)
    }

    static func responseExists(_ state: AppState) -> Bool {
        FileManager.default.fileExists(atPath: vaultURL.appendingPathComponent(".git/gitsync-obsidian/response.json").path)
    }

    static func seed(into state: AppState) {
        let remotePath = UITestGitFixtures.gitToolsBareRemotePath
        do {
            try UITestGitFixtures.resetFixtureArea()
            try UITestGitFixtures.commitToBare(atPath: remotePath,
                                               files: ["README.md": Data("# Obsidian connect fixture\n".utf8)],
                                               message: "Base state")
            try UITestGitFixtures.clone(fromBareAtPath: remotePath, toWorktreeAtPath: vaultURL.path)
            let headSHA = try UITestGitFixtures.headHexSHA(atPath: vaultURL.path)
            // Point origin at the GitHub URL the handoff requires; nothing is fetched.
            let configURL = vaultURL.appendingPathComponent(".git/config")
            let config = try String(contentsOf: configURL, encoding: .utf8)
            let rewritten = config.components(separatedBy: "\n").map { line -> String in
                line.trimmingCharacters(in: .whitespaces).hasPrefix("url =") ? "\turl = \(remote)" : line
            }.joined(separator: "\n")
            try rewritten.write(to: configURL, atomically: true, encoding: .utf8)

            state.isSignedIn = true
            state.hasCompletedOnboarding = true
            state.hasSeenOnboarding = true
            state.isDemoMode = false
            state.gitHubUsername = "sample-developer"
            state.pat = "fixture-placeholder-token"
            let repo = RepoConfig(
                id: repoID, repoURL: remote, branch: "main",
                authorName: "Sample Developer", authorEmail: "developer@example.com",
                vaultFolderName: folder, authMethod: .gitHubPAT,
                gitState: GitState(commitSHA: headSHA, treeSHA: "", branch: "main", blobSHAs: [:],
                                   lastSyncDate: .distantPast)
            )
            state.repos = [repo]
            state.syncStateByRepo = [repo.id: .upToDate]

            let handoff = ObsidianCredentialHandoff()
            try handoff.prepare(vaultURL: vaultURL, repoID: repoID, remoteURL: remote, requestID: requestID)
            struct Recipient: Encodable { let version: Int; let requestID: String; let publicKey: String }
            let key = P256.KeyAgreement.PrivateKey().publicKey.x963Representation.base64EncodedString()
            let data = try JSONEncoder().encode(Recipient(version: 1, requestID: requestID, publicKey: key))
            try data.write(to: vaultURL.appendingPathComponent(ObsidianCredentialHandoff.directory + "/recipient.json"))
        } catch {
            assertionFailure("UITest Obsidian connect fixture seeding failed: \(error)")
        }
    }
}
#endif
