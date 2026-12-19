import ActivityKit
import Foundation
import UIKit

/// One Lock Screen / Dynamic Island Live Activity, as the controller sees it.
@MainActor
protocol SyncLiveActivityHandle: AnyObject {
    var id: String { get }
    func update(_ state: SyncActivityAttributes.ContentState) async
    /// Ends the activity. `state == nil` keeps the last content. `immediately`
    /// removes it from the Lock Screen now instead of after a short linger.
    func end(_ state: SyncActivityAttributes.ContentState?, immediately: Bool) async
}

/// The parts of ActivityKit and UIKit the controller depends on. Tests use
/// an in-memory fake.
@MainActor
protocol SyncLiveActivitySystem {
    var activitiesEnabled: Bool { get }
    /// iOS lets an app start a Live Activity only while it is in the foreground.
    var appIsActive: Bool { get }
    /// Every GitSync.md Live Activity iOS still has, including ones started
    /// by an earlier process.
    func runningActivities() -> [SyncLiveActivityHandle]
    func request(
        _ attributes: SyncActivityAttributes,
        state: SyncActivityAttributes.ContentState
    ) throws -> SyncLiveActivityHandle
    /// Runs `work` under a UIKit background-task assertion so iOS does not
    /// suspend the app before it finishes.
    func withBackgroundTime(_ name: String, _ work: @MainActor () async -> Void) async
}

/// Mirrors the foreground `SyncActivity` onto the Lock Screen / Dynamic
/// Island. Starts only if the operation is still running after a short delay
/// (quick pulls never flash a Live Activity), updates at most once a second,
/// and ends with the final state.
///
/// Issue #198 (Live Activities piling up on the Lock Screen):
/// - At most one GitSync.md Live Activity exists. Starting one first ends
///   every other activity iOS still shows, not only the one this process
///   remembers.
/// - Leftovers from an earlier process (suspended or killed before its end
///   reached ActivityKit) are ended at launch and whenever the app becomes
///   active.
/// - Each end runs under its own background-task assertion. The sync gives
///   up its background time as soon as it finishes; without this assertion,
///   iOS could suspend the app before the end went through, and the
///   activity stayed on the Lock Screen for hours.
/// - Activities start only while the app is in the foreground. Background
///   Sync (BGTask and Push Sync passes) never starts one.
@MainActor
final class SyncLiveActivityController {
    private let system: SyncLiveActivitySystem
    private let startDelay: Duration
    private var activity: SyncLiveActivityHandle?
    private var startTask: Task<Void, Never>?
    private var endTasks: [UUID: Task<Void, Never>] = [:]
    private var pending: SyncActivity?
    private var lastUpdate: Date = .distantPast
    private var trackedID: UUID?

    init(
        system: SyncLiveActivitySystem? = nil,
        startDelay: Duration = .seconds(1.5)
    ) {
        self.system = system ?? ActivityKitSyncLiveActivitySystem()
        self.startDelay = startDelay
    }

