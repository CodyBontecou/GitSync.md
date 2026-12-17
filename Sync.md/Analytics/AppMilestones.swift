import Combine
import Foundation
import os
import UIKit

// Anonymous setup counts (docs/analytics/app-milestones.md).
//
// The app records at most one count per milestone name/label pair per install
// and sends them, without any identifier, to gitsync.md. The same binary runs on
// iPhone, iPad and Apple silicon Macs; the Mac reports `platform: macos`. The
// widget, Shortcuts, callbacks and background work never record anything.
// Debug builds (UI tests, Argent e2e, marketing capture) log the batch instead
// of posting it; unit-test processes record nothing.

// MARK: - Contract

/// A milestone name from the contract table. The raw value is the wire name.
nonisolated enum AppMilestoneName: String, CaseIterable, Codable, Sendable {
    case onboardingStep = "onboarding_step"
    case githubSignIn = "github_sign_in"
    case tokenSignIn = "token_sign_in"
    case onboardingDone = "onboarding_done"
    case saveLocation = "save_location"
    case firstRepo = "first_repo"
    case firstSync = "first_sync"
    case paywallView = "paywall_view"
    case paywallPrice = "paywall_price"
    case paywallTap = "paywall_tap"
    case purchaseDone = "purchase_done"
    case purchaseIssue = "purchase_issue"

    /// The labels the contract allows for this name. The server drops anything
    /// else, so the app never queues it.
    var allowedLabels: Set<String> {
        switch self {
        case .onboardingStep: return ["welcome", "other_ways", "token", "save_location"]
        case .githubSignIn: return ["succeeded", "cancelled", "failed"]
        case .tokenSignIn: return ["succeeded", "failed"]
        case .onboardingDone: return ["github", "token", "no_github", "demo"]
        case .saveLocation: return ["default", "custom"]
        case .firstRepo: return ["cloned", "linked"]
        case .firstSync: return ["pull", "push"]
        case .paywallView:
            return ["vault_check", "discover_repos", "suggested_repo", "publish_folder", "link_local_repo", "other"]
        case .paywallPrice: return ["loaded", "unavailable"]
        case .paywallTap: return ["lifetime"]
        case .purchaseDone: return ["lifetime", "restored"]
        case .purchaseIssue: return ["cancelled", "pending", "failed", "restore_not_found"]
        }
    }
}

/// One milestone on the wire: exactly `name` and `label`.
nonisolated struct AppMilestoneEvent: Codable, Hashable, Sendable {
    let name: String
    let label: String

    init(_ name: AppMilestoneName, _ label: String = "") {
        self.name = name.rawValue
        self.label = label
    }

    init(name: String, label: String) {
        self.name = name
        self.label = label
    }

    /// The once-per-install key.
    var key: String { "\(name)|\(label)" }

    var isAllowed: Bool {
        guard let known = AppMilestoneName(rawValue: name) else { return false }
        return known.allowedLabels.contains(label)
    }
}

/// The POST body. Only these four keys are ever sent.
nonisolated struct AppMilestonePayload: Codable, Equatable, Sendable {
    let consent: String
    let platform: String
    let version: String
    let events: [AppMilestoneEvent]
}

/// Onboarding screens (`onboarding_step` labels).
nonisolated enum AppMilestoneStep: String, Sendable {
    case welcome
    /// "SSH, token or another host".
    case otherWays = "other_ways"
    /// The personal access token form.
    case token
    case saveLocation = "save_location"
}

/// How onboarding was finished (`onboarding_done` labels).
nonisolated enum AppMilestoneSignInRoute: String, Sendable {
    case github
    case token
    case noGitHub = "no_github"
    case demo
}

/// What opened the unlock sheet (`paywall_view` labels).
nonisolated enum UnlockSheetContext: String, CaseIterable, Sendable {
    /// "Unlock & clone" after a vault passed its check.
    case vaultCheck = "vault_check"
    /// Opening repository discovery from Add Vault or the empty vault list.
    case discoverRepos = "discover_repos"
    /// Tapping a suggested (ghost) repository in the vault list.
    case suggestedRepo = "suggested_repo"
    /// Publishing a local folder to GitHub.
    case publishFolder = "publish_folder"
    /// Linking a clone that already exists on the device.
    case linkLocalRepo = "link_local_repo"
}

