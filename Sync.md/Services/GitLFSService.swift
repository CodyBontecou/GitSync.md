import Foundation
import CryptoKit
import Clibgit2
import libgit2

@discardableResult
private func lfsGitCheck(_ code: Int32, context: String) throws -> Int32 {
    guard code >= 0 else {
        let message: String
        if let err = git_error_last(), let cMessage = err.pointee.message {
            message = String(cString: cMessage)
        } else {
            message = String(localized: "Unknown git error")
        }
        throw LocalGitError.lfsFailed("\(context): \(message)")
    }
    return code
}

// MARK: - Git LFS Pointer

struct GitLFSPointer: Equatable, Hashable, Sendable {
    static let versionLine = "version https://git-lfs.github.com/spec/v1"

    let oid: String
    let size: Int64

    init(oid: String, size: Int64) {
        self.oid = oid.lowercased()
        self.size = size
    }

    init?(data: Data) {
        guard data.count <= 2048,
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.first == Self.versionLine else { return nil }

        var parsedOID: String?
        var parsedSize: Int64?

        for line in lines.dropFirst() {
            if line.hasPrefix("oid sha256:") {
                let value = String(line.dropFirst("oid sha256:".count)).lowercased()
                guard value.count == 64,
                      value.allSatisfy({ $0.isHexDigit }) else {
                    return nil
                }
                parsedOID = value
            } else if line.hasPrefix("size ") {
                parsedSize = Int64(line.dropFirst("size ".count))
            }
        }

        guard let parsedOID, let parsedSize, parsedSize >= 0 else { return nil }
        self.oid = parsedOID
        self.size = parsedSize
    }

    var serializedString: String {
        """
        \(Self.versionLine)
        oid sha256:\(oid)
        size \(size)

        """
    }

    static func sha256Hex(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Throws `CancellationError` between chunks once `isCancelled` is true.
    static func sha256HexAndSize(
        forFileAt url: URL,
        isCancelled: (() -> Bool)? = nil
    ) throws -> (oid: String, size: Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var hasher = SHA256()
        var totalSize: Int64 = 0
        var reachedEnd = false
        while !reachedEnd {
            if isCancelled?() == true { throw CancellationError() }
            // Each 1 MB chunk is autoreleased Foundation storage. Without a
            // pool per iteration none of it is freed until the loop ends, so
            // hashing a multi-GB object held the whole file in memory and
            // could get the app terminated mid-pull (issue #520).
            try autoreleasepool {
                let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
                if chunk.isEmpty {
                    reachedEnd = true
                } else {
                    hasher.update(data: chunk)
                    totalSize += Int64(chunk.count)
                }
            }
        }

        let digest = hasher.finalize()
        return (digest.map { String(format: "%02x", $0) }.joined(), totalSize)
    }
}

// MARK: - Hydrated LFS Clean-Status Cache

/// Remembers which downloaded LFS files were proven unchanged by reading them
/// in full, so a scan doesn't read them again (issue #520: a pull scans up to
/// five times). An entry counts only while the file's inode, size,
/// modification time and change time are all the same. The file system sets the
/// change time on every write, and restoring the modification time sets it
/// too, so size and date alone never prove a file clean.
///
/// Only status scans use this. A pull hashes each LFS file again right before
/// replacing it (`normalizeHydratedFilesForSafeCheckout`).
enum GitLFSCleanStatusCacheStore {
    struct FileIdentity: Codable, Equatable {
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int
    }

    private struct Entry: Codable, Equatable {
        let pointerOID: String
        let identity: FileIdentity
    }

    private struct Cache: Codable {
        var entries: [String: Entry] = [:]
    }

    /// A file changed this recently could change again without its change time
    /// moving, so it is read again next time.
    static let settleTime: TimeInterval = 1
    private static let saveInterval: TimeInterval = 2

    private static let lock = NSLock()
    private static var memory: [String: Cache] = [:]
    private static var unsaved: Set<String> = []
    private static var lastSave: [String: Date] = [:]

    /// Nil for anything but a regular file on APFS. Other file systems (a
    /// folder on a USB drive or a server) may not keep a real change time.
    static func identity(of fileURL: URL) -> FileIdentity? {
        var info = stat()
        guard lstat(fileURL.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        var volume = statfs()
        guard statfs(fileURL.path, &volume) == 0 else { return nil }
        let type = withUnsafeBytes(of: &volume.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard type == "apfs" else { return nil }
        return FileIdentity(
            inode: UInt64(info.st_ino),
            size: Int64(info.st_size),
            modifiedSeconds: info.st_mtimespec.tv_sec,
            modifiedNanoseconds: info.st_mtimespec.tv_nsec,
            changedSeconds: info.st_ctimespec.tv_sec,
            changedNanoseconds: info.st_ctimespec.tv_nsec
        )
    }

    static func isKnownClean(repositoryURL: URL, path: String, pointer: GitLFSPointer, identity: FileIdentity) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let entry = loadLocked(cacheURL: cacheURL(repositoryURL: repositoryURL)).entries[normalizedPath(path)]
        return entry == Entry(pointerOID: pointer.oid, identity: identity) && identity.size == pointer.size
    }

    /// Call only after reading the whole file and matching it to `pointer`.
    /// `identity` is from before the read, which began at `readStarted`.
    static func markClean(
        repositoryURL: URL,
        path: String,
        pointer: GitLFSPointer,
        fileURL: URL,
        identity: FileIdentity,
        readStarted: Date
    ) {
        let changed = TimeInterval(identity.changedSeconds) + TimeInterval(identity.changedNanoseconds) / 1e9
        guard readStarted.timeIntervalSince1970 - changed >= settleTime,
              self.identity(of: fileURL) == identity else { return }

        let cacheURL = cacheURL(repositoryURL: repositoryURL)
        lock.lock()
        defer { lock.unlock() }
        var cache = loadLocked(cacheURL: cacheURL)
        cache.entries[normalizedPath(path)] = Entry(pointerOID: pointer.oid, identity: identity)
        memory[cacheURL.path] = cache
        unsaved.insert(cacheURL.path)
        // Saved during the scan as well, so one that is stopped partway
        // doesn't start over.
        if Date().timeIntervalSince(lastSave[cacheURL.path] ?? .distantPast) >= saveInterval {
            saveLocked(cacheURL: cacheURL)
        }
    }

    static func save(repositoryURL: URL) {
        let cacheURL = cacheURL(repositoryURL: repositoryURL)
        lock.lock()
        defer { lock.unlock() }
        saveLocked(cacheURL: cacheURL)
    }

    /// Forces the next lookup to read the saved file, as after a relaunch.
    static func forgetMemory() {
        lock.lock()
        defer { lock.unlock() }
        memory = [:]
        unsaved = []
        lastSave = [:]
    }

    private static func cacheURL(repositoryURL: URL) -> URL {
        repositoryURL
            .appendingPathComponent(".git/syncmd", isDirectory: true)
            .appendingPathComponent("lfs-clean-cache.json")
    }

    private static func normalizedPath(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "/").precomposedStringWithCanonicalMapping
    }

    private static func loadLocked(cacheURL: URL) -> Cache {
        if let cached = memory[cacheURL.path] { return cached }
        // Files written by older versions don't decode and are replaced.
        let cache = (try? Data(contentsOf: cacheURL))
            .flatMap { try? JSONDecoder().decode(Cache.self, from: $0) } ?? Cache()
        memory[cacheURL.path] = cache
        return cache
    }

    private static func saveLocked(cacheURL: URL) {
        guard unsaved.remove(cacheURL.path) != nil, let cache = memory[cacheURL.path] else { return }
        lastSave[cacheURL.path] = Date()
        do {
            try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(cache).write(to: cacheURL, options: .atomic)
        } catch {
            // Best-effort performance cache only; correctness falls back to hashing.
        }
    }
}

// MARK: - .gitattributes LFS Matching

struct GitLFSAttributes: Sendable {
    /// The attributes an LFS rule sets, in the order Android writes them.
    static let trackingKeys = ["filter", "diff", "merge", "text"]

    private struct Rule: Sendable {
        let pattern: String
        let attributes: [String]
        let isLockable: Bool?

        /// The last setting of `key` in this rule as it is written in the
        /// file ("-text", "diff=lfs"), nil when the rule doesn't name it.
        func setting(_ key: String) -> String? {
            attributes.last { $0 == key || $0 == "-\(key)" || $0 == "!\(key)" || $0.hasPrefix("\(key)=") }
        }
    }

    private let rules: [Rule]

    init(text: String) {
        // Split on bytes: Swift sees CRLF as one character that isn't "\n".
        self.rules = text.utf8
            .split(separator: 0x0A)
            .compactMap { rawLine in
                let trimmed = String(decoding: rawLine, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }

                let pattern: String
                var attributes: [String]
                if let quoted = Self.quotedPattern(in: trimmed) {
                    pattern = quoted.pattern
                    attributes = Self.tokens(in: quoted.rest)
                } else {
                    let tokens = Self.tokens(in: trimmed)
                    guard let first = tokens.first else { return nil }
                    pattern = first
                    attributes = Array(tokens.dropFirst())
                }
                // Git's built-in macro.
                attributes = attributes.flatMap { $0 == "binary" ? ["binary", "-diff", "-merge", "-text"] : [$0] }
                let isLockable: Bool? = attributes.contains("lockable") ? true : (attributes.contains("-lockable") ? false : nil)
                return Rule(pattern: pattern, attributes: attributes, isLockable: isLockable)
            }
    }

    static func load(from repositoryURL: URL) -> GitLFSAttributes {
        let attributesURL = repositoryURL.appendingPathComponent(".gitattributes")
        let text = (try? String(contentsOf: attributesURL, encoding: .utf8)) ?? ""
        return GitLFSAttributes(text: text)
    }

    func isLFSTracked(path: String) -> Bool {
        lfsTrackingDecision(path: path) ?? false
    }

    /// True for LFS, false for any other explicit `filter` setting, nil when
    /// no rule decides it.
    func lfsTrackingDecision(path: String) -> Bool? {
        switch attribute("filter", path: path) {
        case "!filter": return nil
        case let value: return value == "filter=lfs"
        }
    }

    func isLockable(path: String) -> Bool {
        lastValue(path: path) { $0.isLockable } ?? false
    }

    func hasExplicitLFSTrackingPattern(_ pattern: String) -> Bool {
        rules.contains { $0.pattern == pattern && $0.setting("filter") == "filter=lfs" }
    }

    var hasRegularGitChoice: Bool {
        rules.contains { $0.setting("filter") == "-filter" }
    }

    /// The setting in effect for `path` as written in `.gitattributes`:
    /// "text", "-text", "diff=lfs", or "!key" when unspecified.
    func attribute(_ key: String, path: String) -> String {
        lastValue(path: path) { $0.setting(key) } ?? "!\(key)"
    }

    private func lastValue<Value>(path: String, _ value: (Rule) -> Value?) -> Value? {
        let normalizedPath = path.replacingOccurrences(of: "\\", with: "/")
        for rule in rules.reversed() {
            if let found = value(rule), Self.matches(pattern: rule.pattern, path: normalizedPath) { return found }
        }
        return nil
    }

