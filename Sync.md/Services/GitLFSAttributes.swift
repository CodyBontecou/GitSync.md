import Foundation

/// The working copy's `.gitattributes`, read and matched the way Git does
/// (attr.c, dir.c and wildmatch.c), so the app never stores an LFS pointer for
/// a file Git doesn't treat as LFS. Everything works on bytes, as in Git.
///
/// libgit2's `git_attr_get` isn't used because it doesn't understand quoted
/// patterns, which Git needs for paths with spaces or non-ASCII characters.
struct GitLFSAttributes: Sendable {
    /// The attributes an LFS rule sets, in the order Android writes them.
    static let trackingKeys = ["filter", "diff", "merge", "text"]

    private enum Value: Equatable {
        case on, off, unspecified, text(String)
    }

    private struct Setting {
        let key: String
        let value: Value
    }

    private struct Rule {
        let pattern: [UInt8]
        let settings: [Setting]
        /// Where the rule's line starts in its file.
        let offset: Int
        /// The pattern has a slash, so it matches the path from the folder
        /// holding the file. Without one it matches the name at any depth.
        let isAnchored: Bool
        /// A pattern ending in a slash matches folders only, never files.
        let isFolderOnly: Bool

        func value(_ key: String) -> Value? { settings.last { $0.key == key }?.value }
    }

    private struct File {
        var rules: [Rule] = []
        var macros: [String: [Setting]] = [:]
    }

    /// Rules in subfolders, read the first time a path below them is checked.
    private final class NestedFiles: @unchecked Sendable {
        private let root: URL
        private let lock = NSLock()
        private var rules: [String: [Rule]] = [:]

        init(root: URL) { self.root = root }

        func rules(in folder: String) -> [Rule] {
            lock.withLock {
                if let known = rules[folder] { return known }
                let url = root.appendingPathComponent(folder).appendingPathComponent(".gitattributes")
                let read = GitLFSAttributes.read(url).map { GitLFSAttributes.parse($0, allowsMacros: false).rules } ?? []
                rules[folder] = read
                return read
            }
        }
    }

    private let root: File
    /// `.git/info/attributes`, which wins over every other file.
    private let info: [Rule]
    private let nested: NestedFiles?
    private let macros: [String: [Setting]]
    /// Files the root file tracks only through a rule from an older app version
    /// that Git can't read. See `repairingLegacyRules(in:)`.
    let legacyPaths: Set<String>

    /// `text` stands in for the root `.gitattributes`. With a repository, its
    /// other attribute files count too.
    init(text: String, repositoryURL: URL? = nil) {
        self.init(data: Data(text.utf8), repositoryURL: repositoryURL)
    }

    init(data: Data, repositoryURL: URL? = nil) {
        let repaired = Self.repairingLegacyRules(in: data)
        legacyPaths = repaired.paths
        root = Self.parse(repaired.data, allowsMacros: true)
        let infoFile = repositoryURL
            .flatMap { Self.read($0.appendingPathComponent(".git/info/attributes")) }
            .map { Self.parse($0, allowsMacros: true) } ?? File()
        info = infoFile.rules
        nested = repositoryURL.map(NestedFiles.init(root:))
        macros = ["binary": ["diff", "merge", "text"].map { Setting(key: $0, value: .off) }]
            .merging(root.macros) { $1 }
            .merging(infoFile.macros) { $1 }
    }

    static func load(from repositoryURL: URL) -> GitLFSAttributes {
        GitLFSAttributes(
            data: read(repositoryURL.appendingPathComponent(".gitattributes")) ?? Data(),
            repositoryURL: repositoryURL
        )
    }

    // MARK: Decisions

    func isLFSTracked(path: String) -> Bool {
        lfsTrackingDecision(path: path) ?? false
    }

    /// True for LFS, false for any other explicit `filter` setting, nil when
    /// no rule decides it.
    func lfsTrackingDecision(path: String) -> Bool? {
        switch value("filter", path: path) {
        case nil, .unspecified: return nil
        case let value: return value == .text("lfs")
        }
    }

