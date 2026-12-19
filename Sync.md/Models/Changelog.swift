import Foundation

// MARK: - Model

/// The app's What's New content, parsed from the bundled `CHANGELOG.md`
/// (Keep a Changelog shape). Pure Foundation so it can be unit-tested.
struct Changelog: Equatable {
    var versions: [ChangelogVersion]
}

struct ChangelogVersion: Equatable, Identifiable {
    var id: String { version }
    /// Version string as written, e.g. "3.0.4" or "3.0".
    var version: String
    /// `YYYY-MM-DD` as written in the heading, if any.
    var date: String?
    var sections: [ChangelogSection]

    var hasMedia: Bool { sections.contains { $0.entries.contains { $0.media != nil } } }
}

struct ChangelogSection: Equatable, Identifiable {
    enum Kind: Equatable {
        case added, changed, fixed, removed, security
        case other(String)

        /// Display order: Added, Changed, Fixed, then Removed, Security, then anything else.
        var rank: Int {
            switch self {
            case .added: 0
            case .changed: 1
            case .fixed: 2
            case .removed: 3
            case .security: 4
            case .other: 5
            }
        }

        init(heading: String) {
            switch heading.trimmingCharacters(in: .whitespaces).lowercased() {
            case "added", "new", "new features", "features": self = .added
            case "changed", "improved", "improvements": self = .changed
            case "fixed", "fixes", "bug fixes": self = .fixed
            case "removed": self = .removed
            case "security": self = .security
            default: self = .other(heading.trimmingCharacters(in: .whitespaces))
            }
        }

        var label: String {
            switch self {
            case .added: "Added"
            case .changed: "Changed"
            case .fixed: "Fixed"
            case .removed: "Removed"
            case .security: "Security"
            case .other(let name): name
            }
        }
    }

    var id: String { kind.label }
    var kind: Kind
    var entries: [ChangelogEntry]
}

struct ChangelogEntry: Equatable {
    var text: String
    var media: ChangelogMedia?
}

struct ChangelogMedia: Equatable {
    enum MediaType: String, Equatable {
        case image, gif, video

        var badge: String {
            switch self {
            case .image: "IMAGE"
            case .gif: "GIF"
            case .video: "VIDEO"
            }
        }
    }

    var type: MediaType
    /// Bundle resource path as written, e.g. `changelog-media/4.1.0.mp4`.
    var path: String
    var alt: String
    /// Author default: the media starts closed.
    var collapsed: Bool
    /// Width / height, from `aspect=W:H`.
    var aspect: Double?
    /// Display duration, from `duration=0:14`.
    var duration: String?
}

// MARK: - Parser

enum ChangelogParser {
    static func parse(_ markdown: String) -> Changelog {
        var versions: [ChangelogVersion] = []
        var current: ChangelogVersion?
        var skippingVersion = false
        var sectionKind: ChangelogSection.Kind?
        var entry: ChangelogEntry?
        var inFence = false

        func flushEntry() {
            guard var finished = entry else { return }
            entry = nil
            finished.text = cleanText(finished.text)
            guard !finished.text.isEmpty, current != nil else { return }
            let kind = sectionKind ?? .changed
            if let index = current!.sections.firstIndex(where: { $0.kind == kind }) {
                current!.sections[index].entries.append(finished)
            } else {
                current!.sections.append(ChangelogSection(kind: kind, entries: [finished]))
            }
        }

        func flushVersion() {
            flushEntry()
            if var finished = current {
                finished.sections.sort { $0.kind.rank < $1.kind.rank }
                if !finished.sections.isEmpty { versions.append(finished) }
            }
            current = nil
            sectionKind = nil
        }

        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                inFence.toggle()
                continue
            }
            if inFence { continue }

