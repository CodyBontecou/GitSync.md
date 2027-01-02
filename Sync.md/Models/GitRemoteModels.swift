import Foundation

/// Supported authentication strategies for a repository remote.
enum GitAuthMethod: String, Codable, Equatable, Sendable, CaseIterable {
    /// Use the app-wide GitHub OAuth/PAT token.
    case gitHubPAT = "github_pat"
    /// Do not provide credentials. Works for public HTTPS/git/file remotes.
    case none
    /// Use a username plus token/password stored in Keychain.
    case httpsToken = "https_token"
    /// Use an SSH private key stored in Keychain.
    case sshKey = "ssh_key"
}

/// A transport-only credentials payload used by `LocalGitService`.
///
/// `RepoConfig` stores only the non-secret method/username. Secrets are loaded
/// from Keychain by `AppState` and encoded into this short-lived value right
/// before libgit2 operations start.
struct GitRemoteCredentials: Codable, Equatable, Sendable {
    private static let payloadPrefix = "syncmd-auth-v1:"

    var method: GitAuthMethod
    var username: String
    var password: String
    var publicKey: String
    var privateKey: String
    var passphrase: String
    /// The address saved in `RepoConfig`, never one read from `.git/config`.
    /// Transports only hand out these credentials to this address's server.
    var savedRemoteURL: String?
    /// Another server (`GitRemoteEndpoint.description`) the user approved for
    /// this repository's pushes.
    var approvedPushEndpoint: String?

    init(
        method: GitAuthMethod,
        username: String = "",
        password: String = "",
        publicKey: String = "",
        privateKey: String = "",
        passphrase: String = "",
        savedRemoteURL: String? = nil,
        approvedPushEndpoint: String? = nil
    ) {
        self.method = method
        self.username = username
        self.password = password
        self.publicKey = publicKey
        self.privateKey = privateKey
        self.passphrase = passphrase
        self.savedRemoteURL = savedRemoteURL
        self.approvedPushEndpoint = approvedPushEndpoint
    }

    static let none = GitRemoteCredentials(method: .none)

    static func gitHubPAT(_ token: String) -> GitRemoteCredentials {
        GitRemoteCredentials(method: .gitHubPAT, username: "x-access-token", password: token)
    }

    static func httpsToken(username: String, password: String) -> GitRemoteCredentials {
        GitRemoteCredentials(method: .httpsToken, username: username, password: password)
    }

    static func sshKey(username: String, privateKey: String, publicKey: String = "", passphrase: String = "") -> GitRemoteCredentials {
        GitRemoteCredentials(
            method: .sshKey,
            username: username,
            publicKey: publicKey,
            privateKey: privateKey,
            passphrase: passphrase
        )
    }

    func scoped(to savedRemoteURL: String) -> GitRemoteCredentials {
        var scoped = self
        scoped.savedRemoteURL = savedRemoteURL
        return scoped
    }

    private var savedEndpoint: GitRemoteEndpoint? {
        savedRemoteURL.flatMap { GitRemoteEndpoint(GitRemoteURL.cloneURLString(from: $0) ?? $0) }
    }

    /// Whether the secrets may be used with `url`'s server. Fails closed when
    /// either address can't be read or no address was saved. The GitHub token
    /// is only ever for https://github.com.
    func mayAuthenticate(to url: String, forPush: Bool = false) -> Bool {
        guard let endpoint = GitRemoteEndpoint(url) else { return false }
        if method == .gitHubPAT {
            return endpoint == .gitHub && (savedRemoteURL == nil || savedEndpoint == .gitHub)
        }
        if let savedEndpoint, endpoint == savedEndpoint { return true }
        return forPush && approvedPushEndpoint == endpoint.description
    }

    /// Whether commits may be pushed to `url`. Repositories without a saved
    /// address have nothing to compare; their credentials stay refused.
    func mayPush(to url: String) -> Bool {
        guard let savedRemoteURL,
              !savedRemoteURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        let saved = GitRemoteURL.cloneURLString(from: savedRemoteURL) ?? savedRemoteURL
        if saved.trimmingCharacters(in: .whitespacesAndNewlines) == url { return true }
        guard let endpoint = GitRemoteEndpoint(url) else { return false }
        return endpoint == savedEndpoint || approvedPushEndpoint == endpoint.description
    }

    var isConfigured: Bool {
        switch method {
        case .none:
            return true
        case .gitHubPAT, .httpsToken:
            return !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .sshKey:
            return !privateKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Encodes credentials into the existing `pat:` plumbing used by the git
    /// protocol. Empty payload means "no credentials". A non-prefixed payload
    /// is treated as the legacy app-wide GitHub PAT for backward compatibility.
    var transportPayload: String {
        guard method != .none || savedRemoteURL != nil else { return "" }
        guard let data = try? JSONEncoder().encode(self) else { return "" }
        return Self.payloadPrefix + data.base64EncodedString()
    }

    static func fromTransportPayload(_ payload: String) -> GitRemoteCredentials {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .none }

        if trimmed.hasPrefix(payloadPrefix) {
            let encoded = String(trimmed.dropFirst(payloadPrefix.count))
            if let data = Data(base64Encoded: encoded),
               let decoded = try? JSONDecoder().decode(GitRemoteCredentials.self, from: data) {
                return decoded
            }
            return .none
        }

        // Legacy call sites passed the GitHub PAT directly.
        return .gitHubPAT(trimmed)
    }
}

/// The server a Git address connects to. Deliberately stricter than `URL`:
/// an address that another parser could read as a different host is rejected,
/// so a credential check can never disagree with libgit2 about the server.
struct GitRemoteEndpoint: Equatable, Sendable, CustomStringConvertible {
    let scheme: String
    let host: String
    let port: Int