    func isLockable(path: String) -> Bool {
        value("lockable", path: path) == .on
    }

    /// The setting in effect for `path` as written in `.gitattributes`:
    /// "text", "-text", "diff=lfs", or "!key" when unspecified.
    func attribute(_ key: String, path: String) -> String {
        switch value(key, path: path) {
        case .on: return key
        case .off: return "-\(key)"
        case .text(let text): return "\(key)=\(text)"
        case nil, .unspecified: return "!\(key)"
        }
    }

    /// Whether the root file has an LFS rule with exactly this pattern.
    func hasExplicitLFSTrackingPattern(_ pattern: String) -> Bool {
        let bytes = Self.parse(Data("\(pattern) filter".utf8), allowsMacros: false).rules.first?.pattern
        return root.rules.contains { $0.pattern == bytes && $0.value("filter") == .text("lfs") }
    }

    /// Where the first root rule that keeps files out of LFS starts, as a byte
    /// offset into the repaired text. A broad LFS rule has to come before it to leave it in effect.
    var firstNonLFSChoiceOffset: Int? {
        root.rules.first {
            switch $0.value("filter") {
            case nil, .unspecified: return false
            case let value: return value != .text("lfs")
            }
        }?.offset
    }

    /// Git's `fill`: from the strongest rule down, the first setting of an
    /// attribute wins, and a macro that is on adds its settings below it.
    private func value(_ key: String, path: String) -> Value? {
        let bytes = Array(path.utf8)
        var known: [String: Value] = [:]

        func fill(_ settings: [Setting]) {
            for setting in settings.reversed() where known[setting.key] == nil {
                known[setting.key] = setting.value
                if setting.value == .on, let macro = macros[setting.key] { fill(macro) }
            }
        }
        func search(_ rules: [Rule], from start: Int) -> Value? {
            for rule in rules.reversed()
            where rule.settings.contains(where: { $0.key == key || macros[$0.key] != nil })
                && Self.matches(rule, bytes, from: start) {
                fill(rule.settings)
                if let found = known[key] { return found }
            }
            return nil
        }

        if let found = search(info, from: 0) { return found }
        if let nested {
            for slash in bytes.indices.reversed() where bytes[slash] == UInt8(ascii: "/") && slash > 0 {
                let folder = String(decoding: bytes[..<slash], as: UTF8.self)
                if let found = search(nested.rules(in: folder), from: slash + 1) { return found }
            }
        }
        return search(root.rules, from: 0)
    }

    // MARK: Parsing

