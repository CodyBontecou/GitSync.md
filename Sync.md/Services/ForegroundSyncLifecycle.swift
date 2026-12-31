import SwiftUI
import UIKit

/// Asks iOS for extra running time when the app leaves the foreground.
/// A seam so tests can drive grant and expiry without UIKit.
@MainActor
protocol ForegroundBackgroundTimeProviding: AnyObject {
    /// Begins a background-time assertion. `onExpiration` runs on the main
    /// actor when iOS is about to take the time back.
    func begin(name: String, onExpiration: @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier
    func end(_ identifier: UIBackgroundTaskIdentifier)
    var timeRemaining: TimeInterval { get }
}

@MainActor
final class SystemForegroundBackgroundTime: ForegroundBackgroundTimeProviding {
    func begin(name: String, onExpiration: @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier {
        UIApplication.shared.beginBackgroundTask(withName: name) {
            MainActor.assumeIsolated { onExpiration() }
        }
    }
    func end(_ identifier: UIBackgroundTaskIdentifier) {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
    }
    var timeRemaining: TimeInterval { UIApplication.shared.backgroundTimeRemaining }
}

/// Owns scene-driven foreground reconciliation and its cancellation lifetime.
///
/// Leaving the app does not cancel a pass that is already running: it asks iOS
/// for background time (`beginBackgroundTask`) so the pull can finish and the
/// vault is current. Only when iOS takes that time back is the pass cancelled,
/// and the assertion is held until the cancelled pass has unwound (or just
/// before iOS's deadline) so libgit2 can release its lock files.
@MainActor
final class ForegroundSyncLifecycle {
    private let runtime: PremiumRuntime
    private let backgroundTime: any ForegroundBackgroundTimeProviding
    private let scheduleAfter: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private var flight: (id: UUID, task: Task<Void, Never>)?
    private var assertion: UIBackgroundTaskIdentifier = .invalid

    init(
        runtime: PremiumRuntime,
        backgroundTime: (any ForegroundBackgroundTimeProviding)? = nil,
        scheduleAfter: @escaping @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
        }
    ) {
        self.runtime = runtime
        self.backgroundTime = backgroundTime ?? SystemForegroundBackgroundTime()
        self.scheduleAfter = scheduleAfter
    }

    func scenePhaseChanged(to phase: ScenePhase) {
        switch phase {
        case .active:
            // Back in the foreground: a pass that kept running keeps running,
            // and no longer needs borrowed time.
            endAssertion()
            if let task = flight?.task, !task.isCancelled { return }
            let previousTask = flight?.task
            let id = UUID()
            let task = Task { @MainActor [weak self, runtime] in
                // A rapid background/active transition must let the cancelled
                // pass unwind before the runtime can accept a replacement.
                if let previousTask { await previousTask.value }
                if !Task.isCancelled {
                    await runtime.reconcileForeground()
                }
                // A cancelled predecessor must not clear its successor's task.
                if self?.flight?.id == id {
                    self?.flight = nil
                    self?.endAssertion()
                }
            }
            flight = (id, task)
        case .inactive:
            // Control Center, permission prompts, and app-switcher bounces are
            // still foreground. Preserve the running pass and its task owner.
            break
        case .background:
            guard let running = flight, !running.task.isCancelled else {
                runtime.cancelForegroundReconciliation()
                runtime.applicationDidEnterBackground()
                return
            }
            runtime.applicationDidEnterBackground()
            beginAssertion()
        @unknown default:
            break
        }
    }

    private func beginAssertion() {
        guard assertion == .invalid else { return }
        let identifier = backgroundTime.begin(name: "ForegroundSync") { [weak self] in
            self?.backgroundTimeExpired()
        }
        guard identifier != .invalid else {
            // iOS refused extra time: stop cleanly rather than be frozen
            // holding lock files.
            cancelFlight()
            return
        }
        assertion = identifier
    }

    private func backgroundTimeExpired() {
        let expiring = assertion
        DebugLogger.shared.info("sync", "Background time expired; cancelling the running sync")
        SyncBackgroundExpiry.handle(
            backgroundTimeRemaining: backgroundTime.timeRemaining,
            cancel: { cancelFlight(ranOutOfTime: true) },
            end: { [weak self] in
                guard let self, self.assertion == expiring, expiring != .invalid else { return }
                self.endAssertion()
            },
            schedule: scheduleAfter
        )
    }

    private func cancelFlight(ranOutOfTime: Bool = false) {
        flight?.task.cancel()
        runtime.cancelForegroundReconciliation(ranOutOfTime: ranOutOfTime)
    }

    private func endAssertion() {
        let identifier = assertion
        guard identifier != .invalid else { return }
        assertion = .invalid
        backgroundTime.end(identifier)
    }
}