/// Label mappings shared by the call sites.
nonisolated enum AppMilestoneLabels {
    static func githubSignIn(_ result: GitHubSignInResult) -> String {
        switch result {
        case .signedIn: return "succeeded"
        case .cancelled: return "cancelled"
        case .failed: return "failed"
        }
    }

    static func purchase(_ result: AppUnlock.PurchaseOutcome) -> (AppMilestoneName, String) {
        switch result {
        case .unlocked: return (.purchaseDone, "lifetime")
        case .pending: return (.purchaseIssue, "pending")
        case .cancelled: return (.purchaseIssue, "cancelled")
        case .failed: return (.purchaseIssue, "failed")
        }
    }

    static func restore(_ outcome: AppUnlock.RestoreOutcome) -> (AppMilestoneName, String) {
        switch outcome {
        case .unlocked: return (.purchaseDone, "restored")
        case .nothingFound: return (.purchaseIssue, "restore_not_found")
        case .failed: return (.purchaseIssue, "failed")
        }
    }

    /// The marketing version, or nil when it has any suffix (`-e2e`, `-debug`, …).
    static func sendableVersion(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let pattern = #"^\d{1,3}\.\d{1,3}(\.\d{1,3})?$"#
        return raw.range(of: pattern, options: .regularExpression) != nil ? raw : nil
    }

    /// `macos` when this iPhone/iPad app runs on an Apple silicon Mac.
    static func platform(isiOSAppOnMac: Bool) -> String {
        isiOSAppOnMac ? "macos" : "ios"
    }
}

// MARK: - Consent

/// The website's region rule from `GET https://gitsync.md/_i/region`.
nonisolated enum AppMilestoneRegionRule: String, Codable, Sendable {
    case optIn = "opt-in"
    case optOut = "opt-out"

    /// Parses `{ "rule": "opt-in" | "opt-out" }`.
    static func parse(_ data: Data) -> AppMilestoneRegionRule? {
        struct Body: Decodable { let rule: String }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { return nil }
        return AppMilestoneRegionRule(rawValue: body.rule)
    }
}

/// The person's own choice. `undecided` follows the region rule.
nonisolated enum AppMilestoneChoice: String, Codable, Sendable {
    case undecided
    case allowed
    case declined
}

/// What the welcome screen shows about sharing.
nonisolated enum AppMilestoneWelcomePresentation: Equatable, Sendable {
    /// Region unknown yet (lookup in flight) or the person already decided.
    case none
    /// Opt-out region, on by default: one muted line.
    case notice
    /// Opt-in region, no decision yet: Allow / No thanks.
    case prompt
}

nonisolated enum AppMilestoneConsent {
    /// The `consent` value to send, or nil when sharing is off. An unknown region
    /// (`rule == nil`) is treated as opt-in.
    static func basis(rule: AppMilestoneRegionRule?, choice: AppMilestoneChoice) -> String? {
        switch choice {
        case .allowed: return "explicit"
        case .declined: return nil
        case .undecided: return rule == .optOut ? "default" : nil
        }
    }

    static func welcome(
        rule: AppMilestoneRegionRule?,
        regionResolved: Bool,
        choice: AppMilestoneChoice
    ) -> AppMilestoneWelcomePresentation {
        guard regionResolved, choice == .undecided else { return .none }
        return rule == .optOut ? .notice : .prompt
    }
}

// MARK: - Persistence

/// Install-local state. Stored in a file excluded from backups, never in
/// UserDefaults or iCloud key-value storage.
nonisolated struct AppMilestoneState: Codable, Equatable, Sendable {
    var regionRule: AppMilestoneRegionRule?
    var choice: AppMilestoneChoice = .undecided
    var recorded: Set<String> = []
    var queue: [AppMilestoneEvent] = []
}

protocol AppMilestoneStateStore {
    func load() -> AppMilestoneState
    func save(_ state: AppMilestoneState)
}