            if trimmed.hasPrefix("## ") {
                flushVersion()
                if let heading = parseVersionHeading(String(trimmed.dropFirst(3))) {
                    skippingVersion = false
                    current = ChangelogVersion(version: heading.version, date: heading.date, sections: [])
                } else {
                    // `## [Unreleased]` or any heading that isn't a version.
                    skippingVersion = true
                }
                continue
            }
            if trimmed.hasPrefix("# ") {
                flushVersion()
                skippingVersion = true
                continue
            }
            if skippingVersion || current == nil { continue }

            if trimmed.hasPrefix("### ") {
                flushEntry()
                sectionKind = ChangelogSection.Kind(heading: String(trimmed.dropFirst(4)))
                continue
            }

            if trimmed.isEmpty {
                flushEntry()
                continue
            }

            let isTopLevelBullet = (rawLine.hasPrefix("- ") || rawLine.hasPrefix("* "))
            if isTopLevelBullet {
                flushEntry()
                entry = ChangelogEntry(text: String(trimmed.dropFirst(2)), media: nil)
                continue
            }

            guard entry != nil else { continue }

            if trimmed.hasPrefix("!["), let media = parseMedia(trimmed) {
                if entry!.media == nil { entry!.media = media }
                continue
            }

            // Wrapped continuation of the bullet's text.
            entry!.text += " " + trimmed
        }
        flushVersion()
        return Changelog(versions: versions)
    }

    // MARK: Headings

    /// `[3.0.4] - 2026-11-30`, `3.0.4 - 2026-11-30`, `[3.0.4]` or `v3.0.4`.
    static func parseVersionHeading(_ heading: String) -> (version: String, date: String?)? {
        var rest = heading.trimmingCharacters(in: .whitespaces)
        var version: String
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else { return nil }
            version = String(rest[rest.index(after: rest.startIndex)..<close])
            rest = String(rest[rest.index(after: close)...])
            // `[3.0.4](https://…compare…)` link form.
            if rest.hasPrefix("("), let paren = rest.firstIndex(of: ")") {
                rest = String(rest[rest.index(after: paren)...])
            }
        } else {
            let parts = rest.split(separator: " ", maxSplits: 1)
            version = parts.first.map(String.init) ?? ""
            rest = parts.count > 1 ? String(parts[1]) : ""
        }
        version = version.trimmingCharacters(in: .whitespaces)
        if version.lowercased().hasPrefix("v") { version.removeFirst() }
        guard let first = version.first, first.isNumber else { return nil }

        let dateText = rest
            .trimmingCharacters(in: CharacterSet(charactersIn: " -–—"))
        let date = dateText.range(of: #"^\d{4}-\d{2}-\d{2}"#, options: .regularExpression)
            .map { String(dateText[$0]) }
        return (version, date)
    }

    // MARK: Media

    private static let mediaPattern = try! NSRegularExpression(
        pattern: #"^!\[([^\]]*)\]\(\s*([^\s)"]+)(?:\s+"([^"]*)")?\s*\)"#
    )

    static func parseMedia(_ line: String) -> ChangelogMedia? {
        let range = NSRange(line.startIndex..., in: line)
        guard let match = mediaPattern.firstMatch(in: line, range: range) else { return nil }
        func group(_ index: Int) -> String? {
            guard let r = Range(match.range(at: index), in: line) else { return nil }
            return String(line[r])
        }
        guard let path = group(2), !path.isEmpty else { return nil }
        let alt = group(1)?.trimmingCharacters(in: .whitespaces) ?? ""
        let flags = (group(3) ?? "").split(separator: " ").map(String.init)

        var type: ChangelogMedia.MediaType?
        var collapsed = false
        var aspect: Double?
        var duration: String?
        for flag in flags {
            let lower = flag.lowercased()
            if let explicit = ChangelogMedia.MediaType(rawValue: lower) {
                type = explicit
            } else if lower == "collapsed" {
                collapsed = true
            } else if lower.hasPrefix("aspect=") {
                aspect = parseAspect(String(lower.dropFirst("aspect=".count)))
            } else if lower.hasPrefix("duration=") {
                let value = String(flag.dropFirst("duration=".count))
                duration = value.isEmpty ? nil : value
            }
        }
        return ChangelogMedia(
            type: type ?? inferType(path),
            path: path,
            alt: alt,
            collapsed: collapsed,
            aspect: aspect,
            duration: duration
        )
    }

    static func inferType(_ path: String) -> ChangelogMedia.MediaType {
        switch (path as NSString).pathExtension.lowercased() {
        case "mp4", "mov", "m4v": .video
        case "gif": .gif
        default: .image
        }
    }

    private static func parseAspect(_ value: String) -> Double? {
        let parts = value.split(whereSeparator: { $0 == ":" || $0 == "/" })
        if parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]), w > 0, h > 0 {
            return w / h
        }
        if parts.count == 1, let ratio = Double(parts[0]), ratio > 0 { return ratio }
        return nil
    }

    // MARK: Text

    private static let prRefPattern = try! NSRegularExpression(
        // ` (#452)`, ` (#452, #460)`, ` ([#452](https://…))`
        pattern: #"\s*\((?:\s*\[?#\d+\]?(?:\([^)]*\))?\s*,?)+\)"#
    )
    private static let linkPattern = try! NSRegularExpression(pattern: #"(?<!!)\[([^\]]+)\]\([^)]*\)"#)

    static func cleanText(_ text: String) -> String {
        var result = text
        result = replace(prRefPattern, in: result, with: "")
        result = replace(linkPattern, in: result, with: "$1")
        result = result.replacingOccurrences(of: "`", with: "")
        result = result.replacingOccurrences(of: "**", with: "")
        result = result.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespaces)
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: template
        )
    }
}