    /// The C-unquoted pattern of a line that starts with a quote, and the rest
    /// of the line. Nil when the line isn't quoted or the quote never ends.
    private static func quotedPattern(in line: String) -> (pattern: String, rest: String)? {
        let bytes = Array(line.utf8)
        guard bytes.first == UInt8(ascii: "\"") else { return nil }
        let named: [UInt8: UInt8] = [
            UInt8(ascii: "a"): 0x07, UInt8(ascii: "b"): 0x08, UInt8(ascii: "t"): 0x09, UInt8(ascii: "n"): 0x0A,
            UInt8(ascii: "v"): 0x0B, UInt8(ascii: "f"): 0x0C, UInt8(ascii: "r"): 0x0D,
            UInt8(ascii: "\""): 0x22, UInt8(ascii: "\\"): 0x5C,
        ]
        var pattern: [UInt8] = []
        var position = 1
        while position < bytes.count {
            let byte = bytes[position]
            position += 1
            if byte == UInt8(ascii: "\"") {
                return (String(decoding: pattern, as: UTF8.self), String(decoding: bytes[position...], as: UTF8.self))
            }
            guard byte == UInt8(ascii: "\\") else {
                pattern.append(byte)
                continue
            }
            guard position < bytes.count else { return nil }
            if let value = named[bytes[position]] {
                pattern.append(value)
                position += 1
            } else if position + 3 <= bytes.count,
                      let value = UInt8(String(decoding: bytes[position..<(position + 3)], as: UTF8.self), radix: 8) {
                pattern.append(value)
                position += 3
            } else {
                return nil
            }
        }
        return nil
    }

    private static func tokens(in line: String) -> [String] {
        var result: [String] = []
        var current = ""
        var isQuoted = false
        var isEscaped = false

        for character in line {
            if isEscaped {
                current.append("\\")
                current.append(character)
                isEscaped = false
                continue
            }

            if character == "\\" {
                isEscaped = true
                continue
            }

            if character == "\"" {
                isQuoted.toggle()
                continue
            }

            if !isQuoted, character == " " || character == "\t" {
                if !current.isEmpty {
                    result.append(current)
                    current = ""
                }
                continue
            }

            current.append(character)
        }

        if isEscaped {
            current.append("\\")
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    private static func matches(pattern rawPattern: String, path: String) -> Bool {
        var pattern = rawPattern
        if pattern.hasPrefix("/") {
            pattern.removeFirst()
        }

        if !pattern.contains("/") {
            return wildcardMatch(pattern: pattern, text: URL(fileURLWithPath: path).lastPathComponent)
        }

        return wildcardMatch(pattern: pattern, text: path)
    }

    private static func wildcardMatch(pattern: String, text: String) -> Bool {
        let patternChars = Array(pattern)
        let textChars = Array(text)
        var memo: [String: Bool] = [:]

        func match(_ p: Int, _ t: Int) -> Bool {
            let key = "\(p):\(t)"
            if let cached = memo[key] { return cached }

            let result: Bool
            if p == patternChars.count {
                result = t == textChars.count
            } else if patternChars[p] == "\\" {
                if p + 1 < patternChars.count {
                    result = t < textChars.count && patternChars[p + 1] == textChars[t] && match(p + 2, t + 1)
                } else {
                    result = t < textChars.count && textChars[t] == "\\" && match(p + 1, t + 1)
                }
            } else if patternChars[p] == "*" {
                if p + 1 < patternChars.count, patternChars[p + 1] == "*" {
                    var next = p + 2
                    if next < patternChars.count, patternChars[next] == "/" {
                        next += 1
                    }
                    result = match(next, t) || (t < textChars.count && match(p, t + 1))
                } else {
                    result = match(p + 1, t) || (t < textChars.count && textChars[t] != "/" && match(p, t + 1))
                }
            } else if patternChars[p] == "?" {
                result = t < textChars.count && textChars[t] != "/" && match(p + 1, t + 1)
            } else {
                result = t < textChars.count && patternChars[p] == textChars[t] && match(p + 1, t + 1)
            }

            memo[key] = result
            return result
        }

        return match(0, 0)
    }
}

// MARK: - Git LFS Auto Tracking Policy

struct GitLFSAutoTrackingCandidate: Equatable, Sendable, Identifiable {
    enum Reason: Equatable, Sendable {
        case knownBinaryExtension(String)
        case largeBinary
    }

    var id: String { path }
    let path: String
    let sizeBytes: Int64
    let patterns: [String]
    let reason: Reason
}

struct GitLFSAutoTrackingPolicy: Sendable {
    struct Rule: Sendable {
        let patterns: [String]
    }

    static let lfsAttributes = "filter=lfs diff=lfs merge=lfs -text"

    static let defaultBinaryExtensions: Set<String> = [
        "pdf",
        "mp4", "mov", "m4v", "webm",
        "mp3", "wav", "m4a", "aac", "flac",
        "zip", "tar", "gz", "tgz", "7z", "rar", "dmg",
        "psd", "ai", "sketch", "fig",
        "heic", "heif", "raw", "dng"
    ]

    static let `default` = GitLFSAutoTrackingPolicy()
    static let disabled = GitLFSAutoTrackingPolicy(binaryExtensions: [], largeFileThresholdBytes: .max)

    let binaryExtensions: Set<String>
    let largeFileThresholdBytes: Int64

    init(
        binaryExtensions: Set<String> = GitLFSAutoTrackingPolicy.defaultBinaryExtensions,
        largeFileThresholdBytes: Int64 = 10 * 1024 * 1024
    ) {
        self.binaryExtensions = Set(binaryExtensions.map { $0.lowercased() })
        self.largeFileThresholdBytes = largeFileThresholdBytes
    }

    func rule(forPath path: String, fileURL: URL) throws -> Rule? {
        let normalizedPath = path.replacingOccurrences(of: "\\", with: "/")
        let known = extensionPatterns(forPath: normalizedPath)
        if !known.isEmpty { return Rule(patterns: known) }

        let size = try fileSize(at: fileURL)
        guard size > largeFileThresholdBytes,
              try isBinaryFile(at: fileURL) else {
            return nil
        }

        return Rule(patterns: [GitLFSTracking.exactPattern(normalizedPath)])
    }

    /// `*.ext` in lower, upper and the file's own case, or nothing when the
    /// extension isn't one of `binaryExtensions`.
    func extensionPatterns(forPath path: String) -> [String] {
        let pathExtension = URL(fileURLWithPath: path).pathExtension
        guard binaryExtensions.contains(pathExtension.lowercased()) else { return [] }
        let lower = pathExtension.lowercased()
        let upper = lower.uppercased()
        var variants: [String] = []
        for candidate in [lower, upper, pathExtension] where !candidate.isEmpty && !variants.contains(candidate) {
            variants.append(candidate)
        }
        return variants.map { "*.\($0)" }
    }

    private func fileSize(at fileURL: URL) throws -> Int64 {
        let values = try fileURL.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }

    private func isBinaryFile(at fileURL: URL, sampleSize: Int = 8192) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let sample = try handle.read(upToCount: sampleSize) ?? Data()
        guard !sample.isEmpty else { return false }
        if sample.contains(0) { return true }
        return String(data: sample, encoding: .utf8) == nil
    }
}

// MARK: - HTTP Transport

protocol GitLFSHTTPTransport: AnyObject, Sendable {
    func response(for request: URLRequest, body: Data?) async throws -> (Data, HTTPURLResponse)
    /// Streams a GET response body without holding it in memory.
    /// `onResponse` runs once, before any body bytes, and may throw to reject
    /// the response; `onChunk` then receives the body in order. Cancellation
    /// is reported as `CancellationError`.
    func streamResponse(
        for request: URLRequest,
        onResponse: @escaping @Sendable (HTTPURLResponse) throws -> Void,
        onChunk: @escaping @Sendable (Data) throws -> Void
    ) async throws
}

extension GitLFSHTTPTransport {
    /// Fallback for transports without streaming (test doubles): the body is
    /// read whole and delivered as one chunk.
    func streamResponse(
        for request: URLRequest,
        onResponse: @escaping @Sendable (HTTPURLResponse) throws -> Void,
        onChunk: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        let (data, response) = try await response(for: request, body: nil)
        try onResponse(response)
        if !data.isEmpty { try onChunk(data) }
    }
}

/// URLSession delegate that hands body bytes to the caller as they arrive, so
/// a multi-gigabyte LFS object never sits in memory (issue #353).
private final class GitLFSStreamingDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let onResponse: @Sendable (HTTPURLResponse) throws -> Void
    private let onChunk: @Sendable (Data) throws -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var callbackError: Error?

    init(
        onResponse: @escaping @Sendable (HTTPURLResponse) throws -> Void,
        onChunk: @escaping @Sendable (Data) throws -> Void
    ) {
        self.onResponse = onResponse
        self.onChunk = onChunk
    }

    func attach(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock(); defer { lock.unlock() }
        self.continuation = continuation
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            guard let http = response as? HTTPURLResponse else {
                throw LocalGitError.lfsFailed(String(localized: "Git LFS server returned a non-HTTP response."))
            }
            try onResponse(http)
            completionHandler(.allow)
        } catch {
            record(error)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try onChunk(data)
        } catch {
            record(error)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        let callbackError = self.callbackError
        lock.unlock()
        if let callbackError {
            continuation?.resume(throwing: callbackError)
        } else if let error = error as? URLError, error.code == .cancelled {
            continuation?.resume(throwing: CancellationError())
        } else if let error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
    }

