import Foundation
import UIKit

/// Why iOS will not run scheduled Background Sync, derived from system
/// settings the app cannot change itself. Pure so it can be tested.
enum BackgroundSyncBlocker: Equatable {
    /// Background App Refresh is off for GitSync.md (or for the whole device).
    case backgroundAppRefreshOff
    /// Parental controls or a profile forbid Background App Refresh.
    case backgroundAppRefreshRestricted
    /// Low Power Mode pauses background refresh.
    case lowPowerMode

    static func current(
        refreshStatus: UIBackgroundRefreshStatus,
        lowPowerMode: Bool
    ) -> BackgroundSyncBlocker? {
        switch refreshStatus {
        case .denied: return .backgroundAppRefreshOff
        case .restricted: return .backgroundAppRefreshRestricted
        case .available: break
        @unknown default: break
        }
        return lowPowerMode ? .lowPowerMode : nil
    }

    @MainActor
    static var currentSystemBlocker: BackgroundSyncBlocker? {
        #if DEBUG
        let status = UITestBackgroundSyncFixture.refreshStatusOverride ?? UIApplication.shared.backgroundRefreshStatus
        #else
        let status = UIApplication.shared.backgroundRefreshStatus
        #endif
        return current(
            refreshStatus: status,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
    }

    var title: String {
        switch self {
        case .backgroundAppRefreshOff: String(localized: "Background App Refresh is off")
        case .backgroundAppRefreshRestricted: String(localized: "Background App Refresh is restricted")
        case .lowPowerMode: String(localized: "Low Power Mode is on")
        }
    }

    var explanation: String {
        switch self {
        case .backgroundAppRefreshOff:
            String(localized: "iOS won't run scheduled syncs for GitSync.md. Turn on Background App Refresh for GitSync.md in Settings. Until then, vaults only update when you open the app or when Push Sync wakes it.")
        case .backgroundAppRefreshRestricted:
            String(localized: "This device doesn't allow Background App Refresh, so scheduled syncs can't run. Vaults update when you open the app or when Push Sync wakes it.")
        case .lowPowerMode:
            String(localized: "iOS pauses background refresh while Low Power Mode is on. Vaults update when you open the app or when Push Sync wakes it.")
        }
    }

    /// Only the app-level switch can be fixed from GitSync.md's Settings page.
    var canOpenSettings: Bool { self == .backgroundAppRefreshOff }
}

extension BackgroundSyncRunRecord {
    /// How the latest scheduled or push-woken run went, in plain words.
    var resultDescription: String {
        switch tint {
        case .transferred: String(localized: "Updated: \(summary)")
        case .idle: String(localized: "Checked: \(summary)")
        case .attention: String(localized: "Needs attention: \(summary)")
        case .error: String(localized: "Failed: \(summary)")
        }
    }
}

extension BackgroundSyncRunStore {
    /// Latest run iOS started (scheduled or push), ignoring app-open passes.
    var lastBackgroundRun: BackgroundSyncRunRecord? {
        runs.first { $0.trigger != .foreground }
    }
}
