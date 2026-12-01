import Foundation
import XCTest
@testable import Sync_md

/// Issue #198: Live Activities piled up on the Lock Screen.
@MainActor
final class SyncLiveActivityControllerTests: XCTestCase {
    private var system: FakeLiveActivitySystem!
    private var controller: SyncLiveActivityController!

    override func setUp() async throws {
        system = FakeLiveActivitySystem()
        controller = SyncLiveActivityController(system: system, startDelay: .zero)
    }

    private func makeActivity(_ kind: SyncActivityKind = .pull) -> SyncActivity {
        SyncActivity(repoID: UUID(), kind: kind, vaultName: "Vault", branch: "main", host: "GitHub", commitsAhead: 0)
    }

    private func finished(_ activity: SyncActivity, success: Bool) -> SyncActivity {
        var copy = activity
        copy.finish(success: success)
        return copy
    }

    func testFinishedSyncEndsItsActivityInsideBackgroundTime() async {
        let sync = makeActivity()
        controller.scheduleStart(for: sync)
        await controller.waitUntilIdle()
        XCTAssertEqual(system.running.count, 1)

        controller.end(with: finished(sync, success: true))
        await controller.waitUntilIdle()

        XCTAssertTrue(system.running.isEmpty)
        XCTAssertEqual(system.ends.count, 1)
        XCTAssertTrue(system.ends[0].insideBackgroundTime, "end must not race app suspension")
        XCTAssertFalse(system.ends[0].immediately)
        XCTAssertEqual(system.ends[0].state?.finished, true)
    }

    func testFailedAndCancelledSyncsEndTheirActivity() async {
        for kind in [SyncActivityKind.push, .sync] {
            let sync = makeActivity(kind)
            controller.scheduleStart(for: sync)
            await controller.waitUntilIdle()
            XCTAssertEqual(system.running.count, 1)
            controller.end(with: finished(sync, success: false))
            await controller.waitUntilIdle()
            XCTAssertTrue(system.running.isEmpty, "\(kind) left an activity running")
        }
    }

    func testOperationFinishingBeforeTheDelayNeverStartsOne() async {
        controller = SyncLiveActivityController(system: system, startDelay: .seconds(60))
        let sync = makeActivity()
        controller.scheduleStart(for: sync)
        controller.end(with: finished(sync, success: false))
        await controller.waitUntilIdle()
        XCTAssertEqual(system.requestCount, 0)
    }

    func testTenSyncsInARowLeaveAtMostOneAndNoneAtTheEnd() async {
        for index in 0..<10 {
            let sync = makeActivity()
            controller.scheduleStart(for: sync)
            await controller.waitUntilIdle()
            XCTAssertLessThanOrEqual(system.running.count, 1)
            // Some syncs are superseded without ever reporting their end,
            // as when a second operation starts while the first unwinds.
            if index.isMultiple(of: 3) { continue }
            controller.end(with: finished(sync, success: index.isMultiple(of: 2)))
            await controller.waitUntilIdle()
            XCTAssertLessThanOrEqual(system.running.count, 1)
        }
        // The last iteration (index 9) is a superseded one; finish one more.
        let last = makeActivity()
        controller.scheduleStart(for: last)
        await controller.waitUntilIdle()
        controller.end(with: finished(last, success: true))
        await controller.waitUntilIdle()
        XCTAssertTrue(system.running.isEmpty)
        XCTAssertEqual(system.requestCount, 11)
    }

    func testLeftoversFromAnEarlierProcessAreEndedImmediately() async {
        system.addLeftover()
        system.addLeftover()

        controller.endOrphanedActivities()
        await controller.waitUntilIdle()

        XCTAssertTrue(system.running.isEmpty)
        XCTAssertEqual(system.ends.count, 2)
        XCTAssertTrue(system.ends.allSatisfy { $0.immediately && $0.insideBackgroundTime })
    }

    func testStartingClearsLeftoversSoOnlyOneRemains() async {
        system.addLeftover()
        system.addLeftover()
        system.addLeftover()

        let sync = makeActivity()
        controller.scheduleStart(for: sync)
        await controller.waitUntilIdle()

        XCTAssertEqual(system.running.count, 1)
        XCTAssertEqual(system.running.first?.id, "request-1")
    }

    func testOrphanCleanupKeepsTheActivityOfTheRunningSync() async {
        let sync = makeActivity()
        controller.scheduleStart(for: sync)
        await controller.waitUntilIdle()
        system.addLeftover()

        controller.endOrphanedActivities()
        await controller.waitUntilIdle()

        XCTAssertEqual(system.running.map(\.id), ["request-1"])
    }

    func testNoActivityStartsWhileTheAppIsInTheBackground() async {
        system.appIsActive = false
        controller.scheduleStart(for: makeActivity())
        await controller.waitUntilIdle()
        XCTAssertEqual(system.requestCount, 0)
    }

    func testNoActivityStartsWhenLiveActivitiesAreDisabled() async {
        system.activitiesEnabled = false
        controller.scheduleStart(for: makeActivity())
        await controller.waitUntilIdle()
        XCTAssertEqual(system.requestCount, 0)
    }
}

@MainActor
private final class FakeLiveActivity: SyncLiveActivityHandle {
    let id: String
    weak var system: FakeLiveActivitySystem?

    init(id: String, system: FakeLiveActivitySystem) {
        self.id = id
        self.system = system
    }

    func update(_ state: SyncActivityAttributes.ContentState) async {}

    func end(_ state: SyncActivityAttributes.ContentState?, immediately: Bool) async {
        await Task.yield()
        system?.recordEnd(of: self, state: state, immediately: immediately)
    }
}

@MainActor
private final class FakeLiveActivitySystem: SyncLiveActivitySystem {
    struct EndRecord {
        let id: String
        let state: SyncActivityAttributes.ContentState?
        let immediately: Bool
        let insideBackgroundTime: Bool
    }

    var activitiesEnabled = true
    var appIsActive = true
    private(set) var running: [FakeLiveActivity] = []
    private(set) var ends: [EndRecord] = []
    private(set) var requestCount = 0
    private var leftoverCount = 0
    private var backgroundTime = 0

    func addLeftover() {
        leftoverCount += 1
        running.append(FakeLiveActivity(id: "leftover-\(leftoverCount)", system: self))
    }

    func recordEnd(of handle: FakeLiveActivity, state: SyncActivityAttributes.ContentState?, immediately: Bool) {
        running.removeAll { $0 === handle }
        ends.append(EndRecord(id: handle.id, state: state, immediately: immediately, insideBackgroundTime: backgroundTime > 0))
    }

    func runningActivities() -> [SyncLiveActivityHandle] { running }

    func request(
        _ attributes: SyncActivityAttributes,
        state: SyncActivityAttributes.ContentState
    ) throws -> SyncLiveActivityHandle {
        requestCount += 1
        let handle = FakeLiveActivity(id: "request-\(requestCount)", system: self)
        running.append(handle)
        return handle
    }

    func withBackgroundTime(_ name: String, _ work: @MainActor () async -> Void) async {
        backgroundTime += 1
        await work()
        backgroundTime -= 1
    }
}
