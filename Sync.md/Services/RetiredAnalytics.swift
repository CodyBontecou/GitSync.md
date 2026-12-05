import Foundation

/// GitSync.md no longer collects onboarding or paywall analytics. Earlier
/// versions queued events in UserDefaults and sent them, with an opaque
/// installation ID, to a Cloudflare Worker. This removes what they left
/// behind on the device.
///
/// The installation ID is kept, read-only and never created, until the
/// server records it identifies are erased: it is the only way a person can
/// ask for those records to be shown or deleted (see
/// `FeedbackHelper.privacyRequestMailtoURL`).
enum RetiredAnalytics {
    static let installIDKey = "onboarding.analytics.install_id.v1"
    static let queueKey = "onboarding.analytics.queue.v1"

    /// Drops any events an earlier version queued but never sent.
    static func removeLeftovers(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: queueKey)
    }

    /// The installation ID an earlier version sent with its events, or nil
    /// when this installation never sent any.
    static func previousInstallID(defaults: UserDefaults = .standard) -> String? {
        guard let value = defaults.string(forKey: installIDKey),
              UUID(uuidString: value) != nil else { return nil }
        return value.lowercased()
    }
}