    /// Nil for anything but a regular file: Git doesn't follow a link here.
    private static func read(_ url: URL) -> Data? {
        var status = stat()
        guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return nil }
        return try? Data(contentsOf: url)
    }

    private static func isBlank(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0D
    }

    private static func parse(_ data: Data, allowsMacros: Bool) -> File {
        var file = File()
        let bytes = [UInt8](data)
        let macroPrefix = Array("[attr]".utf8)
        var next = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        while next < bytes.count {
            let offset = next
            let end = bytes[offset...].firstIndex(of: 0x0A) ?? bytes.count
            next = end + 1
            // Git ignores longer lines.
            guard end - offset < 2048 else { continue }
            let line = bytes[offset..<end].drop(while: isBlank)
            guard let first = line.first, first != UInt8(ascii: "#") else { continue }

            var pattern: [UInt8]
            let rest: ArraySlice<UInt8>
            if let quoted = quotedPattern(in: line) {
                (pattern, rest) = quoted
            } else {
                pattern = Array(line.prefix { !isBlank($0) })
                rest = line.dropFirst(pattern.count)
            }
            guard let settings = settings(in: rest) else { continue }

            if pattern.count > macroPrefix.count, pattern.starts(with: macroPrefix) {
                let name = String(decoding: pattern.dropFirst(macroPrefix.count), as: UTF8.self)
                if allowsMacros, isValidKey(name) { file.macros[name] = settings }
                continue
            }
            // Git ignores negative patterns in attribute files.
            guard pattern.first != UInt8(ascii: "!") else { continue }
            let isFolderOnly = pattern.last == UInt8(ascii: "/")
            if isFolderOnly { pattern.removeLast() }
            file.rules.append(Rule(
                pattern: pattern, settings: settings, offset: offset,
                isAnchored: pattern.contains(UInt8(ascii: "/")), isFolderOnly: isFolderOnly
            ))
        }
        return file
    }

    /// Nil when a name is invalid: Git then ignores the whole line.
    private static func settings(in text: ArraySlice<UInt8>) -> [Setting]? {
        var settings: [Setting] = []
        for token in text.split(whereSeparator: isBlank) {
            let sign = token.first!
            let isSigned = sign == UInt8(ascii: "-") || sign == UInt8(ascii: "!")
            let parts = token.dropFirst(isSigned ? 1 : 0)
                .split(separator: UInt8(ascii: "="), maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(decoding: parts.first ?? [], as: UTF8.self)
            guard isValidKey(key) else { return nil }
            let value: Value
            if isSigned {
                value = sign == UInt8(ascii: "-") ? .off : .unspecified
            } else {
                value = parts.count == 2 ? .text(String(decoding: parts[1], as: UTF8.self)) : .on
            }
            settings.append(Setting(key: key, value: value))
        }
        return settings
    }

    private static func isValidKey(_ key: String) -> Bool {
        !key.isEmpty && !key.hasPrefix("-") && key.utf8.allSatisfy {
            switch $0 {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"): return true
            default: return false
            }
        }
    }

    /// The C-unquoted pattern of a line that starts with a quote, and the rest
    /// of the line. Nil when the line isn't quoted or the quote never ends.
    private static func quotedPattern(in line: ArraySlice<UInt8>) -> (pattern: [UInt8], rest: ArraySlice<UInt8>)? {
        guard line.first == UInt8(ascii: "\"") else { return nil }
        let named: [UInt8: UInt8] = [
            UInt8(ascii: "a"): 0x07, UInt8(ascii: "b"): 0x08, UInt8(ascii: "t"): 0x09, UInt8(ascii: "n"): 0x0A,
            UInt8(ascii: "v"): 0x0B, UInt8(ascii: "f"): 0x0C, UInt8(ascii: "r"): 0x0D,
            UInt8(ascii: "\""): 0x22, UInt8(ascii: "\\"): 0x5C,
        ]
        var pattern: [UInt8] = []
        var position = line.startIndex + 1
        while position < line.endIndex {
            let byte = line[position]
            position += 1
            if byte == UInt8(ascii: "\"") { return (pattern, line[position...]) }
            guard byte == UInt8(ascii: "\\") else {
                pattern.append(byte)
                continue
            }
            guard position < line.endIndex else { return nil }
            if let value = named[line[position]] {
                pattern.append(value)
                position += 1
            } else if position + 3 <= line.endIndex,
                      line[position..<(position + 3)].allSatisfy({ (0x30...0x37).contains($0) }),
                      let value = UInt8(String(decoding: line[position..<(position + 3)], as: UTF8.self), radix: 8) {
                pattern.append(value)
                position += 3
            } else {
                return nil
            }
        }
        return nil
    }

    // MARK: Rules from older app versions

    /// App versions before issue #575 escaped spaces and tabs with a backslash
    /// (`/My\ File.epub filter=lfs …`). Git ends the pattern at the space, so it
    /// never applied those rules. Each such line becomes the quoted rule that
    /// was meant, in place. Only lines exactly as the app wrote them qualify;
    /// everything else stays byte for byte, so a second run changes nothing.
    static func repairingLegacyRules(in data: Data) -> (data: Data, paths: Set<String>) {
        var paths = Set<String>()
        guard data.range(of: Data("\\ ".utf8)) != nil || data.range(of: Data("\\\t".utf8)) != nil else { return (data, paths) }
        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: false).map { line -> Data in
            let hasCarriageReturn = line.last == 0x0D
            guard let path = legacyPath(in: [UInt8](hasCarriageReturn ? line.dropLast() : line)) else { return line }
            paths.insert(path)
            return Data("\(GitLFSTracking.exactPattern(path)) \(GitLFSAutoTrackingPolicy.lfsAttributes)\(hasCarriageReturn ? "\r" : "")".utf8)
        }
        return paths.isEmpty ? (data, paths) : (Data(lines.joined(separator: [0x0A])), paths)
    }

    /// The path in a rule written by an older app version, nil for any other
    /// line and for rules without an escaped space or tab, which Git can read.
    private static func legacyPath(in line: [UInt8]) -> String? {
        let attributes = Array(" \(GitLFSAutoTrackingPolicy.lfsAttributes)".utf8)
        guard line.first == UInt8(ascii: "/"), line.count > attributes.count + 1,
              line.suffix(attributes.count).elementsEqual(attributes) else { return nil }
        // What the old version escaped, always and nothing else.
        let escaped = Set(" \t\"*?[]#".utf8)
        let end = line.count - attributes.count
        var path: [UInt8] = []
        var hasBlank = false
        var position = 1
        while position < end {
            var byte = line[position]
            if byte == UInt8(ascii: "\\") {
                position += 1
                guard position < end, escaped.contains(line[position]) else { return nil }
                byte = line[position]
                hasBlank = hasBlank || isBlank(byte)
            } else if escaped.contains(byte) {
                return nil
            }
            path.append(byte)
            position += 1
        }
        guard hasBlank, let text = String(bytes: path, encoding: .utf8) else { return nil }
        return text
    }

    // MARK: Matching

    /// `start` is where the path continues below the rule file's folder.
    private static func matches(_ rule: Rule, _ path: [UInt8], from start: Int) -> Bool {
        guard !rule.isFolderOnly else { return false }
        let slash = UInt8(ascii: "/")
        guard rule.isAnchored else {
            return wildmatch(rule.pattern[...], path[((path.lastIndex(of: slash) ?? -1) + 1)...])
        }
        let pattern = rule.pattern.first == slash ? rule.pattern.dropFirst() : rule.pattern[...]
        return wildmatch(pattern, path[start...])
    }

    private static func isGlobSpecial(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: "*") || byte == UInt8(ascii: "?") || byte == UInt8(ascii: "[") || byte == UInt8(ascii: "\\")
    }

    private enum Match { case yes, no, abortAll, abortToStarStar }

    private static func wildmatch(_ pattern: ArraySlice<UInt8>, _ text: ArraySlice<UInt8>) -> Bool {
        // Zero-terminated like Git's strings, so reading one past the end is safe.
        wildmatch(Array(pattern) + [0], 0, Array(text) + [0], 0) == .yes
    }

    /// Git's `dowild` with `WM_PATHNAME`: only `**` between slashes crosses
    /// folders.
    private static func wildmatch(_ pattern: [UInt8], _ patternStart: Int, _ text: [UInt8], _ textStart: Int) -> Match {
        let slash = UInt8(ascii: "/"), star = UInt8(ascii: "*"), backslash = UInt8(ascii: "\\")
        var p = patternStart
        var t = textStart
        while pattern[p] != 0 {
            let character = text[t]
            if character == 0, pattern[p] != star { return .abortAll }
            switch pattern[p] {
            case backslash:
                p += 1
                if character != pattern[p] { return .no }
            case UInt8(ascii: "?"):
                if character == slash { return .no }
            case star:
                p += 1
                var crossesFolders = false
                if pattern[p] == star {
                    let first = p - 1
                    while pattern[p] == star { p += 1 }
                    let endsFolder = pattern[p] == 0 || pattern[p] == slash
                        || (pattern[p] == backslash && pattern[p + 1] == slash)
                    if first == patternStart || pattern[first - 1] == slash, endsFolder {
                        // "**/" also matches no folder at all.
                        if pattern[p] == slash, wildmatch(pattern, p + 1, text, t) == .yes { return .yes }
                        crossesFolders = true
                    }
                }
                if pattern[p] == 0 {
                    return crossesFolders || !text[t...].contains(slash) ? .yes : .abortToStarStar
                }
                if !crossesFolders, pattern[p] == slash {
                    guard let next = text[t...].firstIndex(of: slash) else { return .abortAll }
                    t = next
                    break
                }
                while text[t] != 0 {
                    if !isGlobSpecial(pattern[p]) {
                        while text[t] != 0, text[t] != pattern[p], crossesFolders || text[t] != slash { t += 1 }
                        if text[t] != pattern[p] { return crossesFolders ? .abortAll : .abortToStarStar }
                    }
                    let result = wildmatch(pattern, p, text, t)
                    if result != .no {
                        if !crossesFolders || result != .abortToStarStar { return result }
                    } else if !crossesFolders, text[t] == slash {
                        return .abortToStarStar
                    }
                    t += 1
                }
                return .abortAll
            case UInt8(ascii: "["):
                guard let (isMember, end) = bracket(pattern, p, character) else { return .abortAll }
                if !isMember || character == slash { return .no }
                p = end
            default:
                if character != pattern[p] { return .no }
            }
            p += 1
            t += 1
        }
        return text[t] == 0 ? .yes : .no
    }

    /// Whether `character` is in the set that opens at `start`, and where the
    /// set closes. Nil when the set is malformed.
    private static func bracket(_ pattern: [UInt8], _ start: Int, _ character: UInt8) -> (Bool, Int)? {
        let close = UInt8(ascii: "]"), backslash = UInt8(ascii: "\\")
        var p = start + 1
        let isNegated = pattern[p] == UInt8(ascii: "!") || pattern[p] == UInt8(ascii: "^")
        if isNegated { p += 1 }
        var previous: UInt8 = 0
        var isMember = false
        repeat {
            var current = pattern[p]
            if current == 0 { return nil }
            if current == backslash {
                p += 1
                current = pattern[p]
                if current == 0 { return nil }
                if character == current { isMember = true }
            } else if current == UInt8(ascii: "-"), previous != 0, pattern[p + 1] != 0, pattern[p + 1] != close {
                p += 1
                if pattern[p] == backslash {
                    p += 1
                    if pattern[p] == 0 { return nil }
                }
                if previous <= pattern[p], (previous...pattern[p]).contains(character) { isMember = true }
                current = 0
            } else if current == UInt8(ascii: "["), pattern[p + 1] == UInt8(ascii: ":") {
                let name = pattern[(p + 2)...].prefix { $0 != 0 && $0 != close }
                if pattern[name.endIndex] == 0 { return nil }
                if name.last == UInt8(ascii: ":") {
                    guard let isInClass = isCharacter(character, in: String(decoding: name.dropLast(), as: UTF8.self)) else { return nil }
                    if isInClass { isMember = true }
                    p = name.endIndex
                    current = 0
                } else if character == current {
                    isMember = true
                }
            } else if character == current {
                isMember = true
            }
            previous = current
            p += 1
        } while pattern[p] != close
        return (isMember != isNegated, p)
    }

    /// Nil for a class Git doesn't know. ASCII only, as in Git.
    private static func isCharacter(_ byte: UInt8, in name: String) -> Bool? {
        let isDigit = (0x30...0x39).contains(byte)
        let isUpper = (0x41...0x5A).contains(byte)
        let isLower = (0x61...0x7A).contains(byte)
        let isPrintable = (0x21...0x7E).contains(byte)
        switch name {
        case "alnum": return isDigit || isUpper || isLower
        case "alpha": return isUpper || isLower
        case "blank": return byte == 0x20 || byte == 0x09
        case "cntrl": return byte < 0x20 || byte == 0x7F
        case "digit": return isDigit
        case "graph": return isPrintable
        case "lower": return isLower
        case "print": return isPrintable || byte == 0x20
        case "punct": return isPrintable && !(isDigit || isUpper || isLower)
        case "space": return byte == 0x20 || (0x09...0x0D).contains(byte)
        case "upper": return isUpper
        case "xdigit": return isDigit || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
        default: return nil
        }
    }
}
