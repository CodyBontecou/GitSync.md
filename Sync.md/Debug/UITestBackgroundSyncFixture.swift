#if DEBUG
import Foundation
import UIKit

/// Debug-only seams for `.argent/e2e/issue518-*.yaml`.
///
/// `-UITestBackgroundRuns none|scheduled` replaces the stored Background Sync
/// run history: empty, or one scheduled run that pulled one vault two hours ago.
/// `-UITestBackgroundRefreshStatus denied|restricted|available` overrides what
/// iOS reports for Background App Refresh (the simulator can't toggle it).
/// `-UITestAutomaticSyncCrash this-version|older-version` leaves what a crash
/// during an automatic pass leaves: this version's in-flight marker, or a pause
/// stored by an older version.
enum UITestBackgroundSyncFixture {
    private static func value(after flag: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    @MainActor
    static func applyRunsIfRequested() {
        let defaults = UserDefaults.standard
        switch value(after: "-UITestAutomaticSyncCrash") {
        case "this-version":
            defaults.set(true, forKey: PremiumRuntime.automaticPassInFlightKey)
            defaults.set(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString"),
                         forKey: PremiumRuntime.automaticPassVersionKey)
        case "older-version":
            defaults.removeObject(forKey: PremiumRuntime.automaticPassInFlightKey)
            defaults.set(true, forKey: PremiumRuntime.automaticSyncPausedAfterCrashKey)
            defaults.set("0.0.1", forKey: PremiumRuntime.automaticSyncPausedVersionKey)
        default:
            break
        }
        guard let mode = value(after: "-UITestBackgroundRuns") else { return }
        BackgroundSyncRunStore.shared.clear()
        guard mode == "scheduled" else { return }
        BackgroundSyncRunStore.shared.record(BackgroundSyncRunRecord(
            date: Date().addingTimeInterval(-2 * 3600),
            trigger: .scheduled,
            duration: 4.2,
            budget: 30,
            outcomes: [.init(repoName: "Sample vault", kind: .pulled, detail: nil)]
        ))
    }

    static var refreshStatusOverride: UIBackgroundRefreshStatus? {
        switch value(after: "-UITestBackgroundRefreshStatus") {
        case "denied": .denied
        case "restricted": .restricted
        case "available": .available
        default: nil
        }
    }
}
#endif