// MARK: - Versions

enum ChangelogVersionOrder {
    /// Numeric, component-wise comparison: "3.0" < "3.0.1" < "3.0.10".
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = components(lhs), b = components(rhs)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    private static func components(_ version: String) -> [Int] {
        version.split(separator: ".").map { part in
            Int(part.prefix { $0.isNumber }) ?? 0
        }
    }
}

extension Changelog {
    /// Versions newer than `lastSeen`, up to and including `currentVersion`, newest first.
    /// With no `lastSeen` (an install that predates the seen-version key) only
    /// `currentVersion` is returned.
    /// The full history (Settings and "Full changelog"): every version up to and
    /// including `currentVersion`, newest first. Entries written ahead of a release
    /// stay hidden, as they do on the launch sheet.
    func versionsForHistory(currentVersion: String) -> [ChangelogVersion] {
        sortedNewestFirst.filter {
            ChangelogVersionOrder.compare($0.version, currentVersion) != .orderedDescending
        }
    }

    func versionsForLaunch(lastSeen: String?, currentVersion: String) -> [ChangelogVersion] {
        sortedNewestFirst.filter { entry in
            guard ChangelogVersionOrder.compare(entry.version, currentVersion) != .orderedDescending else {
                return false
            }
            guard let lastSeen else {
                return ChangelogVersionOrder.compare(entry.version, currentVersion) == .orderedSame
            }
            return ChangelogVersionOrder.compare(entry.version, lastSeen) == .orderedDescending
        }
    }

    var sortedNewestFirst: [ChangelogVersion] {
        versions.sorted { ChangelogVersionOrder.compare($0.version, $1.version) == .orderedDescending }
    }
}

// MARK: - Display helpers

extension ChangelogVersion {
    /// "Nov 30, 2026", or nil when the heading has no parseable date.
    var displayDate: String? {
        guard let date else { return nil }
        let parser = DateFormatter()
        parser.calendar = Calendar(identifier: .gregorian)
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(identifier: "UTC")
        parser.dateFormat = "yyyy-MM-dd"
        guard let parsed = parser.date(from: date) else { return date }
        let formatter = DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: parsed)
    }
}