    static let gitHub = GitRemoteEndpoint(scheme: "https", host: "github.com", port: 443)

    private init(scheme: String, host: String, port: Int) {
        self.scheme = scheme
        self.host = host
        self.port = port
    }

    /// `scheme://host:port` with the port always explicit; local paths are `file`.
    var description: String {
        scheme == "file" ? "file" : "\(scheme)://\(host):\(port)"
    }

    init?(_ address: String) {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty,
              !address.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }

        if let separator = address.range(of: "://") {
            let (scheme, defaultPort): (String, Int)
            switch address[..<separator.lowerBound].lowercased() {
            case "https": (scheme, defaultPort) = ("https", 443)
            case "http": (scheme, defaultPort) = ("http", 80)
            case "git": (scheme, defaultPort) = ("git", 9418)
            case "ssh", "git+ssh", "ssh+git": (scheme, defaultPort) = ("ssh", 22)
            case "file":
                self.init(scheme: "file", host: "", port: 0)
                return
            default: return nil
            }
            guard let (host, port) = Self.hostAndPort(address[separator.upperBound...].prefix { $0 != "/" }) else { return nil }
            self.init(scheme: scheme, host: host, port: port ?? defaultPort)
            return
        }

        if address.hasPrefix("/") || address.hasPrefix(".") {
            self.init(scheme: "file", host: "", port: 0)
            return
        }

        // scp-style: [user@]host:path, or a bracketed host such as
        // [host:port]:path, [user@host:port]:path and user@[::1]:path.
        guard !address.hasPrefix("-") else { return nil }
        let authority: Substring
        if let open = address.firstIndex(of: "["), address[..<open].allSatisfy({ $0 != ":" && $0 != "/" }) {
            guard let close = address[open...].firstIndex(of: "]"),
                  address[address.index(after: close)...].hasPrefix(":") else { return nil }
            let inner = address[address.index(after: open)..<close]
            if inner.filter({ $0 == ":" }).count > 1, !inner.contains("@") {
                authority = address[...close]
            } else {
                authority = Substring(address[..<open] + inner)
            }
        } else {
            guard let colon = address.firstIndex(of: ":") else { return nil }
            authority = address[..<colon]
            guard !authority.contains("/") else { return nil }
        }
        guard let (host, port) = Self.hostAndPort(authority) else { return nil }
        self.init(scheme: "ssh", host: host, port: port ?? 22)
    }

    private static func hostAndPort(_ authority: Substring) -> (host: String, port: Int?)? {
        let parts = authority.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count <= 2, let server = parts.last,
              !authority.contains(where: { $0.isWhitespace || "\\?#".contains($0) }) else { return nil }

        let host: Substring
        let rest: Substring
        if server.hasPrefix("[") {
            guard let close = server.firstIndex(of: "]") else { return nil }
            host = server[...close]
            rest = server[server.index(after: close)...]
            guard host.dropFirst().dropLast().allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == ":" || $0 == ".") }) else { return nil }
        } else {
            host = server.prefix { $0 != ":" }
            rest = server[host.endIndex...]
            guard !host.contains(where: { "%[]".contains($0) }) else { return nil }
        }
        guard !host.isEmpty, host != "[]" else { return nil }

        if rest.isEmpty || rest == ":" { return (host.lowercased(), nil) }
        let digits = rest.dropFirst()
        guard rest.hasPrefix(":"), digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = Int(digits), (1...65535).contains(port) else { return nil }
        return (host.lowercased(), port)
    }
}

/// Parsed metadata for display and validation of Git remote URLs.
struct GitRemoteURL: Equatable, Sendable {
    enum RemoteKind: Equatable, Sendable {
        case github
        case http
        case ssh
        case git
        case file
        case scpLikeSSH
    }

    let rawValue: String
    let kind: RemoteKind
    let host: String?
    let username: String?
    let pathComponents: [String]
    let isGitHubShortcut: Bool

    var isGitHub: Bool {
        if kind == .github { return true }
        return host?.lowercased() == "github.com"
    }

    var isSSH: Bool {
        kind == .ssh || kind == .scpLikeSSH
    }

    var sshPort: Int? {
        guard isSSH,
              let url = URL(string: rawValue),
              url.scheme?.lowercased() == "ssh" || url.scheme?.lowercased() == "git+ssh" else {
            return nil
        }
        return url.port
    }

