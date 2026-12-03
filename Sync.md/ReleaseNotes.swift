import Foundation

/// What's New: loads the bundled `CHANGELOG.md` and decides when the sheet shows.
///
/// The "last seen version" lives under the key the Notelet package used
/// (`Notelet.LatestSeenAppVersion` in `UserDefaults.standard`), so people who
/// already saw the current version's notes don't see them again, and upgraders do.
enum AppReleaseNotes {
    static let latestSeenVersionKey = "Notelet.LatestSeenAppVersion"
    static let appName = "GitSync.md"

    // MARK: Loading

    /// Parsed once per launch. Localized `CHANGELOG.<lang>.md` wins over English.
    static let changelog: Changelog = {
        guard let url = changelogURL(preferredLanguages: Locale.preferredLanguages),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return Changelog(versions: [])
        }
        return ChangelogParser.parse(text)
    }()

    /// `CHANGELOG.<lang>.md` for the first preferred language that has one
    /// (full tag such as `pt-BR`, then the base language `pt`), else `CHANGELOG.md`.
    static func changelogURL(preferredLanguages: [String], bundle: Bundle = .main) -> URL? {
        for language in preferredLanguages {
            let full = language.replacingOccurrences(of: "_", with: "-")
            let base = String(full.split(separator: "-").first ?? Substring(full))
            for candidate in [full, base] where !candidate.isEmpty && candidate.lowercased() != "en" {
                if let url = bundle.url(forResource: "CHANGELOG.\(candidate)", withExtension: "md") {
                    return url
                }
            }
            if base.lowercased() == "en" { break }
        }
        return bundle.url(forResource: "CHANGELOG", withExtension: "md")
    }

    /// Resolves a media path from CHANGELOG.md to a bundle resource. Xcode's
    /// synchronized folder flattens resources, so fall back to the file name.
    static func mediaURL(for path: String, bundle: Bundle = .main) -> URL? {
        let ns = path as NSString
        let name = (ns.lastPathComponent as NSString).deletingPathExtension
        let ext = ns.pathExtension
        let directory = ns.deletingLastPathComponent
        if !directory.isEmpty, let url = bundle.url(forResource: name, withExtension: ext, subdirectory: directory) {
            return url
        }
        return bundle.url(forResource: name, withExtension: ext)
            ?? bundle.url(forResource: name, withExtension: ext, subdirectory: "Resources")
    }

    // MARK: Launch trigger

    /// Prevent release notes from appearing for brand-new installs after onboarding.
    ///
    /// Existing users upgrading from a build before the seen-version key existed
    /// won't have it yet, but they will have app data such as onboarding
    /// completion or repos. In that case we intentionally leave the key unset so
    /// the sheet can appear once they reach the home page.
    static func bootstrapFreshInstallIfNeeded(hasExistingAppData: Bool, defaults: UserDefaults = .standard) {
        guard !hasExistingAppData,
              defaults.string(forKey: latestSeenVersionKey) == nil else {
            return
        }
        markCurrentVersionAsSeen(defaults: defaults)
    }

    /// Versions to show from the home screen: an existing install, and at least
    /// one changelog version newer than the last one the user saw, up to the
    /// running version. Empty means "don't present".
    static func versionsForHomePage(
        hasExistingAppData: Bool,
        changelog: Changelog = AppReleaseNotes.changelog,
        currentVersion: String? = AppReleaseNotes.currentVersion,
        defaults: UserDefaults = .standard
    ) -> [ChangelogVersion] {
        #if DEBUG
        if MarketingCapture.usesSeededData {
            return []
        }
        #endif

        guard hasExistingAppData, let currentVersion else { return [] }
        let lastSeen = defaults.string(forKey: latestSeenVersionKey)
        guard lastSeen != currentVersion else { return [] }
        return changelog.versionsForLaunch(lastSeen: lastSeen, currentVersion: currentVersion)
    }

    /// Every version up to the running one, newest first (Settings and "Full changelog").
    static var allVersions: [ChangelogVersion] {
        guard let currentVersion else { return changelog.sortedNewestFirst }
        return changelog.versionsForHistory(currentVersion: currentVersion)
    }

    static func markCurrentVersionAsSeen(defaults: UserDefaults = .standard) {
        guard let currentVersion else { return }
        defaults.set(currentVersion, forKey: latestSeenVersionKey)
    }

    static var currentVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }
}