    private func record(_ error: Error) {
        lock.lock(); defer { lock.unlock() }
        if callbackError == nil { callbackError = error }
    }
}

extension URLSession: GitLFSHTTPTransport {
    func streamResponse(
        for request: URLRequest,
        onResponse: @escaping @Sendable (HTTPURLResponse) throws -> Void,
        onChunk: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        try Task.checkCancellation()
        let delegate = GitLFSStreamingDelegate(onResponse: onResponse, onChunk: onChunk)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        // A session per download: delegate callbacks belong to a session,
        // and this keeps the shared session's configuration.
        let configuration = configuration
        #if DEBUG
        UITestLFSServer.attach(to: configuration)
        #endif
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                delegate.attach(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func response(for request: URLRequest, body: Data?) async throws -> (Data, HTTPURLResponse) {
        let tuple: (Data, URLResponse)
        do {
            if let body {
                tuple = try await upload(for: request, from: body)
            } else {
                tuple = try await data(for: request)
            }
        } catch let error as URLError where error.code == .cancelled {
            // Foundation reports canceled HTTP tasks as URLError(-999), not
            // CancellationError. Preserve cancellation semantics so a pull
            // that already advanced Git retains its SHA with interruption
            // guidance rather than a generic LFS hydration failure.
            throw CancellationError()
        }

        guard let response = tuple.1 as? HTTPURLResponse else {
            throw LocalGitError.lfsFailed(String(localized: "Git LFS server returned a non-HTTP response."))
        }
        return (tuple.0, response)
    }
}

// MARK: - Git LFS Auth

enum GitLFSOperation: String, Sendable {
    case download
    case upload
}

struct GitLFSAccess: Equatable, Sendable {
    let href: URL
    let headers: [String: String]
    let expiresAt: Date?

    init(href: URL, headers: [String: String] = [:], expiresAt: Date? = nil) {
        self.href = href
        self.headers = headers
        self.expiresAt = expiresAt
    }

    func isExpired(now: Date, leeway: TimeInterval = 60) -> Bool {
        guard let expiresAt else { return false }
        return now.addingTimeInterval(leeway) >= expiresAt
    }
}

// MARK: - Git LFS Locking

struct GitLFSLockOwner: Codable, Equatable, Sendable {
    let name: String?
    let email: String?

    init(name: String? = nil, email: String? = nil) {
        self.name = name
        self.email = email
    }
}

struct GitLFSLock: Codable, Equatable, Sendable {
    let id: String
    let path: String
    let lockedAt: Date?
    let owner: GitLFSLockOwner?

    init(id: String, path: String, lockedAt: Date? = nil, owner: GitLFSLockOwner? = nil) {
        self.id = id
        self.path = path
        self.lockedAt = lockedAt
        self.owner = owner
    }

    enum CodingKeys: String, CodingKey {
        case id
        case path
        case lockedAt = "locked_at"
        case owner
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.path = try container.decode(String.self, forKey: .path)
        self.owner = try container.decodeIfPresent(GitLFSLockOwner.self, forKey: .owner)
        if let lockedAtString = try container.decodeIfPresent(String.self, forKey: .lockedAt) {
            self.lockedAt = Self.parseDate(lockedAtString)
        } else {
            self.lockedAt = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(path, forKey: .path)
        try container.encodeIfPresent(owner, forKey: .owner)
        if let lockedAt {
            try container.encode(Self.dateFormatter.string(from: lockedAt), forKey: .lockedAt)
        }
    }

    private static func parseDate(_ string: String) -> Date? {
        if let date = dateFormatter.date(from: string) { return date }
        return fractionalDateFormatter.date(from: string)
    }

    private static let dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let fractionalDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

struct GitLFSListLocksResult: Equatable, Sendable {
    let locks: [GitLFSLock]
    let nextCursor: String?
    let lockingSupported: Bool

    static let unsupported = GitLFSListLocksResult(locks: [], nextCursor: nil, lockingSupported: false)
}

struct GitLFSLockVerificationResult: Equatable, Sendable {
    let ours: [GitLFSLock]
    let theirs: [GitLFSLock]
    let nextCursor: String?
    let lockingSupported: Bool

    static let unsupported = GitLFSLockVerificationResult(ours: [], theirs: [], nextCursor: nil, lockingSupported: false)
}

enum GitLFSLockRelease: Equatable, Sendable {
    case released
    case heldBySomeoneElse
}

struct GitLFSSSHAuthRequest: Equatable, Sendable {
    let username: String
    let host: String
    let port: Int
    let repositoryPath: String
    let operation: GitLFSOperation

    init(remote: GitRemoteURL, credentials: GitRemoteCredentials, operation: GitLFSOperation) throws {
        guard remote.isSSH, let host = remote.host else {
            throw LocalGitError.lfsFailed(String(localized: "Git LFS SSH authentication requires an SSH remote URL."))
        }

        let configuredUsername = credentials.username.trimmingCharacters(in: .whitespacesAndNewlines)
        self.username = configuredUsername.isEmpty ? (remote.username ?? "git") : configuredUsername
        self.host = host
        self.port = remote.sshPort ?? 22
        self.repositoryPath = remote.pathComponents.joined(separator: "/")
        self.operation = operation

        guard !repositoryPath.isEmpty else {
            throw LocalGitError.lfsFailed(String(localized: "Git LFS SSH authentication could not determine the repository path."))
        }
    }

    var command: String {
        "git-lfs-authenticate \(Self.shellQuote(repositoryPath)) \(operation.rawValue)"
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

protocol GitLFSSSHAuthenticator: AnyObject, Sendable {
    func authenticate(request: GitLFSSSHAuthRequest, credentials: GitRemoteCredentials) async throws -> GitLFSAccess
}

private struct GitLFSAuthenticationHTTPError: Error {
    let statusCode: Int
    let context: String
    let responseMessage: String?

    init(statusCode: Int, context: String, responseMessage: String? = nil) {
        self.statusCode = statusCode
        self.context = context
        self.responseMessage = responseMessage
    }

    var isAuthFailure: Bool { statusCode == 401 || statusCode == 403 }

    var message: String {
        let base = "\(context) failed with HTTP \(statusCode)."
        guard let responseMessage,
              !responseMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return base
        }
        return "\(base) \(responseMessage)"
    }
}

// MARK: - Git LFS Download Helpers

/// A download URL refused with a status that a fresh batch link can fix.
struct GitLFSDownloadHTTPError: LocalizedError, Sendable {
    let statusCode: Int
    let oid: String

    var isExpiredOrUnauthorized: Bool { [401, 403, 404, 410].contains(statusCode) }

    var errorDescription: String? {
        String(localized: "Download LFS object \(oid) failed with HTTP \(statusCode).")
    }
}

/// Appends a streamed object body to its partial file and refuses more bytes
/// than the pointer promises. Callbacks arrive on one serial delegate queue.
final class GitLFSPartialObjectWriter: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private let expectedSize: Int64
    private var written: Int64 = 0
    private var started = false
    private var closed = false

    init(fileURL: URL, expectedSize: Int64) throws {
        handle = try FileHandle(forWritingTo: fileURL)
        self.expectedSize = expectedSize
    }

    /// Positions the file for the response: `offset` bytes are kept, anything
    /// after them is dropped.
    func start(at offset: Int64) throws {
        lock.lock(); defer { lock.unlock() }
        try handle.truncate(atOffset: UInt64(offset))
        try handle.seek(toOffset: UInt64(offset))
        written = offset
        started = true
    }

    /// Returns how many bytes of the object are now on disk.
    @discardableResult
    func append(_ chunk: Data) throws -> Int64 {
        lock.lock(); defer { lock.unlock() }
        guard started, !closed else {
            throw LocalGitError.lfsFailed(String(localized: "Git LFS download wrote before its response was checked."))
        }
        guard written + Int64(chunk.count) <= expectedSize else {
            try handle.truncate(atOffset: 0)
            written = 0
            throw LocalGitError.lfsFailed(String(localized: "Git LFS server sent more bytes than the object's size."))
        }
        try handle.write(contentsOf: chunk)
        written += Int64(chunk.count)
        return written
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        try? handle.synchronize()
        try? handle.close()
    }
}

/// Totals for one hydration's downloads, reported to whoever watches the
/// repository (the foreground sync sheet shows them as an LFS step).
final class GitLFSDownloadProgress: @unchecked Sendable {
    private let lock = NSLock()
    private let path: String
    private let totalObjects: Int
    private let totalBytes: Int64
    private var finishedObjects = 0
    private var finishedBytes: Int64 = 0
    private var currentBytes: Int64 = 0
    private let observer: (@Sendable (GitTransferEvent) -> Void)?
    private var lastObserved: TimeInterval = 0

    init(
        path: String, totalObjects: Int, totalBytes: Int64,
        observer: (@Sendable (GitTransferEvent) -> Void)? = nil
    ) {
        self.observer = observer
        self.path = path
        self.totalObjects = totalObjects
        self.totalBytes = totalBytes
    }

    func update(_ pointer: GitLFSPointer, bytesOnDisk: Int64) {
        lock.lock()
        currentBytes = min(bytesOnDisk, pointer.size)
        lock.unlock()
        report(always: false)
    }

    func finishObject(_ pointer: GitLFSPointer) {
        lock.lock()
        finishedObjects += 1
        finishedBytes += pointer.size
        currentBytes = 0
        lock.unlock()
        report()
    }

    func report() {
        report(always: true)
    }

    private func report(always: Bool) {
        lock.lock()
        let event = GitTransferEvent.lfsDownloadProgress(
            completedObjects: finishedObjects,
            totalObjects: totalObjects,
            completedBytes: min(totalBytes, finishedBytes + currentBytes),
            totalBytes: totalBytes
        )
        // Bytes arrive in many small chunks; the observer gets ~10 a second.
        let now = ProcessInfo.processInfo.systemUptime
        let notify = always || now - lastObserved >= 0.1
        if notify { lastObserved = now }
        lock.unlock()
        GitTransferProgressCenter.shared.report(path: path, event)
        if notify { observer?(event) }
    }
}

/// Paths whose Git LFS files a clone or pull has checked out as pointers but
/// not yet replaced with their content. Kept in `.git` so that hydration
/// interrupted by cancellation, a crash or the end of background time is
/// finished by the next pull, even one that finds HEAD already current
/// (issue #353). `paths == nil` means the whole working tree.
struct GitLFSPendingHydration: Codable, Equatable, Sendable {
    var paths: [String]?

    private static let lock = NSLock()

    private static func markerURL(_ localURL: URL) -> URL {
        localURL.appendingPathComponent(".git/syncmd-lfs-pending.json")
    }

    static func load(from localURL: URL) -> GitLFSPendingHydration? {
        lock.lock(); defer { lock.unlock() }
        return loadLocked(localURL)
    }

    /// Adds `candidatePaths` (nil = everything) to the record and returns the
    /// combined set to hydrate now. Nothing is written for an empty set.
    static func merge(_ candidatePaths: [String]?, into localURL: URL) -> GitLFSPendingHydration {
        lock.lock(); defer { lock.unlock() }
        let existing = loadLocked(localURL)
        let merged: GitLFSPendingHydration
        if candidatePaths == nil || (existing != nil && existing?.paths == nil) {
            merged = GitLFSPendingHydration(paths: nil)
        } else {
            let union = Set(candidatePaths ?? []).union(existing?.paths ?? [])
            merged = GitLFSPendingHydration(paths: union.sorted())
        }
        if merged.paths?.isEmpty != true, let data = try? JSONEncoder().encode(merged) {
            try? data.write(to: markerURL(localURL), options: .atomic)
        }
        return merged
    }

    /// Removes the record once `completed` has been hydrated, keeping any
    /// paths that were added meanwhile.
    static func clear(_ completed: GitLFSPendingHydration, in localURL: URL) {
        lock.lock(); defer { lock.unlock() }
        guard let current = loadLocked(localURL) else { return }
        let remaining: [String]?
        if completed.paths == nil {
            remaining = []
        } else if let currentPaths = current.paths {
            remaining = Array(Set(currentPaths).subtracting(completed.paths ?? [])).sorted()
        } else {
            remaining = nil
        }
        if remaining?.isEmpty == true {
            try? FileManager.default.removeItem(at: markerURL(localURL))
        } else if let data = try? JSONEncoder().encode(GitLFSPendingHydration(paths: remaining)) {
            try? data.write(to: markerURL(localURL), options: .atomic)
        }
    }

    private static func loadLocked(_ localURL: URL) -> GitLFSPendingHydration? {
        guard let data = try? Data(contentsOf: markerURL(localURL)) else { return nil }
        return try? JSONDecoder().decode(GitLFSPendingHydration.self, from: data)
    }
}

// MARK: - Git LFS Service

struct GitLFSHydrateResult: Equatable, Sendable {
    let pointerCount: Int
    let downloadedCount: Int
    let checkedOutCount: Int

    static let empty = GitLFSHydrateResult(pointerCount: 0, downloadedCount: 0, checkedOutCount: 0)
}

final class GitLFSService: @unchecked Sendable {
    private struct DiscoveredPointer: Sendable {
        let path: String
        let fileURL: URL
        let pointer: GitLFSPointer
        /// Exact bytes observed during discovery. Hydration may suspend for
        /// network work, so parsed OID/size alone are not sufficient to prove
        /// the destination is still the pointer we are allowed to replace.
        let discoveredData: Data
    }

    private struct BatchObject: Codable {
        let oid: String
        let size: Int64
    }

    private struct BatchRequest: Encodable {
        let operation: String
        let transfers: [String]
        let ref: LockRef?
        let objects: [BatchObject]
    }

    private struct BatchResponse: Decodable {
        let transfer: String?
        let objects: [BatchObjectResponse]
    }

    private struct BatchObjectResponse: Decodable {
        struct ObjectError: Decodable {
            let code: Int?
            let message: String?
        }

        let oid: String
        let size: Int64?
        let authenticated: Bool?
        let actions: [String: BatchAction]?
        let error: ObjectError?
    }

    private struct BatchAction: Decodable {
        let href: String
        let header: [String: String]?
        let expiresAt: String?

        enum CodingKeys: String, CodingKey {
            case href
            case header
            case expiresAt = "expires_at"
        }
    }

    private struct LockRef: Codable {
        let name: String
    }

    private struct CreateLockRequest: Encodable {
        let path: String
        let ref: LockRef?
    }

    private struct LockResponse: Decodable {
        let lock: GitLFSLock
    }

    private struct ListLocksResponse: Decodable {
        let locks: [GitLFSLock]
        let nextCursor: String?

        enum CodingKeys: String, CodingKey {
            case locks
            case nextCursor = "next_cursor"
        }
    }

    private struct UnlockLockRequest: Encodable {
        let force: Bool
        let ref: LockRef?
    }

    private struct VerifyLocksRequest: Encodable {
        let ref: LockRef?
        let cursor: String?
        let limit: Int?
    }

    private struct VerifyLocksResponse: Decodable {
        let ours: [GitLFSLock]
        let theirs: [GitLFSLock]
        let nextCursor: String?

        enum CodingKeys: String, CodingKey {
            case ours
            case theirs
            case nextCursor = "next_cursor"
        }
    }

    let localURL: URL
    let credentials: GitRemoteCredentials
    private let transport: GitLFSHTTPTransport
    private let sshAuthenticator: GitLFSSSHAuthenticator?
    private let fileManager: FileManager
    private let endpointApprovals: GitLFSEndpointApprovalStore
    private let now: @Sendable () -> Date
    private let beforeReplacement: (@Sendable (String) -> Void)?
    private var accessCache: [GitLFSOperation: GitLFSAccess] = [:]

    init(
        localURL: URL,
        credentials: GitRemoteCredentials,
        transport: GitLFSHTTPTransport = URLSession.shared,
        sshAuthenticator: GitLFSSSHAuthenticator? = GitLFSCitadelSSHAuthenticator(),
        fileManager: FileManager = .default,
        endpointApprovals: GitLFSEndpointApprovalStore = .shared,
        now: @escaping @Sendable () -> Date = Date.init,
        beforeReplacement: (@Sendable (String) -> Void)? = nil
    ) {
        self.endpointApprovals = endpointApprovals
        self.localURL = localURL
        self.credentials = credentials
        self.transport = transport
        self.sshAuthenticator = sshAuthenticator
        self.fileManager = fileManager
        self.now = now
        self.beforeReplacement = beforeReplacement
    }

    /// `onProgress` gets this run's download progress, besides whoever
    /// observes the repository in `GitTransferProgressCenter`.
    func hydrateWorktree(
        candidatePaths: [String]? = nil,
        onProgress: (@Sendable (GitTransferEvent) -> Void)? = nil
    ) async throws -> GitLFSHydrateResult {
        let discovered = try discoverPointerFiles(candidatePaths: candidatePaths)
        guard !discovered.isEmpty else { return .empty }

        let uniquePointers = Array(Set(discovered.map(\.pointer))).sorted { $0.oid < $1.oid }
        let missingPointers = uniquePointers.filter { !fileManager.fileExists(atPath: cachedObjectURL(for: $0).path) }
        if !missingPointers.isEmpty {
            try await downloadObjects(missingPointers, onProgress: onProgress)
        }

        PullBreadcrumbs.advance("LFS checkout", repositoryPath: localURL.path)
        var checkedOut = 0
        for item in discovered {
            let objectURL = cachedObjectURL(for: item.pointer)
            guard fileManager.fileExists(atPath: objectURL.path) else {
                throw LocalGitError.lfsFailed(String(localized: "Missing downloaded LFS object \(item.pointer.oid) for \(item.path)."))
            }

            // Stage the verified object beside the destination first. The
            // coordinated byte-for-byte check then occurs immediately before
            // one atomic replacement, avoiding both stale-pointer overwrites
            // and the old remove-then-copy partial replacement hazard.
            beforeReplacement?(item.path)
            try replaceDiscoveredPointer(item, withObjectAt: objectURL)
            checkedOut += 1
        }

        return GitLFSHydrateResult(
            pointerCount: discovered.count,
            downloadedCount: missingPointers.count,
            checkedOutCount: checkedOut
        )
    }

    @discardableResult
    func uploadObjects(_ pointers: [GitLFSPointer]) async throws -> Int {
        let uniquePointers = Array(Set(pointers)).sorted { $0.oid < $1.oid }
        guard !uniquePointers.isEmpty else { return 0 }

        var uploaded = 0

        for pointerBatch in batches(of: uniquePointers) {
            let response = try await batch(operation: .upload, pointers: pointerBatch)

            for pointer in pointerBatch {
                guard let object = response.objects.first(where: { $0.oid == pointer.oid }) else {
                    throw LocalGitError.lfsFailed(String(localized: "Git LFS upload response omitted object \(pointer.oid)."))
                }
                if let error = object.error {
                    throw LocalGitError.lfsFailed(error.message ?? String(localized: "Git LFS upload rejected object \(pointer.oid)."))
                }

                guard let upload = object.actions?["upload"] else {
                    // No upload action means the server already has the object.
                    continue
                }

                let objectURL = cachedObjectURL(for: pointer)
                guard fileManager.fileExists(atPath: objectURL.path) else {
                    throw LocalGitError.lfsFailed(String(localized: "Missing local LFS object \(pointer.oid)."))
                }

                let data = try Data(contentsOf: objectURL)
                var uploadRequest = try request(urlString: upload.href, method: "PUT")
                for (key, value) in upload.header ?? [:] {
                    uploadRequest.setValue(value, forHTTPHeaderField: key)
                }
                let (_, uploadResponse) = try await transport.response(for: uploadRequest, body: data)
                try validateHTTP(uploadResponse, context: "Upload LFS object \(pointer.oid)")
                uploaded += 1

                if let verify = object.actions?["verify"] {
                    var verifyRequest = try request(urlString: verify.href, method: "POST")
                    verifyRequest.setValue("application/vnd.git-lfs+json", forHTTPHeaderField: "Content-Type")
                    verifyRequest.setValue("application/vnd.git-lfs+json", forHTTPHeaderField: "Accept")
                    for (key, value) in verify.header ?? [:] {
                        verifyRequest.setValue(value, forHTTPHeaderField: key)
                    }
                    let verifyBody = try JSONEncoder().encode(BatchObject(oid: pointer.oid, size: pointer.size))
                    let (_, verifyResponse) = try await transport.response(for: verifyRequest, body: verifyBody)
                    try validateHTTP(verifyResponse, context: "Verify LFS object \(pointer.oid)")
                }
            }
        }

        return uploaded
    }

    func createLock(path: String, refName: String? = nil) async throws -> GitLFSLock? {
        let body = try JSONEncoder().encode(
            CreateLockRequest(path: path, ref: refName.map { LockRef(name: $0) })
        )
        let response: LockResponse? = try await lockingRequest(
            method: "POST",
            pathComponents: ["locks"],
            body: body,
            context: "Create Git LFS lock"
        )
        return response?.lock
    }

    func listLocks(
        path: String? = nil,
        id: String? = nil,
        cursor: String? = nil,
        limit: Int? = nil,
        refspec: String? = nil
    ) async throws -> GitLFSListLocksResult {
        var queryItems: [URLQueryItem] = []
        if let path { queryItems.append(URLQueryItem(name: "path", value: path)) }
        if let id { queryItems.append(URLQueryItem(name: "id", value: id)) }
        if let cursor { queryItems.append(URLQueryItem(name: "cursor", value: cursor)) }
        if let limit { queryItems.append(URLQueryItem(name: "limit", value: String(limit))) }
        if let refspec { queryItems.append(URLQueryItem(name: "refspec", value: refspec)) }

        let response: ListLocksResponse? = try await lockingRequest(
            method: "GET",
            pathComponents: ["locks"],
            queryItems: queryItems,
            body: nil,
            context: "List Git LFS locks",
            accessOperation: .download
        )
        guard let response else { return .unsupported }
        return GitLFSListLocksResult(locks: response.locks, nextCursor: response.nextCursor, lockingSupported: true)
    }

    func unlockLock(id: String, force: Bool = false, refName: String? = nil) async throws -> GitLFSLock? {
        let body = try JSONEncoder().encode(
            UnlockLockRequest(force: force, ref: refName.map { LockRef(name: $0) })
        )
        let response: LockResponse? = try await lockingRequest(
            method: "POST",
            pathComponents: ["locks", id, "unlock"],
            body: body,
            context: "Unlock Git LFS lock"
        )
        return response?.lock
    }

    /// Unlocks normally. When the server refuses, `heldBySomeoneElse` says the
    /// refusal is about ownership, so the user may choose to force it; any
    /// other failure is thrown.
    func releaseLock(id: String) async throws -> GitLFSLockRelease {
        do {
            _ = try await unlockLock(id: id)
            return .released
        } catch let refusal where !refusal.isCancellation {
            var cursor: String?
            repeat {
                guard let page = try? await verifyLocks(cursor: cursor), page.lockingSupported else { throw refusal }
                if page.theirs.contains(where: { $0.id == id }) { return .heldBySomeoneElse }
                cursor = page.nextCursor
            } while cursor?.isEmpty == false
            throw refusal
        }
    }

    func verifyLocks(refName: String? = nil, cursor: String? = nil, limit: Int? = nil) async throws -> GitLFSLockVerificationResult {
        let body = try JSONEncoder().encode(
            VerifyLocksRequest(ref: refName.map { LockRef(name: $0) }, cursor: cursor, limit: limit)
        )
        let response: VerifyLocksResponse? = try await lockingRequest(
            method: "POST",
            pathComponents: ["locks", "verify"],
            body: body,
            context: "Verify Git LFS locks"
        )
        guard let response else { return .unsupported }
        return GitLFSLockVerificationResult(
            ours: response.ours,
            theirs: response.theirs,
            nextCursor: response.nextCursor,
            lockingSupported: true
        )
    }

    func verifyPushAllowed(changedPaths: [String], refName: String? = nil) async throws {
        let attributes = GitLFSAttributes.load(from: localURL)
        let lockableChangedPaths = Set(
            changedPaths
                .map { $0.replacingOccurrences(of: "\\", with: "/") }
                .filter { attributes.isLockable(path: $0) }
        )
        guard !lockableChangedPaths.isEmpty else { return }

        var cursor: String?
        repeat {
            let verification = try await verifyLocks(refName: refName, cursor: cursor)
            guard verification.lockingSupported else { return }

            let blockingLocks = verification.theirs.filter { lockableChangedPaths.contains($0.path) }
            guard blockingLocks.isEmpty else {
                let detail = blockingLocks
                    .map { lock in
                        if let owner = lock.owner?.name, !owner.isEmpty {
                            return "\(lock.path) (locked by \(owner))"
                        }
                        return lock.path
                    }
                    .joined(separator: ", ")
                throw LocalGitError.lfsFailed(String(localized: "Cannot push because these files are locked by another user: \(detail)."))
            }
            cursor = verification.nextCursor
        } while cursor != nil
    }

    private func discoverPointerFiles(candidatePaths: [String]? = nil) throws -> [DiscoveredPointer] {
        if let candidatePaths {
            var result: [DiscoveredPointer] = []
            let normalizedPaths = Set(candidatePaths.map { $0.replacingOccurrences(of: "\\", with: "/") })
            for path in normalizedPaths.sorted() {
                guard !path.isEmpty, path != ".git", !path.hasPrefix(".git/") else { continue }
                let fileURL = localURL.appendingPathComponent(path)
                if let pointer = try pointerFileCandidate(path: path, fileURL: fileURL) {
                    result.append(pointer)
                }
            }
            return result
        }

        guard let enumerator = fileManager.enumerator(
            at: localURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) else { return [] }

        var result: [DiscoveredPointer] = []
        for case let fileURL as URL in enumerator {
            let relative = relativePath(for: fileURL)
            if relative == ".git" || relative.hasPrefix(".git/") {
                enumerator.skipDescendants()
                continue
            }

            if let pointer = try pointerFileCandidate(path: relative, fileURL: fileURL) {
                result.append(pointer)
            }
        }

        return result
    }

    private func pointerFileCandidate(path: String, fileURL: URL) throws -> DiscoveredPointer? {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: fileURL.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else { return nil }

        let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true,
              let size = values.fileSize,
              size <= 2048 else { return nil }

        let data = try Data(contentsOf: fileURL)
        guard let pointer = GitLFSPointer(data: data) else { return nil }
        return DiscoveredPointer(path: path, fileURL: fileURL, pointer: pointer, discoveredData: data)
    }

    private func replaceDiscoveredPointer(_ item: DiscoveredPointer, withObjectAt objectURL: URL) throws {
        do {
            try CoordinatedFileMutation.replace(
                itemAt: item.fileURL,
                expected: .bytes(item.discoveredData),
                withItemAt: objectURL,
                temporaryPrefix: ".syncmd-lfs-"
            )
        } catch is CoordinatedFileMutationError {
            throw LocalGitError.lfsHydrationBlockedByLocalChanges(item.path)
        }
    }

    /// Downloads every missing object, smallest first so an interrupted run
    /// still finishes as many files as it can. Each object streams to
    /// `.git/lfs/incomplete/<oid>` and resumes from there with an HTTP Range
    /// request, so a background run that runs out of time keeps its bytes
    /// for the next run instead of starting over (issue #353).
    private func downloadObjects(
        _ pointers: [GitLFSPointer],
        onProgress: (@Sendable (GitTransferEvent) -> Void)?
    ) async throws {
        PullBreadcrumbs.advance("LFS download", repositoryPath: localURL.path)
        let ordered = pointers.sorted { ($0.size, $0.oid) < ($1.size, $1.oid) }
        let progress = GitLFSDownloadProgress(
            path: localURL.path,
            totalObjects: ordered.count,
            totalBytes: ordered.reduce(0) { $0 + $1.size },
            observer: onProgress
        )
        progress.report()

        for pointerBatch in batches(of: ordered) {
            try Task.checkCancellation()
            let response = try await batch(operation: .download, pointers: pointerBatch)

            for pointer in pointerBatch {
                try Task.checkCancellation()
                let action = try downloadAction(for: pointer, in: response)
                do {
                    try await downloadObject(pointer, action: action, progress: progress)
                } catch let error as GitLFSDownloadHTTPError where error.isExpiredOrUnauthorized {
                    // Download links are signed and expire. A long download can
                    // outlive the links handed out with its batch, so ask once
                    // more for this object alone.
                    let refreshed = try await batch(operation: .download, pointers: [pointer])
                    try await downloadObject(pointer, action: try downloadAction(for: pointer, in: refreshed), progress: progress)
                }
                progress.finishObject(pointer)
            }
        }
        GitTransferProgressCenter.shared.report(path: localURL.path, .lfsDownloadFinished)
    }

    private func downloadAction(for pointer: GitLFSPointer, in response: BatchResponse) throws -> BatchAction {
        guard let object = response.objects.first(where: { $0.oid == pointer.oid }) else {
            throw LocalGitError.lfsFailed(String(localized: "Git LFS download response omitted object \(pointer.oid)."))
        }
        if let error = object.error {
            throw LocalGitError.lfsFailed(error.message ?? String(localized: "Git LFS download rejected object \(pointer.oid)."))
        }
        guard let download = object.actions?["download"] else {
            throw LocalGitError.lfsFailed(String(localized: "Git LFS server did not provide a download action for \(pointer.oid)."))
        }
        return download
    }

    private func downloadObject(
        _ pointer: GitLFSPointer,
        action: BatchAction,
        progress: GitLFSDownloadProgress
    ) async throws {
        let objectURL = cachedObjectURL(for: pointer)
        if fileManager.fileExists(atPath: objectURL.path) { return }

        let partialURL = incompleteObjectURL(oid: pointer.oid)
        try fileManager.createDirectory(at: partialURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fileManager.fileExists(atPath: partialURL.path) {
            guard fileManager.createFile(atPath: partialURL.path, contents: nil) else {
                throw LocalGitError.lfsFailed(String(localized: "Could not create a file for LFS object \(pointer.oid)."))
            }
        }
        var offset = (try? fileManager.attributesOfItem(atPath: partialURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        if offset > pointer.size {
            try FileHandle(forWritingTo: partialURL).truncate(atOffset: 0)
            offset = 0
        }

        if offset < pointer.size {
            var request = try request(urlString: action.href, method: "GET")
            for (key, value) in action.header ?? [:] {
                request.setValue(value, forHTTPHeaderField: key)
            }
            if offset > 0 {
                request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
            }

            let writer = try GitLFSPartialObjectWriter(fileURL: partialURL, expectedSize: pointer.size)
            defer { writer.close() }
            let requestedOffset = offset
            let oid = pointer.oid
            try await transport.streamResponse(
                for: request,
                onResponse: { response in
                    let status = response.statusCode
                    if status == 206, Self.contentRangeStart(response) == requestedOffset {
                        try writer.start(at: requestedOffset)
                    } else if (200..<300).contains(status), status != 206 {
                        // The server sent the whole object (no Range support).
                        try writer.start(at: 0)
                    } else if status == 206 {
                        // A range we did not ask for: start over next time.
                        try writer.start(at: 0)
                        throw LocalGitError.lfsFailed(String(localized: "Git LFS server returned an unexpected byte range for \(oid)."))
                    } else {
                        throw GitLFSDownloadHTTPError(statusCode: status, oid: oid)
                    }
                },
                onChunk: { chunk in
                    let written = try writer.append(chunk)
                    progress.update(pointer, bytesOnDisk: written)
                }
            )
            writer.close()
        }

        PullBreadcrumbs.advance("LFS checksum", repositoryPath: localURL.path)
        let verified = try GitLFSPointer.sha256HexAndSize(forFileAt: partialURL)
        guard verified.size == pointer.size, verified.oid == pointer.oid else {
            try? fileManager.removeItem(at: partialURL)
            throw LocalGitError.lfsFailed(String(localized: "Downloaded LFS object \(pointer.oid) failed SHA-256/size verification."))
        }
        try fileManager.createDirectory(at: objectURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: objectURL.path) {
            try? fileManager.removeItem(at: partialURL)
        } else {
            try fileManager.moveItem(at: partialURL, to: objectURL)
        }
    }

    /// First byte offset of a `Content-Range: bytes <start>-<end>/<size>` header.
    private static func contentRangeStart(_ response: HTTPURLResponse) -> Int64? {
        guard let value = response.value(forHTTPHeaderField: "Content-Range")?
            .trimmingCharacters(in: .whitespaces),
            value.lowercased().hasPrefix("bytes ") else { return nil }
        let range = value.dropFirst("bytes ".count)
        guard let dash = range.firstIndex(of: "-") else { return nil }
        return Int64(range[range.startIndex..<dash].trimmingCharacters(in: .whitespaces))
    }

    private func batches(of pointers: [GitLFSPointer], size: Int = 100) -> [[GitLFSPointer]] {
        guard pointers.count > size else { return [pointers] }
        return stride(from: 0, to: pointers.count, by: size).map { start in
            Array(pointers[start..<min(start + size, pointers.count)])
        }
    }

    private func batch(operation: GitLFSOperation, pointers: [GitLFSPointer]) async throws -> BatchResponse {
        do {
            return try await performBatch(operation: operation, pointers: pointers, forceRefreshAccess: false)
        } catch let error as GitLFSAuthenticationHTTPError where error.isAuthFailure {
            do {
                return try await performBatch(operation: operation, pointers: pointers, forceRefreshAccess: true)
            } catch let retryError as GitLFSAuthenticationHTTPError {
                throw LocalGitError.lfsFailed(retryError.message)
            }
        } catch let error as GitLFSAuthenticationHTTPError {
            throw LocalGitError.lfsFailed(error.message)
        }
    }

    private func performBatch(operation: GitLFSOperation, pointers: [GitLFSPointer], forceRefreshAccess: Bool) async throws -> BatchResponse {
        let access = try await lfsAccess(for: operation, forceRefresh: forceRefreshAccess)
        var request = URLRequest(url: appendBatchPath(to: access.href))
        request.httpMethod = "POST"
        request.setValue("application/vnd.git-lfs+json", forHTTPHeaderField: "Accept")
        request.setValue("application/vnd.git-lfs+json", forHTTPHeaderField: "Content-Type")
        for (key, value) in access.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let body = try JSONEncoder().encode(
            BatchRequest(
                operation: operation.rawValue,
                transfers: ["basic"],
                ref: currentHEADRefName().map { LockRef(name: $0) },
                objects: pointers.map { BatchObject(oid: $0.oid, size: $0.size) }
            )
        )

        let (data, response) = try await transport.response(for: request, body: body)
        guard (200..<300).contains(response.statusCode) else {
            throw GitLFSAuthenticationHTTPError(
                statusCode: response.statusCode,
                context: "Git LFS \(operation.rawValue) batch",
                responseMessage: batchErrorMessage(from: data)
            )
        }
        return try JSONDecoder().decode(BatchResponse.self, from: data)
    }

    private func lockingRequest<Response: Decodable>(
        method: String,
        pathComponents: [String],
        queryItems: [URLQueryItem] = [],
        body: Data?,
        context: String,
        accessOperation: GitLFSOperation = .upload
    ) async throws -> Response? {
        do {
            return try await performLockingRequest(
                method: method,
                pathComponents: pathComponents,
                queryItems: queryItems,
                body: body,
                context: context,
                accessOperation: accessOperation,
                forceRefreshAccess: false
            )
        } catch let error as GitLFSAuthenticationHTTPError where error.isAuthFailure {
            do {
                return try await performLockingRequest(
                    method: method,
                    pathComponents: pathComponents,
                    queryItems: queryItems,
                    body: body,
                    context: context,
                    accessOperation: accessOperation,
                    forceRefreshAccess: true
                )
            } catch let retryError as GitLFSAuthenticationHTTPError {
                throw LocalGitError.lfsFailed(retryError.message)
            }
        } catch let error as GitLFSAuthenticationHTTPError {
            throw LocalGitError.lfsFailed(error.message)
        }
    }

    private func performLockingRequest<Response: Decodable>(
        method: String,
        pathComponents: [String],
        queryItems: [URLQueryItem],
        body: Data?,
        context: String,
        accessOperation: GitLFSOperation,
        forceRefreshAccess: Bool
    ) async throws -> Response? {
        let access = try await lfsAccess(for: accessOperation, forceRefresh: forceRefreshAccess)
        var request = URLRequest(url: appendLFSPath(pathComponents, queryItems: queryItems, to: access.href))
        request.httpMethod = method
        request.setValue("application/vnd.git-lfs+json", forHTTPHeaderField: "Accept")
        if body != nil {
            request.setValue("application/vnd.git-lfs+json", forHTTPHeaderField: "Content-Type")
        }
        for (key, value) in access.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (data, response) = try await transport.response(for: request, body: body)
        if response.statusCode == 404 || response.statusCode == 501 {
            return nil
        }
        guard (200..<300).contains(response.statusCode) else {
            throw GitLFSAuthenticationHTTPError(statusCode: response.statusCode, context: context)
        }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    private func lfsAccess(for operation: GitLFSOperation, forceRefresh: Bool) async throws -> GitLFSAccess {
        if !forceRefresh,
           let cached = accessCache[operation],
           !cached.isExpired(now: now()) {
            return cached
        }

        let access = try await resolveLFSAccess(for: operation)
        accessCache[operation] = access
        return access
    }

    private func resolveLFSAccess(for operation: GitLFSOperation) async throws -> GitLFSAccess {
        if let configured = configuredLFSURL() {
            return try accessForConfiguredLFSURL(configured)
        }

        if let remote = originRemoteURL(), let parsed = GitRemoteURL.parse(remote) {
            if parsed.isSSH {
                guard credentials.method == .sshKey else {
                    throw LocalGitError.lfsFailed(String(localized: "Git LFS SSH authentication requires SSH key credentials."))
                }
                guard let sshAuthenticator else {
                    throw LocalGitError.lfsFailed(String(localized: "Git LFS SSH authentication is unavailable in this build."))
                }
                let request = try GitLFSSSHAuthRequest(remote: parsed, credentials: credentials, operation: operation)
                do {
                    return try await sshAuthenticator.authenticate(request: request, credentials: credentials)
                } catch let trustError as GitLFSSSHHostKeyTrustError {
                    // Wrap host-key trust failures exactly like the git
                    // transport does so the shared trust dialog handles LFS
                    // connections too, instead of stranding the raw
                    // man-in-the-middle text in a generic error alert.
                    throw LocalGitError.sshHostKeyTrustRequired(trustError)
                }
            }

            if let baseURL = lfsBaseURL(fromRemoteURL: remote) {
                return GitLFSAccess(href: baseURL, headers: basicAuthHeaders())
            }
        }

        throw LocalGitError.lfsFailed(String(localized: "Could not determine the Git LFS endpoint for this repository."))
    }

    private func configuredLFSURL() -> URL? {
        Self.configuredLFSURL(localURL: localURL)
    }

    private static func configuredLFSURL(localURL: URL) -> URL? {
        for url in [
            localURL.appendingPathComponent(".lfsconfig"),
            localURL.appendingPathComponent(".git/config")
        ] {
            if let value = Self.gitConfigValue(fileURL: url, section: "lfs", key: "url"),
               let parsed = URL(string: value) {
                return parsed
            }
        }
        return nil
    }

    private func accessForConfiguredLFSURL(_ url: URL) throws -> GitLFSAccess {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw LocalGitError.lfsFailed(String(localized: "Configured Git LFS URL must be HTTP(S) for this build: \(url.absoluteString)"))
        }
        let base = lfsBaseURL(from: url)
        if Self.isSameOriginAsRemote(base, localURL: localURL) {
            return GitLFSAccess(href: base, headers: basicAuthHeaders())
        }
        // A repository-supplied endpoint is untrusted: never attach the saved
        // credentials, and make no request until the user approves it.
        guard endpointApprovals.isApproved(base, repository: localURL) else {
            throw LocalGitError.lfsEndpointApprovalRequired(Self.endpointKey(base))
        }
        // Only credentials the user entered for this exact endpoint are sent.
        var headers: [String: String] = [:]
        if let entered = endpointApprovals.credentials(for: base, repository: localURL) {
            let token = Data("\(entered.username):\(entered.password)".utf8).base64EncodedString()
            headers["Authorization"] = "Basic \(token)"
        }
        return GitLFSAccess(href: base, headers: headers)
    }

    /// The repository-configured LFS endpoint when it is not the origin's own
    /// HTTPS server (so it needs the user's approval), else nil.
    static func endpointNeedingApproval(localURL: URL) -> URL? {
        guard let configured = configuredLFSURL(localURL: localURL),
              let scheme = configured.scheme?.lowercased(), scheme == "http" || scheme == "https",
              !isSameOriginAsRemote(configured, localURL: localURL) else { return nil }
        return configured
    }

    private static func isSameOriginAsRemote(_ url: URL, localURL: URL) -> Bool {
        // scp-style and ssh remotes don't parse as URLs with an https scheme, so
        // an https LFS endpoint on an SSH origin always needs approval.
        guard let remote = gitConfigValue(fileURL: localURL.appendingPathComponent(".git/config"), section: "remote \"origin\"", key: "url"),
              let remoteURL = URL(string: remote.trimmingCharacters(in: .whitespacesAndNewlines)),
              remoteURL.scheme?.lowercased() == "https" else { return false }
        return url.scheme?.lowercased() == "https" && endpointKey(url) == endpointKey(remoteURL)
    }

    /// `scheme://host:port` with the scheme's default port made explicit.
    static func endpointKey(_ url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host?.lowercased() ?? ""
        let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : 0)
        return "\(scheme)://\(host):\(port)"
    }

    private func originRemoteURL() -> String? {
        Self.gitConfigValue(fileURL: localURL.appendingPathComponent(".git/config"), section: "remote \"origin\"", key: "url")
    }

    private func lfsBaseURL(fromRemoteURL remote: String) -> URL? {
        let trimmed = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            return lfsBaseURL(from: githubHTTPSRemoteURLWithGitSuffixIfNeeded(url))
        }

        return nil
    }

    private func githubHTTPSRemoteURLWithGitSuffixIfNeeded(_ url: URL) -> URL {
        guard url.host?.lowercased() == "github.com" else { return url }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }

        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        guard !path.isEmpty, !path.hasSuffix(".git") else { return url }

        components.percentEncodedPath = path + ".git"
        return components.url ?? url
    }

    private func lfsBaseURL(from url: URL) -> URL {
        var absolute = url.absoluteString
        while absolute.hasSuffix("/") { absolute.removeLast() }
        if absolute.hasSuffix("/objects/batch") {
            absolute = String(absolute.dropLast("/objects/batch".count))
        }
        if absolute.hasSuffix("/info/lfs") {
            return URL(string: absolute)!
        }
        return URL(string: absolute + "/info/lfs")!
    }

    private func appendBatchPath(to url: URL) -> URL {
        var absolute = url.absoluteString
        while absolute.hasSuffix("/") { absolute.removeLast() }
        if absolute.hasSuffix("/objects/batch") {
            return URL(string: absolute)!
        }
        if absolute.hasSuffix("/info/lfs") {
            return URL(string: absolute + "/objects/batch")!
        }
        return URL(string: absolute + "/info/lfs/objects/batch")!
    }

    private func appendLFSPath(_ pathComponents: [String], queryItems: [URLQueryItem], to url: URL) -> URL {
        var absolute = url.absoluteString
        while absolute.hasSuffix("/") { absolute.removeLast() }
        if absolute.hasSuffix("/objects/batch") {
            absolute = String(absolute.dropLast("/objects/batch".count))
        }
        if !absolute.hasSuffix("/info/lfs") {
            absolute += "/info/lfs"
        }

        for component in pathComponents {
            absolute += "/" + component.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!
        }

        var components = URLComponents(string: absolute)!
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        return components.url!
    }

    private func currentHEADRefName() -> String? {
        let headURL = localURL.appendingPathComponent(".git/HEAD")
        guard let text = try? String(contentsOf: headURL, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("ref: ") else { return nil }
        return String(trimmed.dropFirst("ref: ".count))
    }

    private func batchErrorMessage(from data: Data) -> String? {
        struct ErrorResponse: Decodable {
            let message: String?
            let documentationURL: String?
            let requestID: String?

            enum CodingKeys: String, CodingKey {
                case message
                case documentationURL = "documentation_url"
                case requestID = "request_id"
            }
        }

        if let decoded = try? JSONDecoder().decode(ErrorResponse.self, from: data) {
            return [decoded.message, decoded.documentationURL, decoded.requestID.map { "Request ID: \($0)" }]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        }

        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let htmlTitle = htmlTitle(from: trimmed) {
            return String(localized: "Server returned an HTML error page: \(htmlTitle).")
        }
        if looksLikeHTML(trimmed) {
            return String(localized: "Server returned an HTML error page.")
        }

        return trimmed.count > 500 ? String(trimmed.prefix(500)) + "…" : trimmed
    }

    private func looksLikeHTML(_ text: String) -> Bool {
        let lowercased = text.lowercased()
        return lowercased.contains("<!doctype html") || lowercased.contains("<html")
    }

    private func htmlTitle(from text: String) -> String? {
        guard let range = text.range(of: "<title", options: [.caseInsensitive]) else { return nil }
        guard let start = text[range.upperBound...].firstIndex(of: ">") else { return nil }
        guard let end = text[start...].range(of: "</title>", options: [.caseInsensitive])?.lowerBound else { return nil }

        let title = text[text.index(after: start)..<end]
            .replacingOccurrences(of: "&middot;", with: "·")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title
    }

    private static func gitConfigValue(fileURL: URL, section targetSection: String, key targetKey: String) -> String? {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return nil }
        var currentSection: String?

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix(";") else { continue }

            if line.hasPrefix("["), line.hasSuffix("]") {
                currentSection = String(line.dropFirst().dropLast())
                continue
            }

            guard currentSection == targetSection,
                  let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespacesAndNewlines)
            guard key == targetKey else { continue }
            return line[line.index(after: equals)...].trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return nil
    }

    private func request(urlString: String, method: String) throws -> URLRequest {
        guard let url = URL(string: urlString) else {
            throw LocalGitError.lfsFailed(String(localized: "Invalid Git LFS URL: \(urlString)"))
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        return request
    }

    private func basicAuthHeaders() -> [String: String] {
        let username = credentials.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = credentials.password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !password.isEmpty else { return [:] }

        let authUsername = username.isEmpty ? "x-access-token" : username
        let token = Data("\(authUsername):\(password)".utf8).base64EncodedString()
        return ["Authorization": "Basic \(token)"]
    }

    private func validateHTTP(_ response: HTTPURLResponse, context: String) throws {
        guard (200..<300).contains(response.statusCode) else {
            throw LocalGitError.lfsFailed(String(localized: "\(context) failed with HTTP \(response.statusCode)."))
        }
    }

    private func cachedObjectURL(for pointer: GitLFSPointer) -> URL {
        cachedObjectURL(oid: pointer.oid)
    }

    private func cachedObjectURL(oid: String) -> URL {
        localURL
            .appendingPathComponent(".git/lfs/objects", isDirectory: true)
            .appendingPathComponent(String(oid.prefix(2)), isDirectory: true)
            .appendingPathComponent(String(oid.dropFirst(2).prefix(2)), isDirectory: true)
            .appendingPathComponent(oid)
    }

    /// Where a partly downloaded object waits to be resumed (git-lfs keeps its
    /// own partial downloads in the same folder).
    private func incompleteObjectURL(oid: String) -> URL {
        localURL
            .appendingPathComponent(".git/lfs/incomplete", isDirectory: true)
            .appendingPathComponent(oid)
    }

    private func relativePath(for fileURL: URL) -> String {
        let root = localURL.standardizedFileURL.path
        let path = fileURL.standardizedFileURL.path
        if path == root { return "" }
        return String(path.dropFirst(root.count + 1))
    }
}

// MARK: - Local libgit2 Integration

struct GitLFSCheckoutNormalization: Sendable {
    let path: String
    let fileURL: URL
    let pointerData: Data
    let pointer: GitLFSPointer
    let cachedObjectURL: URL
}

extension GitLFSService {
    /// Converts only cryptographically clean hydrated files affected by an
    /// upcoming safe checkout back to their exact old index pointer bytes.
    /// This lets libgit2's SAFE strategy update/delete them without treating
    /// intentional hydration as a user edit.
    static func normalizeHydratedFilesForSafeCheckout(
        repo: OpaquePointer?,
        repositoryURL: URL,
        paths: [String]
    ) throws -> [GitLFSCheckoutNormalization] {
        guard let repo else { return [] }
        var index: OpaquePointer?
        defer { if let index { git_index_free(index) } }
        try lfsGitCheck(git_repository_index(&index, repo), context: "Open index for LFS checkout normalization")
        guard let index else { return [] }

        var normalized: [GitLFSCheckoutNormalization] = []
        do {
            for path in Set(paths).sorted() {
                guard let pointerData = indexPointerData(repo: repo, index: index, path: path),
                      let pointer = GitLFSPointer(data: pointerData) else { continue }
                let fileURL = repositoryURL.appendingPathComponent(path)
                guard let actual = try? GitLFSPointer.sha256HexAndSize(forFileAt: fileURL),
                      actual.oid == pointer.oid,
                      actual.size == pointer.size else { continue }

                let objectURL: URL
                do {
                    objectURL = try ensureVerifiedCachedObject(
                        fileURL: fileURL,
                        pointer: pointer,
                        repositoryURL: repositoryURL
                    )
                    try CoordinatedFileMutation.replace(
                        itemAt: fileURL,
                        expected: .sha256(oid: pointer.oid, size: pointer.size),
                        with: pointerData,
                        temporaryPrefix: ".syncmd-lfs-normalize-"
                    )
                } catch is CoordinatedFileMutationError {
                    throw LocalGitError.lfsHydrationBlockedByLocalChanges(path)
                }
                normalized.append(.init(
                    path: path,
                    fileURL: fileURL,
                    pointerData: pointerData,
                    pointer: pointer,
                    cachedObjectURL: objectURL
                ))
            }
            return normalized
        } catch {
            rollbackHydratedFilesAfterFailedCheckout(normalized)
            throw error
        }
    }

    /// Best-effort compare-and-atomic rollback. A later writer always wins: the
    /// hydrated bytes are restored only while the destination remains exactly
    /// the old pointer installed by normalization.
    static func rollbackHydratedFilesAfterFailedCheckout(_ records: [GitLFSCheckoutNormalization]) {
        for record in records.reversed() {
            guard (try? GitLFSPointer.sha256HexAndSize(forFileAt: record.cachedObjectURL))
                    .map({ $0.oid == record.pointer.oid && $0.size == record.pointer.size }) == true else { continue }
            try? CoordinatedFileMutation.replace(
                itemAt: record.fileURL,
                expected: .bytes(record.pointerData),
                withItemAt: record.cachedObjectURL,
                temporaryPrefix: ".syncmd-lfs-rollback-"
            )
        }
    }

    static func autoTrackingCandidates(
        repositoryURL: URL,
        candidatePaths: [String]? = nil,
        autoTrackingPolicy: GitLFSAutoTrackingPolicy = .default
    ) throws -> [GitLFSAutoTrackingCandidate] {
        let attributes = GitLFSAttributes.load(from: repositoryURL)
        let paths = try candidatePaths ?? enumerateWorktreeFiles(in: repositoryURL)
        var candidates: [GitLFSAutoTrackingCandidate] = []

        for rawPath in paths {
            let path = rawPath.replacingOccurrences(of: "\\", with: "/")
            let fileURL = repositoryURL.appendingPathComponent(path)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else { continue }
            // A link's target isn't this file's content.
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: fileURL.path)) == nil else { continue }
            guard attributes.lfsTrackingDecision(path: path) == nil else { continue }
            guard let rule = try autoTrackingPolicy.rule(forPath: path, fileURL: fileURL) else { continue }

            let ext = URL(fileURLWithPath: path).pathExtension
            let reason: GitLFSAutoTrackingCandidate.Reason = !ext.isEmpty && autoTrackingPolicy.binaryExtensions.contains(ext.lowercased())
                ? .knownBinaryExtension(ext)
                : .largeBinary
            candidates.append(
                GitLFSAutoTrackingCandidate(
                    path: path,
                    sizeBytes: fileSize(at: fileURL),
                    patterns: rule.patterns,
                    reason: reason
                )
            )
        }

        return candidates.sorted { $0.path.localizedCaseInsensitiveCompare($1.path) == .orderedAscending }
    }

    static func cleanAndStageLFSFiles(
        repo: OpaquePointer?,
        index: OpaquePointer?,
        candidatePaths: [String]? = nil,
        autoTrackingPolicy: GitLFSAutoTrackingPolicy = .default
    ) throws {
        guard let repo,
              let index,
              let workdirPointer = git_repository_workdir(repo) else { return }

        let repositoryURL = URL(fileURLWithPath: String(cString: workdirPointer), isDirectory: true)
        let attributesURL = repositoryURL.appendingPathComponent(".gitattributes")
        let isAutoTrackingDisabled = autoTrackingPolicy.binaryExtensions.isEmpty
            && autoTrackingPolicy.largeFileThresholdBytes == .max
        if candidatePaths == nil,
           isAutoTrackingDisabled,
           !FileManager.default.fileExists(atPath: attributesURL.path) {
            return
        }

        var attributesText = (try? String(contentsOf: attributesURL, encoding: .utf8)) ?? ""
        var attributes = GitLFSAttributes(text: attributesText)
        let paths = try candidatePaths ?? enumerateWorktreeFiles(in: repositoryURL)
        var didModifyAttributes = false

        for rawPath in paths {
            let path = rawPath.replacingOccurrences(of: "\\", with: "/")
            let fileURL = repositoryURL.appendingPathComponent(path)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else { continue }

            let autoRule: GitLFSAutoTrackingPolicy.Rule?
            let shouldTrack: Bool
            if let existingDecision = attributes.lfsTrackingDecision(path: path) {
                shouldTrack = existingDecision
                autoRule = nil
            } else if let rule = try autoTrackingPolicy.rule(forPath: path, fileURL: fileURL) {
                shouldTrack = true
                autoRule = rule
            } else {
                shouldTrack = false
                autoRule = nil
            }
            guard shouldTrack else { continue }

            if let autoRule {
                let appended = try appendLFSAttributeRules(
                    autoRule.patterns,
                    attributesURL: attributesURL,
                    attributesText: &attributesText,
                    attributes: &attributes
                )
                didModifyAttributes = didModifyAttributes || appended
            }

            let pointer: GitLFSPointer
            if let existingPointer = try pointerFile(at: fileURL) {
                pointer = existingPointer
            } else {
                let info = try GitLFSPointer.sha256HexAndSize(forFileAt: fileURL)
                pointer = GitLFSPointer(oid: info.oid, size: info.size)
                try cacheObject(fileURL: fileURL, pointer: pointer, repositoryURL: repositoryURL)
            }

            try addPointer(pointer, path: path, to: index)
        }

        if didModifyAttributes {
            try stageGitattributes(in: index)
        }
    }

    static func pointersInIndex(
        repo: OpaquePointer?,
        index: OpaquePointer?,
        candidatePaths: [String]? = nil
    ) throws -> [GitLFSPointer] {
        guard let repo, let index else { return [] }
        var pointers: Set<GitLFSPointer> = []

        func collectPointer(from entry: UnsafePointer<git_index_entry>?) {
            guard let entry else { return }
            var oid = entry.pointee.id
            var blob: OpaquePointer?
            defer { if let blob { git_blob_free(blob) } }
            guard git_blob_lookup(&blob, repo, &oid) == 0,
                  let blob else { return }

            if let pointer = pointer(in: blob) {
                pointers.insert(pointer)
            }
        }

        if let candidatePaths {
            let normalizedPaths = Set(
                candidatePaths.map {
                    $0.replacingOccurrences(of: "\\", with: "/")
                        .precomposedStringWithCanonicalMapping
                }
            )
            var unresolvedPaths = normalizedPaths
            for path in candidatePaths.map({ $0.replacingOccurrences(of: "\\", with: "/") }) {
                let entry = path.withCString { git_index_get_bypath(index, $0, 0) }
                collectPointer(from: entry)
                if entry != nil {
                    unresolvedPaths.remove(path.precomposedStringWithCanonicalMapping)
                }
            }

            if !unresolvedPaths.isEmpty {
                let count = git_index_entrycount(index)
                for i in 0..<count {
                    guard let entry = git_index_get_byindex(index, i),
                          let entryPath = entry.pointee.path else { continue }
                    let normalizedEntryPath = String(cString: entryPath)
                        .replacingOccurrences(of: "\\", with: "/")
                        .precomposedStringWithCanonicalMapping
                    guard unresolvedPaths.contains(normalizedEntryPath) else { continue }
                    collectPointer(from: entry)
                }
            }
        } else {
            let count = git_index_entrycount(index)
            for i in 0..<count {
                collectPointer(from: git_index_get_byindex(index, i))
            }
        }

        return Array(pointers).sorted { $0.oid < $1.oid }
    }

    static func validateNoLargeNonLFSBlobs(
        repo: OpaquePointer?,
        index: OpaquePointer?,
        candidatePaths: [String]? = nil,
        autoTrackingPolicy: GitLFSAutoTrackingPolicy = .default
    ) throws {
        guard let repo, let index else { return }
        let candidateSet = candidatePaths.map {
            Set($0.map { $0.replacingOccurrences(of: "\\", with: "/").precomposedStringWithCanonicalMapping })
        }
        let attributes = git_repository_workdir(repo).map {
            GitLFSAttributes.load(from: URL(fileURLWithPath: String(cString: $0), isDirectory: true))
        }
        let count = git_index_entrycount(index)
        var offenders: [(path: String, size: Int64)] = []

        for i in 0..<count {
            guard let entry = git_index_get_byindex(index, i),
                  let entryPath = entry.pointee.path else { continue }
            let path = String(cString: entryPath)
                .replacingOccurrences(of: "\\", with: "/")
                .precomposedStringWithCanonicalMapping
            if let candidateSet, !candidateSet.contains(path) { continue }

            var oid = entry.pointee.id
            var blob: OpaquePointer?
            defer { if let blob { git_blob_free(blob) } }
            guard git_blob_lookup(&blob, repo, &oid) == 0,
                  let blob else { continue }

            let size = Int64(git_blob_rawsize(blob))
            guard size > autoTrackingPolicy.largeFileThresholdBytes else { continue }
            guard pointer(in: blob) == nil else { continue }
            // The user chose regular Git for this file (`-filter`).
            if size <= GitLFSTracking.regularGitLimitBytes, attributes?.lfsTrackingDecision(path: path) == false { continue }
            offenders.append((path: path, size: size))
        }

        guard offenders.isEmpty else {
            let detail = offenders
                .map { "\($0.path) (\(byteCountDescription($0.size)))" }
                .joined(separator: ", ")
            throw LocalGitError.lfsFailed(
                "Large files not tracked by Git LFS are staged as regular Git blobs: \(detail). Track them with Git LFS before pushing."
            )
        }
    }

    /// Records the pointer's own size for LFS entries that have none. A
    /// downloaded file then differs from it at a glance and goes to
    /// `isCleanHydratedLFSFile`; without a size libgit2 reads the whole file
    /// first. An entry whose file still is the pointer is read, as before.
    static func recordPointerSizes(repo: OpaquePointer?, index: OpaquePointer?) throws {
        guard let repo, let index else { return }
        var odb: OpaquePointer?
        defer { if let odb { git_odb_free(odb) } }
        try lfsGitCheck(git_repository_odb(&odb, repo), context: "Open object database")
        for position in 0..<git_index_entrycount(index) {
            guard let entry = git_index_get_byindex(index, position), entry.pointee.file_size == 0 else { continue }
            // Only the header: looking up a blob loads all of it into memory.
            var oid = entry.pointee.id
            var size = 0
            var type = GIT_OBJECT_ANY
            guard git_odb_read_header(&size, &type, odb, &oid) == 0, type == GIT_OBJECT_BLOB, size <= 2048,
                  let path = entry.pointee.path.map({ String(cString: $0) }),
                  let data = indexPointerData(repo: repo, index: index, path: path),
                  GitLFSPointer(data: data) != nil else { continue }
            var updated = entry.pointee
            updated.file_size = UInt32(data.count)
            // Same path and stage, so the entry is replaced in place.
            try lfsGitCheck(git_index_add(index, &updated), context: "Record LFS pointer size")
        }
    }

    static func isCleanHydratedLFSFile(repo: OpaquePointer?, path: String, statusFlags: UInt32) -> Bool {
        guard let repo, let workdirPointer = git_repository_workdir(repo) else { return false }
        var index: OpaquePointer?
        defer { if let index { git_index_free(index) } }
        guard git_repository_index(&index, repo) == 0, let index else { return false }

        return isCleanHydratedLFSFile(
            repo: repo,
            index: index,
            repositoryURL: URL(fileURLWithPath: String(cString: workdirPointer), isDirectory: true),
            path: path,
            statusFlags: statusFlags
        )
    }

    /// Returns false when `isCancelled` stopped the check; a caller that passes
    /// it must check for cancellation before using the result.
    static func isCleanHydratedLFSFile(
        repo: OpaquePointer?,
        index: OpaquePointer?,
        repositoryURL: URL?,
        path: String,
        statusFlags: UInt32,
        isCancelled: (() -> Bool)? = nil
    ) -> Bool {
        let indexMask = GIT_STATUS_INDEX_NEW.rawValue
            | GIT_STATUS_INDEX_MODIFIED.rawValue
            | GIT_STATUS_INDEX_DELETED.rawValue
            | GIT_STATUS_INDEX_RENAMED.rawValue
            | GIT_STATUS_INDEX_TYPECHANGE.rawValue
        let allowedWorktreeMask = GIT_STATUS_WT_MODIFIED.rawValue
        guard statusFlags & indexMask == 0,
              statusFlags & allowedWorktreeMask != 0,
              statusFlags & ~allowedWorktreeMask == 0,
              let repo,
              let index,
              let repositoryURL else {
            return false
        }

        guard let pointer = indexPointer(repo: repo, index: index, path: path) else { return false }
        let fileURL = repositoryURL.appendingPathComponent(path)

        // Hydrated LFS files intentionally differ from the pointer in the index.
        // A match is proven only by streaming the worktree bytes through SHA-256.
        // That proof is reused while the file system shows the file wasn't
        // touched since; size, date or a similar cached object never count.
        let readStarted = Date()
        let identity = GitLFSCleanStatusCacheStore.identity(of: fileURL)
        if let identity {
            guard identity.size == pointer.size else { return false }
            if GitLFSCleanStatusCacheStore.isKnownClean(
                repositoryURL: repositoryURL, path: path, pointer: pointer, identity: identity
            ) { return true }
        }
        guard let info = try? GitLFSPointer.sha256HexAndSize(forFileAt: fileURL, isCancelled: isCancelled) else {
            return false
        }
        let isClean = info.oid == pointer.oid && info.size == pointer.size
        if isClean, let identity {
            GitLFSCleanStatusCacheStore.markClean(
                repositoryURL: repositoryURL,
                path: path,
                pointer: pointer,
                fileURL: fileURL,
                identity: identity,
                readStarted: readStarted
            )
        }
        return isClean
    }

    private static func appendLFSAttributeRules(
        _ patterns: [String],
        attributesURL: URL,
        attributesText: inout String,
        attributes: inout GitLFSAttributes
    ) throws -> Bool {
        let newLines = patterns
            .filter { !attributes.hasExplicitLFSTrackingPattern($0) }
            .map { "\($0) \(GitLFSAutoTrackingPolicy.lfsAttributes)" }
        guard !newLines.isEmpty else { return false }

        let added = newLines.joined(separator: "\n") + "\n"
        if attributes.hasRegularGitChoice {
            // Git uses the last matching rule, so an extension rule after a
            // file's `-filter` would undo "Keep in regular Git". No existing
            // rule decides the new files, so going first works for them.
            attributesText = added + attributesText
        } else {
            if !attributesText.isEmpty, attributesText.utf8.last != 0x0A {
                attributesText.append("\n")
            }
            attributesText.append(added)
        }
        try attributesText.write(to: attributesURL, atomically: true, encoding: .utf8)
        attributes = GitLFSAttributes(text: attributesText)
        return true
    }

    private static func stageGitattributes(in index: OpaquePointer?) throws {
        _ = try ".gitattributes".withCString { path in
            try lfsGitCheck(
                git_index_add_bypath(index, path),
                context: "Stage .gitattributes for Git LFS auto-tracking"
            )
        }
    }

    private static func pointer(in blob: OpaquePointer?) -> GitLFSPointer? {
        guard let blob else { return nil }
        let size = Int(git_blob_rawsize(blob))
        guard size > 0, size <= 2048, let raw = git_blob_rawcontent(blob) else { return nil }
        return GitLFSPointer(data: Data(bytes: raw, count: size))
    }

    private static func byteCountDescription(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func fileSize(at fileURL: URL) -> Int64 {
        let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private static func enumerateWorktreeFiles(in repositoryURL: URL) throws -> [String] {
        guard let enumerator = FileManager.default.enumerator(
            at: repositoryURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsPackageDescendants]
        ) else { return [] }

        var paths: [String] = []
        for case let fileURL as URL in enumerator {
            let relative = relativePath(fileURL, root: repositoryURL)
            if relative == ".git" || relative.hasPrefix(".git/") {
                enumerator.skipDescendants()
                continue
            }
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true {
                paths.append(relative)
            }
        }
        return paths
    }

    private static func pointerFile(at fileURL: URL) throws -> GitLFSPointer? {
        let values = try fileURL.resourceValues(forKeys: [.fileSizeKey])
        guard let size = values.fileSize, size <= 2048 else { return nil }
        return GitLFSPointer(data: try Data(contentsOf: fileURL))
    }

    private static func cacheObject(fileURL: URL, pointer: GitLFSPointer, repositoryURL: URL) throws {
        _ = try ensureVerifiedCachedObject(fileURL: fileURL, pointer: pointer, repositoryURL: repositoryURL)
    }

    @discardableResult
    private static func ensureVerifiedCachedObject(
        fileURL: URL,
        pointer: GitLFSPointer,
        repositoryURL: URL
    ) throws -> URL {
        let fileManager = FileManager.default
        let objectURL = cachedObjectURL(oid: pointer.oid, repositoryURL: repositoryURL)
        if fileManager.fileExists(atPath: objectURL.path),
           let cached = try? GitLFSPointer.sha256HexAndSize(forFileAt: objectURL),
           cached.oid == pointer.oid,
           cached.size == pointer.size {
            return objectURL
        }

        try? fileManager.removeItem(at: objectURL)
        try fileManager.createDirectory(at: objectURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stagedURL = objectURL.deletingLastPathComponent()
            .appendingPathComponent(".syncmd-lfs-cache-\(UUID().uuidString).tmp")
        defer { try? fileManager.removeItem(at: stagedURL) }

        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(
            readingItemAt: fileURL,
            options: .withoutChanges,
            error: &coordinationError
        ) { coordinatedURL in
            do {
                try CoordinatedFileMutation.verify(
                    coordinatedURL,
                    matches: .sha256(oid: pointer.oid, size: pointer.size)
                )
                try fileManager.copyItem(at: coordinatedURL, to: stagedURL)
                try CoordinatedFileMutation.verify(
                    stagedURL,
                    matches: .sha256(oid: pointer.oid, size: pointer.size)
                )
            } catch {
                copyError = error
            }
        }
        if let copyError { throw copyError }
        if let coordinationError { throw coordinationError }
        try fileManager.moveItem(at: stagedURL, to: objectURL)
        return objectURL
    }

    private static func cachedObjectURL(oid: String, repositoryURL: URL) -> URL {
        repositoryURL
            .appendingPathComponent(".git/lfs/objects", isDirectory: true)
            .appendingPathComponent(String(oid.prefix(2)), isDirectory: true)
            .appendingPathComponent(String(oid.dropFirst(2).prefix(2)), isDirectory: true)
            .appendingPathComponent(oid)
    }

    private static func addPointer(_ pointer: GitLFSPointer, path: String, to index: OpaquePointer?) throws {
        var entry = git_index_entry()
        entry.mode = UInt32(GIT_FILEMODE_BLOB.rawValue)
        entry.file_size = UInt32(pointer.serializedString.utf8.count)

        let pointerData = Data(pointer.serializedString.utf8)
        try path.withCString { pathCString in
            entry.path = pathCString
            try pointerData.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                try lfsGitCheck(
                    git_index_add_from_buffer(index, &entry, baseAddress, pointerData.count),
                    context: "Stage Git LFS pointer for \(path)"
                )
            }
        }
    }

    private static func indexPointer(repo: OpaquePointer?, index: OpaquePointer?, path: String) -> GitLFSPointer? {
        guard let data = indexPointerData(repo: repo, index: index, path: path) else { return nil }
        return GitLFSPointer(data: data)
    }

    private static func indexPointerData(repo: OpaquePointer?, index: OpaquePointer?, path: String) -> Data? {
        guard let repo, let index else { return nil }
        guard let entry = path.withCString({ git_index_get_bypath(index, $0, 0) }) else { return nil }

        var oid = entry.pointee.id
        var blob: OpaquePointer?
        defer { if let blob { git_blob_free(blob) } }
        guard git_blob_lookup(&blob, repo, &oid) == 0,
              let blob else { return nil }

        let size = Int(git_blob_rawsize(blob))
        guard size > 0, size <= 2048, let raw = git_blob_rawcontent(blob) else { return nil }
        return Data(bytes: raw, count: size)
    }

    private static func relativePath(_ fileURL: URL, root: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let path = fileURL.standardizedFileURL.path
        if path == rootPath { return "" }
        return String(path.dropFirst(rootPath.count + 1))
    }
}


/// Per-repository approvals for Git LFS endpoints that differ from the
/// repository's own origin. Stored in app preferences, outside the working
/// copy, so a repository cannot approve its own endpoint. Approved endpoints
/// never receive the repository's saved credentials.
final class GitLFSEndpointApprovalStore: @unchecked Sendable {
    static let shared = GitLFSEndpointApprovalStore(defaults: .standard)

    private let defaults: UserDefaults
    private let lock = NSLock()
    private let storageKey = "gitLFSApprovedEndpoints"

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func isApproved(_ endpoint: URL, repository: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return load().contains(entry(endpoint, repository))
    }

    func approve(_ endpoint: URL, repository: URL, username: String = "", password: String = "") {
        lock.lock(); defer { lock.unlock() }
        var all = load()
        all.insert(entry(endpoint, repository))
        defaults.set(Array(all), forKey: storageKey)
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if user.isEmpty || password.isEmpty {
            KeychainService.delete(key: credentialKey(endpoint, repository))
        } else {
            KeychainService.save(key: credentialKey(endpoint, repository), value: "\(user)\n\(password)")
        }
    }

    func revoke(_ endpoint: URL, repository: URL) {
        lock.lock(); defer { lock.unlock() }
        var all = load()
        all.remove(entry(endpoint, repository))
        defaults.set(Array(all), forKey: storageKey)
        KeychainService.delete(key: credentialKey(endpoint, repository))
    }

    /// Credentials the user entered for this endpoint (never the repository's saved ones).
    func credentials(for endpoint: URL, repository: URL) -> (username: String, password: String)? {
        lock.lock(); defer { lock.unlock() }
        guard let stored = KeychainService.load(key: credentialKey(endpoint, repository)),
              let split = stored.firstIndex(of: "\n") else { return nil }
        return (String(stored[..<split]), String(stored[stored.index(after: split)...]))
    }

    private func credentialKey(_ endpoint: URL, _ repository: URL) -> String {
        "lfs-endpoint:" + entry(endpoint, repository)
    }

    private func load() -> Set<String> {
        Set(defaults.stringArray(forKey: storageKey) ?? [])
    }

    private func entry(_ endpoint: URL, _ repository: URL) -> String {
        "\(repository.standardizedFileURL.path)\n\(GitLFSService.endpointKey(endpoint))"
    }
}