    var repoName: String {
        let candidate = pathComponents.last ?? rawValue
        return Self.strippingGitSuffix(candidate)
    }

    var ownerName: String? {
        guard pathComponents.count >= 2 else { return host }
        return pathComponents[pathComponents.count - 2]
    }

    var displayPath: String {
        if let ownerName {
            return "\(ownerName)/\(repoName)"
        }
        return repoName
    }

    /// Exact GitHub owner/name target accepted by Background Sync. This deliberately
    /// rejects lookalike hosts and paths with extra components.
    var canonicalGitHubFullName: String? {
        guard isGitHub, pathComponents.count == 2 else { return nil }
        let owner = pathComponents[0]
        let name = Self.strippingGitSuffix(pathComponents[1])
        guard !owner.isEmpty, !name.isEmpty else { return nil }
        return "\(owner)/\(name)"
    }

    /// A clone URL suitable for libgit2. This preserves fully-qualified custom
    /// remotes exactly as entered; only the historical `owner/repo` shorthand is
    /// expanded to GitHub.
    var cloneURLString: String {
        if isGitHubShortcut, pathComponents.count == 2 {
            return "https://github.com/\(pathComponents[0])/\(pathComponents[1]).git"
        }
        return rawValue
    }

    static func parse(_ input: String) -> GitRemoteURL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return nil }

        // Preserve the app's historical GitHub shorthand support.
        let slashParts = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if slashParts.count == 2,
           !trimmed.contains("://"),
           !trimmed.contains(":"),
           slashParts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) {
            return GitRemoteURL(
                rawValue: trimmed,
                kind: .github,
                host: "github.com",
                username: nil,
                pathComponents: slashParts,
                isGitHubShortcut: true
            )
        }

        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() {
            switch scheme {
            case "http", "https":
                guard let host = url.host, !pathComponents(from: url).isEmpty else { return nil }
                return GitRemoteURL(
                    rawValue: trimmed,
                    kind: host.lowercased() == "github.com" ? .github : .http,
                    host: host,
                    username: url.user,
                    pathComponents: pathComponents(from: url),
                    isGitHubShortcut: false
                )
            case "ssh", "git+ssh":
                guard let host = url.host, !pathComponents(from: url).isEmpty else { return nil }
                return GitRemoteURL(
                    rawValue: trimmed,
                    kind: .ssh,
                    host: host,
                    username: url.user,
                    pathComponents: pathComponents(from: url),
                    isGitHubShortcut: false
                )
            case "git":
                guard let host = url.host, !pathComponents(from: url).isEmpty else { return nil }
                return GitRemoteURL(
                    rawValue: trimmed,
                    kind: .git,
                    host: host,
                    username: url.user,
                    pathComponents: pathComponents(from: url),
                    isGitHubShortcut: false
                )
            case "file":
                let parts = trimmedFilePathComponents(url)
                guard !parts.isEmpty else { return nil }
                return GitRemoteURL(
                    rawValue: trimmed,
                    kind: .file,
                    host: nil,
                    username: nil,
                    pathComponents: parts,
                    isGitHubShortcut: false
                )
            default:
                break
            }
        }

        // SCP-like SSH syntax: git@example.com:owner/repo.git
        if let parsed = parseSCPStyleSSH(trimmed) {
            return parsed
        }

        return nil
    }

    /// `address` without the `user:password@` an https address may carry.
    static func redactingUserInfo(_ address: String) -> String {
        guard let separator = address.range(of: "://") else { return address }
        let rest = address[separator.upperBound...]
        let authority = rest.prefix { $0 != "/" }
        guard let at = authority.lastIndex(of: "@") else { return address }
        return String(address[..<separator.upperBound] + rest[rest.index(after: at)...])
    }

    static func cloneURLString(from input: String) -> String? {
        parse(input)?.cloneURLString
    }

    private static func parseSCPStyleSSH(_ input: String) -> GitRemoteURL? {
        guard let colonIndex = input.firstIndex(of: ":") else { return nil }
        let left = String(input[..<colonIndex])
        let right = String(input[input.index(after: colonIndex)...])
        guard !left.isEmpty, !right.isEmpty, !left.contains("/") else { return nil }

        let userHost = left.split(separator: "@", maxSplits: 1).map(String.init)
        let username: String?
        let host: String
        if userHost.count == 2 {
            username = userHost[0]
            host = userHost[1]
        } else {
            username = nil
            host = userHost[0]
        }
        guard !host.isEmpty else { return nil }

        let parts = right
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard !parts.isEmpty else { return nil }

        return GitRemoteURL(
            rawValue: input,
            kind: .scpLikeSSH,
            host: host,
            username: username,
            pathComponents: parts,
            isGitHubShortcut: false
        )
    }

    private static func pathComponents(from url: URL) -> [String] {
        url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
    }

    private static func trimmedFilePathComponents(_ url: URL) -> [String] {
        url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
    }

    private static func strippingGitSuffix(_ value: String) -> String {
        value.hasSuffix(".git") ? String(value.dropLast(4)) : value
    }
}
