import Foundation

/// Where a clone's parent folder is, as far as Obsidian is concerned.
///
/// The classification looks only at the parent folder the user chose, never at
/// the repository name. It never guesses: anything it can't positively
/// recognise as Obsidian's folder is `.other`.
struct CloneDestination: Equatable {
    enum Kind: Equatable {
        /// No custom folder: GitSync.md's own folder.
        case appFolder
        /// Obsidian's local folder or its iCloud folder.
        case obsidian
        /// Anything else, or not sure.
        case other
    }

    let kind: Kind
    /// "On My iPhone › GitSync.md", "On My iPhone › Obsidian",
    /// "iCloud Drive › Obsidian", or the folder's Files name.
    let label: String

    /// The default: GitSync.md's own folder.
    static var appFolder: CloneDestination {
        CloneDestination(kind: .appFolder, label: String(localized: "On My iPhone › GitSync.md").forThisDevice)
    }

    /// Classifies `parent`, the folder new vaults are created in. `nil` means
    /// no custom folder was chosen.
    static func classify(parent: URL?) -> CloneDestination {
        guard let parent else { return .appFolder }
        let scoped = parent.startAccessingSecurityScopedResource()
        defer { if scoped { parent.stopAccessingSecurityScopedResource() } }

        let path = AppState.canonicalFilePath(for: parent)
        let components = path.split(separator: "/").map(String.init)
        // Obsidian's iCloud container: …/Mobile Documents/iCloud~md~obsidian/Documents
        if components.contains("iCloud~md~obsidian") {
            return CloneDestination(kind: .obsidian, label: String(localized: "iCloud Drive › Obsidian"))
        }
        let filesName = filesName(of: parent)
        if filesName.caseInsensitiveCompare("Obsidian") == .orderedSame {
            return CloneDestination(kind: .obsidian, label: obsidianLocalLabel)
        }
        if containsVaultChild(parent) {
            return CloneDestination(kind: .obsidian, label: obsidianLocalLabel)
        }
        return CloneDestination(kind: .other, label: filesName)
    }

    private static var obsidianLocalLabel: String {
        String(localized: "On My iPhone › Obsidian").forThisDevice
    }

    /// The name Files shows for the folder.
    static func filesName(of url: URL) -> String {
        (try? url.resourceValues(forKeys: [.localizedNameKey]))?.localizedName ?? url.lastPathComponent
    }

    /// True when `url` itself is an Obsidian vault (it holds `.obsidian`), so
    /// it's a vault and not the folder vaults live in.
    static func isVaultFolder(_ url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return hasObsidianFolder(url)
    }

    private static func hasObsidianFolder(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(
            atPath: url.appendingPathComponent(".obsidian", isDirectory: true).path,
            isDirectory: &isDirectory
        ) && isDirectory.boolValue
    }

    /// A direct child folder that holds `.obsidian`.
    private static func containsVaultChild(_ parent: URL) -> Bool {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: parent,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else { return false }
        return children.contains { child in
            (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                && hasObsidianFolder(child)
        }
    }

    /// "Files › On My iPhone › Obsidian › notes".
    func path(folderName: String) -> String {
        "Files › \(label) › \(folderName)"
    }

    /// `name`, or `name-2`, `name-3`… when a folder already uses it. Cloning
    /// replaces its target folder, so never point it at existing files.
    static func availableFolderName(_ name: String, in parent: URL) -> String {
        let fm = FileManager.default
        var candidate = name
        var suffix = 2
        while fm.fileExists(atPath: parent.appendingPathComponent(candidate).path) {
            candidate = "\(name)-\(suffix)"
            suffix += 1
        }
        return candidate
    }
}