/// `Application Support/AppMilestones/state.json`, excluded from iCloud/Finder
/// backups (and therefore from device-to-device transfer).
nonisolated final class FileAppMilestoneStateStore: AppMilestoneStateStore {
    let fileURL: URL

    init(directory: URL) {
        self.fileURL = directory.appendingPathComponent("state.json")
    }

    static func live() -> FileAppMilestoneStateStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return FileAppMilestoneStateStore(directory: base.appendingPathComponent("AppMilestones", isDirectory: true))
    }

    func load() -> AppMilestoneState {
        guard let data = try? Data(contentsOf: fileURL),
              let state = try? JSONDecoder().decode(AppMilestoneState.self, from: data) else {
            return AppMilestoneState()
        }
        return state
    }

    func save(_ state: AppMilestoneState) {
        let directory = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var dir = directory
            try? dir.setResourceValues(values)
            let data = try JSONEncoder().encode(state)
            try data.write(to: fileURL, options: .atomic)
            var file = fileURL
            try? file.setResourceValues(values)
        } catch {
            AppMilestoneRecorder.logger.error("Could not save milestone state")
        }
    }
}

nonisolated final class InMemoryAppMilestoneStateStore: AppMilestoneStateStore {
    var state: AppMilestoneState
    init(_ state: AppMilestoneState = AppMilestoneState()) { self.state = state }
    func load() -> AppMilestoneState { state }
    func save(_ state: AppMilestoneState) { self.state = state }
}

// MARK: - Retired onboarding analytics

/// Versions up to 3.0.x sent a pseudonymous onboarding funnel with an
/// app-generated installation ID to a Cloudflare Worker. Setup counts replace
/// it; this deletes what it left on the device (installation ID and unsent
/// queue). The old Worker keeps answering old app versions and deletes its
/// rows after 90 days.
nonisolated enum RetiredAnalyticsCleanup {
    static let installIDKey = "onboarding.analytics.install_id.v1"
    static let queueKey = "onboarding.analytics.queue.v1"

    static func run(defaults: UserDefaults = .standard) {
        for key in [installIDKey, queueKey] where defaults.object(forKey: key) != nil {
            defaults.removeObject(forKey: key)
        }
    }
}

// MARK: - Network

/// Sends one batch and returns the HTTP status, or nil when no response arrived.
typealias AppMilestoneSender = (Data) async -> Int?
/// Returns the region rule, or nil when the lookup failed.
typealias AppMilestoneRegionLookup = () async -> AppMilestoneRegionRule?