    func scheduleStart(for syncActivity: SyncActivity) {
        startTask?.cancel()
        endCurrent(final: nil)
        trackedID = syncActivity.id
        pending = syncActivity
        let delay = startDelay
        startTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, let pending = self.pending,
                  pending.id == syncActivity.id, !pending.finished else { return }
            self.start(pending)
        }
    }

    func update(with syncActivity: SyncActivity) {
        guard syncActivity.id == trackedID else { return }
        pending = syncActivity
        guard let activity, Date().timeIntervalSince(lastUpdate) >= 1 else { return }
        lastUpdate = Date()
        let state = Self.contentState(syncActivity)
        Task { @MainActor in await activity.update(state) }
    }

    func end(with syncActivity: SyncActivity) {
        guard syncActivity.id == trackedID else { return }
        startTask?.cancel()
        pending = nil
        endCurrent(final: syncActivity)
        trackedID = nil
    }

    /// Ends every GitSync.md Live Activity except the one this controller is
    /// driving right now. Call at launch and when the app becomes active.
    func endOrphanedActivities() {
        let currentID = activity?.id
        for handle in system.runningActivities() where handle.id != currentID {
            DebugLogger.shared.info("live-activity", "Ending leftover Live Activity", detail: handle.id)
            endInBackground(handle, state: nil, immediately: true)
        }
    }

    /// Test hook: waits for the pending start and every end in flight.
    func waitUntilIdle() async {
        await startTask?.value
        while let next = endTasks.values.first {
            await next.value
        }
    }

    private func start(_ syncActivity: SyncActivity) {
        guard system.activitiesEnabled, system.appIsActive else { return }
        // At most one: clear anything a previous process (or the previous,
        // still lingering sync) left on the Lock Screen first.
        endOrphanedActivities()
        let attributes = SyncActivityAttributes(
            vaultName: syncActivity.vaultName,
            branch: syncActivity.branch,
            repoID: syncActivity.repoID
        )
        do {
            activity = try system.request(attributes, state: Self.contentState(syncActivity))
            lastUpdate = Date()
        } catch {
            DebugLogger.shared.warning("live-activity", "Could not start Live Activity", detail: error.localizedDescription)
        }
    }

    private func endCurrent(final syncActivity: SyncActivity?) {
        guard let activity else { return }
        self.activity = nil
        endInBackground(activity, state: syncActivity.map(Self.contentState), immediately: false)
    }

    private func endInBackground(
        _ handle: SyncLiveActivityHandle,
        state: SyncActivityAttributes.ContentState?,
        immediately: Bool
    ) {
        let key = UUID()
        let system = system
        endTasks[key] = Task { @MainActor [weak self] in
            await system.withBackgroundTime("GitSync Live Activity end") {
                await handle.end(state, immediately: immediately)
            }
            self?.endTasks[key] = nil
        }
    }

    static func contentState(_ activity: SyncActivity) -> SyncActivityAttributes.ContentState {
        let direction: SyncActivityAttributes.Direction
        switch activity.kind {
        case .commitAndPush, .push: direction = .push
        case .pull: direction = .pull
        case .sync: direction = .sync
        case .clone: direction = .clone
        }
        return SyncActivityAttributes.ContentState(
            title: activity.title,
            detail: activity.finished ? activity.vaultName : activity.subtitle,
            fraction: activity.overallFraction,
            bytes: activity.bytesText,
            eta: activity.etaText(),
            direction: direction,
            finished: activity.finished,
            failed: activity.failed
        )
    }
}

// MARK: - ActivityKit

@MainActor
private final class ActivityKitSyncLiveActivity: SyncLiveActivityHandle {
    let activity: Activity<SyncActivityAttributes>

    init(_ activity: Activity<SyncActivityAttributes>) {
        self.activity = activity
    }

    var id: String { activity.id }

    func update(_ state: SyncActivityAttributes.ContentState) async {
        await activity.update(ActivityContent(state: state, staleDate: Date().addingTimeInterval(120)))
    }

    func end(_ state: SyncActivityAttributes.ContentState?, immediately: Bool) async {
        let finalState = state ?? activity.content.state
        await activity.end(
            ActivityContent(state: finalState, staleDate: nil),
            dismissalPolicy: immediately ? .immediate : .after(Date().addingTimeInterval(4))
        )
    }
}

@MainActor
final class ActivityKitSyncLiveActivitySystem: SyncLiveActivitySystem {
    var activitiesEnabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    var appIsActive: Bool { UIApplication.shared.applicationState == .active }

    func runningActivities() -> [SyncLiveActivityHandle] {
        Activity<SyncActivityAttributes>.activities.map(ActivityKitSyncLiveActivity.init)
    }

    func request(
        _ attributes: SyncActivityAttributes,
        state: SyncActivityAttributes.ContentState
    ) throws -> SyncLiveActivityHandle {
        let activity = try Activity.request(
            attributes: attributes,
            content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(120))
        )
        return ActivityKitSyncLiveActivity(activity)
    }

    func withBackgroundTime(_ name: String, _ work: @MainActor () async -> Void) async {
        let assertion = BackgroundAssertion()
        assertion.identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
            MainActor.assumeIsolated { assertion.release() }
        }
        await work()
        assertion.release()
    }

    @MainActor
    private final class BackgroundAssertion {
        var identifier: UIBackgroundTaskIdentifier = .invalid

        func release() {
            guard identifier != .invalid else { return }
            UIApplication.shared.endBackgroundTask(identifier)
            identifier = .invalid
        }
    }
}