nonisolated enum AppMilestoneNetwork {
    static let eventsURL = URL(string: "https://gitsync.md/_i/v1/app-events")!
    static let regionURL = URL(string: "https://gitsync.md/_i/region")!

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    static func send(_ body: Data) async -> Int? {
        var request = URLRequest(url: eventsURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        guard let (_, response) = try? await session.data(for: request) else { return nil }
        return (response as? HTTPURLResponse)?.statusCode
    }

    static func region() async -> AppMilestoneRegionRule? {
        guard let (data, response) = try? await session.data(from: regionURL),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return AppMilestoneRegionRule.parse(data)
    }
}

// MARK: - Recorder

@MainActor
final class AppMilestoneRecorder: ObservableObject {
    nonisolated static let logger = Logger(subsystem: "bontecou.Sync-md", category: "AppMilestones")
    static let queueLimit = 50
    static let batchLimit = 20
    /// Debug-only launch argument that forces the region rule (QA).
    nonisolated static let regionOverrideArgument = "-UITEST_ANALYTICS_REGION"

    enum Delivery: Equatable {
        /// POST to gitsync.md.
        case production
        /// Log the batch (os.Logger) and clear it; never touches the network.
        case logOnly
        /// Unit-test process: record and send nothing.
        case disabled
    }

    static let shared = AppMilestoneRecorder.live()

    @Published private(set) var regionRule: AppMilestoneRegionRule?
    @Published private(set) var regionResolved = false
    @Published private(set) var choice: AppMilestoneChoice = .undecided

    let delivery: Delivery
    let platform: String
    private let version: String?
    private let store: AppMilestoneStateStore
    private let sender: AppMilestoneSender
    private let regionLookup: AppMilestoneRegionLookup?
    private var state: AppMilestoneState
    /// Milestones reached while the region lookup is in flight. Kept in memory
    /// only; queued if the region turns out to be opt-out, otherwise dropped.
    private var awaitingRegion: [AppMilestoneEvent] = []
    private var started = false
    private var isFlushing = false
    /// Last batch handed to the log in `.logOnly` delivery (QA/test inspection).
    private(set) var lastLoggedPayload: AppMilestonePayload?

    init(
        delivery: Delivery,
        version: String?,
        platform: String = "ios",
        store: AppMilestoneStateStore,
        sender: @escaping AppMilestoneSender = { _ in nil },
        regionLookup: AppMilestoneRegionLookup? = nil,
        regionOverride: AppMilestoneRegionRule? = nil
    ) {
        self.delivery = delivery
        self.version = AppMilestoneLabels.sendableVersion(version)
        self.platform = platform
        self.store = store
        self.sender = sender
        self.regionLookup = regionLookup
        self.state = delivery == .disabled ? AppMilestoneState() : store.load()
        self.choice = state.choice
        if let regionOverride {
            regionRule = regionOverride
            regionResolved = true
        } else if let cached = state.regionRule {
            regionRule = cached
            regionResolved = true
        }
    }

    private static func live() -> AppMilestoneRecorder {
        let info = Bundle.main.infoDictionary
        let rawVersion = info?["CFBundleShortVersionString"] as? String
        let platform = AppMilestoneLabels.platform(isiOSAppOnMac: ProcessInfo.processInfo.isiOSAppOnMac)
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return AppMilestoneRecorder(delivery: .disabled, version: rawVersion, platform: platform,
                                        store: InMemoryAppMilestoneStateStore())
        }
        #if DEBUG
        // Debug builds (simulator runs, UI tests, Argent e2e, marketing capture)
        // only log. They never look up the region: without the override, sharing
        // stays undecided and the welcome screen shows nothing, so other journeys
        // and screenshots are unchanged. With the override, each launch starts
        // undecided and leaves no state behind.
        let override = regionOverride(arguments: ProcessInfo.processInfo.arguments)
        return AppMilestoneRecorder(
            delivery: .logOnly,
            version: rawVersion,
            platform: platform,
            store: override == nil ? FileAppMilestoneStateStore.live() : InMemoryAppMilestoneStateStore(),
            regionLookup: nil,
            regionOverride: override
        )
        #else
        return AppMilestoneRecorder(
            delivery: .production,
            version: rawVersion,
            platform: platform,
            store: FileAppMilestoneStateStore.live(),
            sender: { await AppMilestoneNetwork.send($0) },
            regionLookup: { await AppMilestoneNetwork.region() }
        )
        #endif
    }

    /// `-UITEST_ANALYTICS_REGION opt-in|opt-out`.
    nonisolated static func regionOverride(arguments: [String]) -> AppMilestoneRegionRule? {
        guard let index = arguments.firstIndex(of: regionOverrideArgument), index + 1 < arguments.count else {
            return nil
        }
        return AppMilestoneRegionRule(rawValue: arguments[index + 1])
    }

    // MARK: State

    /// The `consent` value for the next batch; nil when sharing is off.
    var consentBasis: String? {
        AppMilestoneConsent.basis(rule: regionRule, choice: choice)
    }

    var isSharing: Bool { consentBasis != nil }

    var welcomePresentation: AppMilestoneWelcomePresentation {
        guard delivery != .disabled else { return .none }
        return AppMilestoneConsent.welcome(rule: regionRule, regionResolved: regionResolved, choice: choice)
    }

    var pendingEvents: [AppMilestoneEvent] { state.queue }
    var recordedKeys: Set<String> { state.recorded }

    // MARK: Lifecycle

    /// Once per launch, from the first foreground scene: resolves the region,
    /// then sends what an earlier session left queued.
    func start() async {
        guard delivery != .disabled, !started else { return }
        started = true
        await resolveRegionIfNeeded()
        await flush()
    }

    func resolveRegionIfNeeded() async {
        // Without a lookup (Debug builds) the region stays unknown: the welcome
        // screen shows nothing and an undecided person records nothing.
        guard !regionResolved, let regionLookup else { return }
        let rule = await regionLookup()
        if let rule {
            state.regionRule = rule
            persist()
        }
        // A failed lookup is not cached (asked again next launch) and counts as opt-in.
        regionRule = rule
        regionResolved = true
        let held = awaitingRegion
        awaitingRegion = []
        if isSharing { held.forEach(enqueue) }
    }

    // MARK: Consent

    /// The welcome screen's Allow, or the Settings switch turned on.
    func allow() { setChoice(.allowed) }

    /// The welcome screen's No thanks, or the Settings switch turned off. Deletes the queue.
    func decline() { setChoice(.declined) }

    func setSharing(_ on: Bool) { on ? allow() : decline() }

    private func setChoice(_ newChoice: AppMilestoneChoice) {
        guard delivery != .disabled else { return }
        choice = newChoice
        state.choice = newChoice
        if newChoice == .declined {
            state.queue = []
            awaitingRegion = []
        }
        persist()
    }

    // MARK: Recording

    func record(_ name: AppMilestoneName, _ label: String = "") {
        let event = AppMilestoneEvent(name, label)
        guard delivery != .disabled else { return }
        guard event.isAllowed else {
            Self.logger.fault("Unknown milestone \(event.key, privacy: .public)")
            assertionFailure("Unknown milestone \(event.key)")
            return
        }
        if !regionResolved && choice == .undecided {
            // Decide once the region is known (opt-out queues it, opt-in drops it).
            if !awaitingRegion.contains(event) && !state.recorded.contains(event.key) {
                awaitingRegion.append(event)
            }
            return
        }
        guard isSharing else { return }
        enqueue(event)
    }

    func record(_ pair: (AppMilestoneName, String)) {
        record(pair.0, pair.1)
    }

    /// Records only while the app is in the foreground, so Shortcuts, callbacks
    /// and background sync (which share these code paths) never count.
    func recordInForeground(_ name: AppMilestoneName, _ label: String) {
        guard UIApplication.shared.applicationState == .active else { return }
        record(name, label)
    }

    /// Records an onboarding step and sends what is queued (step changes are a
    /// delivery trigger).
    func recordStep(_ step: AppMilestoneStep) {
        record(.onboardingStep, step.rawValue)
        Task { await flush() }
    }

    private func enqueue(_ event: AppMilestoneEvent) {
        guard !state.recorded.contains(event.key), state.queue.count < Self.queueLimit else { return }
        state.recorded.insert(event.key)
        state.queue.append(event)
        persist()
    }

    // MARK: Delivery

    /// Sends the queue in batches of at most 20. 204 clears a batch, 400 drops
    /// it, any other result keeps the rest for the next trigger. No retry loop.
    func flush() async {
        guard delivery != .disabled, !isFlushing, consentBasis != nil else { return }
        isFlushing = true
        defer { isFlushing = false }
        while !state.queue.isEmpty, let consent = consentBasis {
            let batch = Array(state.queue.prefix(Self.batchLimit))
            guard let version else {
                // A suffixed version is never sent; log and keep nothing.
                Self.logger.info("Milestones not sent: version is not MAJOR.MINOR[.PATCH]")
                if delivery == .logOnly { log(batch, consent: consent, version: "unsendable") }
                remove(batch)
                return
            }
            if delivery == .logOnly {
                log(batch, consent: consent, version: version)
                remove(batch)
                continue
            }
            let payload = AppMilestonePayload(consent: consent, platform: platform, version: version, events: batch)
            guard let body = try? JSONEncoder().encode(payload) else { return }
            let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "AppMilestones")
            let status = await sender(body)
            if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) }
            switch status {
            case 204, 400: remove(batch)
            default: return
            }
        }
    }

    private func remove(_ batch: [AppMilestoneEvent]) {
        state.queue.removeFirst(min(batch.count, state.queue.count))
        persist()
    }

    private func log(_ batch: [AppMilestoneEvent], consent: String, version: String) {
        let payload = AppMilestonePayload(consent: consent, platform: platform, version: version, events: batch)
        lastLoggedPayload = payload
        let json = (try? JSONEncoder().encode(payload)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        Self.logger.notice("App milestones (not sent, log-only): \(json, privacy: .public)")
    }

    private func persist() {
        guard delivery != .disabled else { return }
        store.save(state)
    }
}
