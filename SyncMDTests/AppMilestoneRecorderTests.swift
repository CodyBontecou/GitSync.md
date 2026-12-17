import Foundation
import XCTest
@testable import Sync_md

/// Anonymous setup counts (docs/analytics/app-milestones.md).
@MainActor
final class AppMilestoneRecorderTests: XCTestCase {
    private final class SentBodies {
        var bodies: [Data] = []
        var statuses: [Int?] = []
        func next() -> Int? { statuses.isEmpty ? 204 : statuses.removeFirst() }
    }

    private func makeRecorder(
        delivery: AppMilestoneRecorder.Delivery = .production,
        version: String? = "3.0.6",
        platform: String = "ios",
        state: AppMilestoneState = AppMilestoneState(),
        region: AppMilestoneRegionRule? = .optOut,
        lookup: AppMilestoneRegionLookup? = nil,
        sent: SentBodies = SentBodies()
    ) -> (AppMilestoneRecorder, InMemoryAppMilestoneStateStore) {
        let store = InMemoryAppMilestoneStateStore(state)
        let recorder = AppMilestoneRecorder(
            delivery: delivery,
            version: version,
            platform: platform,
            store: store,
            sender: { body in
                sent.bodies.append(body)
                return sent.next()
            },
            regionLookup: lookup,
            regionOverride: lookup == nil ? region : nil
        )
        return (recorder, store)
    }

    // MARK: Consent

    func testConsentBasisForEveryRegionAndChoice() {
        let rules: [AppMilestoneRegionRule?] = [.optOut, .optIn, nil]
        for rule in rules {
            XCTAssertEqual(AppMilestoneConsent.basis(rule: rule, choice: .allowed), "explicit")
            XCTAssertNil(AppMilestoneConsent.basis(rule: rule, choice: .declined))
        }
        XCTAssertEqual(AppMilestoneConsent.basis(rule: .optOut, choice: .undecided), "default")
        XCTAssertNil(AppMilestoneConsent.basis(rule: .optIn, choice: .undecided))
        // An unknown region (failed lookup) is opt-in.
        XCTAssertNil(AppMilestoneConsent.basis(rule: nil, choice: .undecided))
    }

    func testWelcomePresentation() {
        XCTAssertEqual(AppMilestoneConsent.welcome(rule: .optOut, regionResolved: true, choice: .undecided), .notice)
        XCTAssertEqual(AppMilestoneConsent.welcome(rule: .optIn, regionResolved: true, choice: .undecided), .prompt)
        XCTAssertEqual(AppMilestoneConsent.welcome(rule: nil, regionResolved: true, choice: .undecided), .prompt)
        XCTAssertEqual(AppMilestoneConsent.welcome(rule: nil, regionResolved: false, choice: .undecided), .none)
        XCTAssertEqual(AppMilestoneConsent.welcome(rule: .optIn, regionResolved: true, choice: .allowed), .none)
        XCTAssertEqual(AppMilestoneConsent.welcome(rule: .optOut, regionResolved: true, choice: .declined), .none)
    }

    func testRegionResponseParsing() {
        XCTAssertEqual(AppMilestoneRegionRule.parse(Data(#"{"rule":"opt-in"}"#.utf8)), .optIn)
        XCTAssertEqual(AppMilestoneRegionRule.parse(Data(#"{"rule":"opt-out"}"#.utf8)), .optOut)
        XCTAssertNil(AppMilestoneRegionRule.parse(Data(#"{"rule":"maybe"}"#.utf8)))
        XCTAssertNil(AppMilestoneRegionRule.parse(Data("not json".utf8)))
    }

    func testRegionOverrideLaunchArgument() {
        XCTAssertEqual(AppMilestoneRecorder.regionOverride(arguments: ["app", "-UITEST_ANALYTICS_REGION", "opt-in"]), .optIn)
        XCTAssertEqual(AppMilestoneRecorder.regionOverride(arguments: ["app", "-UITEST_ANALYTICS_REGION", "opt-out"]), .optOut)
        XCTAssertNil(AppMilestoneRecorder.regionOverride(arguments: ["app", "-UITEST_ANALYTICS_REGION", "eu"]))
        XCTAssertNil(AppMilestoneRecorder.regionOverride(arguments: ["app", "-UITEST_ANALYTICS_REGION"]))
        XCTAssertNil(AppMilestoneRecorder.regionOverride(arguments: ["app"]))
    }

    func testOptInRegionRecordsNothingUntilAllow() async {
        let sent = SentBodies()
        let (recorder, _) = makeRecorder(region: .optIn, sent: sent)
        XCTAssertFalse(recorder.isSharing)
        XCTAssertEqual(recorder.welcomePresentation, .prompt)
        recorder.record(.onboardingStep, "welcome")
        XCTAssertTrue(recorder.pendingEvents.isEmpty)
        XCTAssertTrue(recorder.recordedKeys.isEmpty)
        await recorder.flush()
        XCTAssertTrue(sent.bodies.isEmpty)

        recorder.allow()
        XCTAssertEqual(recorder.consentBasis, "explicit")
        XCTAssertEqual(recorder.welcomePresentation, .none)
        recorder.record(.onboardingStep, "other_ways")
        XCTAssertEqual(recorder.pendingEvents, [AppMilestoneEvent(.onboardingStep, "other_ways")])
        await recorder.flush()
        XCTAssertEqual(sent.bodies.count, 1)
        let payload = try? JSONDecoder().decode(AppMilestonePayload.self, from: sent.bodies[0])
        XCTAssertEqual(payload?.consent, "explicit")
    }

    func testOptInNoThanksKeepsSharingOff() {
        let (recorder, store) = makeRecorder(region: .optIn)
        recorder.decline()
        XCTAssertEqual(recorder.welcomePresentation, .none)
        recorder.record(.onboardingStep, "welcome")
        XCTAssertTrue(recorder.pendingEvents.isEmpty)
        XCTAssertEqual(store.state.choice, .declined)
    }

    func testDeclineClearsQueueAndStopsRecording() {
        let (recorder, store) = makeRecorder(region: .optOut)
        XCTAssertEqual(recorder.welcomePresentation, .notice)
        recorder.record(.onboardingStep, "welcome")
        XCTAssertEqual(recorder.pendingEvents.count, 1)
        recorder.setSharing(false)
        XCTAssertTrue(recorder.pendingEvents.isEmpty)
        XCTAssertEqual(store.state.choice, .declined)
        XCTAssertTrue(store.state.queue.isEmpty)
        recorder.record(.onboardingStep, "token")
        XCTAssertTrue(recorder.pendingEvents.isEmpty)
        // Turning it back on in Settings is an explicit choice.
        recorder.setSharing(true)
        XCTAssertEqual(recorder.consentBasis, "explicit")
    }

    func testMilestonesReachedDuringRegionLookupFollowTheAnswer() async {
        let (optOut, _) = makeRecorder(lookup: { .optOut })
        optOut.record(.onboardingStep, "welcome")
        XCTAssertTrue(optOut.pendingEvents.isEmpty)
        await optOut.resolveRegionIfNeeded()
        XCTAssertEqual(optOut.pendingEvents, [AppMilestoneEvent(.onboardingStep, "welcome")])

        let (failed, store) = makeRecorder(lookup: { nil })
        failed.record(.onboardingStep, "welcome")
        await failed.resolveRegionIfNeeded()
        XCTAssertTrue(failed.pendingEvents.isEmpty)
        XCTAssertEqual(failed.welcomePresentation, .prompt)
        // A failed lookup is not cached, so the next launch asks again.
        XCTAssertNil(store.state.regionRule)
    }

    func testSuccessfulRegionLookupIsCached() async {
        let (recorder, store) = makeRecorder(lookup: { .optIn })
        await recorder.resolveRegionIfNeeded()
        XCTAssertEqual(store.state.regionRule, .optIn)
        let reloaded = AppMilestoneRecorder(delivery: .production, version: "3.0", store: store,
                                            regionLookup: { XCTFail("asked again"); return nil })
        await reloaded.resolveRegionIfNeeded()
        XCTAssertEqual(reloaded.regionRule, .optIn)
    }

    // MARK: Once per install and queue

    func testEachPairIsRecordedOncePerInstall() async {
        let sent = SentBodies()
        let (recorder, store) = makeRecorder(sent: sent)
        recorder.record(.githubSignIn, "failed")
        recorder.record(.githubSignIn, "failed")
        recorder.record(.githubSignIn, "succeeded")
        XCTAssertEqual(recorder.pendingEvents.count, 2)
        await recorder.flush()
        XCTAssertTrue(recorder.pendingEvents.isEmpty)

        recorder.record(.githubSignIn, "failed")
        XCTAssertTrue(recorder.pendingEvents.isEmpty)
        // A new launch reads the same install state.
        let relaunched = AppMilestoneRecorder(delivery: .production, version: "3.0.6", store: store, regionOverride: .optOut)
        relaunched.record(.githubSignIn, "failed")
        XCTAssertTrue(relaunched.pendingEvents.isEmpty)
        XCTAssertEqual(store.state.recorded, ["github_sign_in|failed", "github_sign_in|succeeded"])
    }

    func testQueueIsCappedAtFifty() {
        var state = AppMilestoneState()
        state.queue = (0..<AppMilestoneRecorder.queueLimit).map { AppMilestoneEvent(name: "synthetic", label: "\($0)") }
        let (recorder, _) = makeRecorder(state: state)
        recorder.record(.firstRepo, "cloned")
        XCTAssertEqual(recorder.pendingEvents.count, 50)
        // Not marked as recorded, so it can still be counted once the queue drains.
        XCTAssertFalse(recorder.recordedKeys.contains("first_repo|cloned"))
    }

    // MARK: Delivery

    func testPayloadHasExactlyTheContractKeys() async throws {
        let sent = SentBodies()
        let (recorder, _) = makeRecorder(version: "3.0", sent: sent)
        recorder.record(.onboardingStep, "save_location")
        recorder.record(.paywallTap, "lifetime")
        await recorder.flush()

        let body = try XCTUnwrap(sent.bodies.first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["consent", "platform", "version", "events"])
        XCTAssertEqual(json["consent"] as? String, "default")
        XCTAssertEqual(json["platform"] as? String, "ios")
        XCTAssertEqual(json["version"] as? String, "3.0")
        let events = try XCTUnwrap(json["events"] as? [[String: Any]])
        XCTAssertEqual(events.count, 2)
        for event in events { XCTAssertEqual(Set(event.keys), ["name", "label"]) }
        XCTAssertEqual(events[0]["name"] as? String, "onboarding_step")
        XCTAssertEqual(events[0]["label"] as? String, "save_location")
        XCTAssertEqual(events[1]["name"] as? String, "paywall_tap")
        XCTAssertEqual(events[1]["label"] as? String, "lifetime")
        XCTAssertLessThanOrEqual(body.count, 4000)
    }

    func testMacPlatform() async throws {
        XCTAssertEqual(AppMilestoneLabels.platform(isiOSAppOnMac: true), "macos")
        XCTAssertEqual(AppMilestoneLabels.platform(isiOSAppOnMac: false), "ios")
        let sent = SentBodies()
        let (recorder, _) = makeRecorder(platform: "macos", sent: sent)
        recorder.record(.onboardingStep, "welcome")
        await recorder.flush()
        let payload = try JSONDecoder().decode(AppMilestonePayload.self, from: try XCTUnwrap(sent.bodies.first))
        XCTAssertEqual(payload.platform, "macos")
    }

    func testResponseHandling() async {
        let sent = SentBodies()
        let (recorder, _) = makeRecorder(sent: sent)
        recorder.record(.onboardingStep, "welcome")

        sent.statuses = [500]
        await recorder.flush()
        XCTAssertEqual(recorder.pendingEvents.count, 1, "server error keeps the queue")

        sent.statuses = [nil]
        await recorder.flush()
        XCTAssertEqual(recorder.pendingEvents.count, 1, "no response keeps the queue")

        sent.statuses = [400]
        await recorder.flush()
        XCTAssertTrue(recorder.pendingEvents.isEmpty, "400 drops the batch")

        recorder.record(.onboardingStep, "token")
        sent.statuses = [204]
        await recorder.flush()
        XCTAssertTrue(recorder.pendingEvents.isEmpty, "204 clears the batch")
        XCTAssertEqual(sent.bodies.count, 4)
    }

    func testBatchesHoldAtMostTwentyEvents() async throws {
        var state = AppMilestoneState()
        state.queue = (0..<25).map { AppMilestoneEvent(name: "synthetic", label: "\($0)") }
        let sent = SentBodies()
        let (recorder, _) = makeRecorder(state: state, sent: sent)
        await recorder.flush()
        XCTAssertEqual(sent.bodies.count, 2)
        let first = try JSONDecoder().decode(AppMilestonePayload.self, from: sent.bodies[0])
        let second = try JSONDecoder().decode(AppMilestonePayload.self, from: sent.bodies[1])
        XCTAssertEqual(first.events.count, 20)
        XCTAssertEqual(second.events.count, 5)
        XCTAssertTrue(recorder.pendingEvents.isEmpty)
    }

    func testFailedBatchStopsTheFlush() async {
        var state = AppMilestoneState()
        state.queue = (0..<25).map { AppMilestoneEvent(name: "synthetic", label: "\($0)") }
        let sent = SentBodies()
        sent.statuses = [503]
        let (recorder, _) = makeRecorder(state: state, sent: sent)
        await recorder.flush()
        XCTAssertEqual(sent.bodies.count, 1, "no retry loop")
        XCTAssertEqual(recorder.pendingEvents.count, 25)
    }

    func testSuffixedVersionIsNeverSent() async {
        let sent = SentBodies()
        let (recorder, _) = makeRecorder(version: "3.0.6-e2e", sent: sent)
        recorder.record(.onboardingStep, "welcome")
        await recorder.flush()
        XCTAssertTrue(sent.bodies.isEmpty)
        XCTAssertTrue(recorder.pendingEvents.isEmpty)
    }

    func testLogOnlyDeliveryNeverCallsTheSender() async {
        let sent = SentBodies()
        let (recorder, _) = makeRecorder(delivery: .logOnly, sent: sent)
        recorder.record(.onboardingStep, "welcome")
        await recorder.flush()
        XCTAssertTrue(sent.bodies.isEmpty)
        XCTAssertEqual(recorder.lastLoggedPayload?.events, [AppMilestoneEvent(.onboardingStep, "welcome")])
        XCTAssertEqual(recorder.lastLoggedPayload?.consent, "default")
        XCTAssertTrue(recorder.pendingEvents.isEmpty)
    }

    func testDisabledDeliveryRecordsNothing() async {
        let sent = SentBodies()
        let (recorder, store) = makeRecorder(delivery: .disabled, sent: sent)
        recorder.record(.onboardingStep, "welcome")
        recorder.allow()
        await recorder.flush()
        XCTAssertTrue(sent.bodies.isEmpty)
        XCTAssertEqual(store.state, AppMilestoneState())
        XCTAssertEqual(recorder.welcomePresentation, .none)
    }

    func testUnitTestProcessRecorderIsDisabled() {
        // This process runs under XCTest, so the shared recorder never records.
        XCTAssertEqual(AppMilestoneRecorder.shared.delivery, .disabled)
    }

    func testVersionFilter() {
        XCTAssertEqual(AppMilestoneLabels.sendableVersion("3.0"), "3.0")
        XCTAssertEqual(AppMilestoneLabels.sendableVersion("3.0.6"), "3.0.6")
        XCTAssertEqual(AppMilestoneLabels.sendableVersion("100.200.300"), "100.200.300")
        for bad in ["3", "3.0.6.1", "3.0-e2e", "3.0.6-debug", "v3.0", "1000.1", "3.0 ", "", "3..0"] {
            XCTAssertNil(AppMilestoneLabels.sendableVersion(bad), bad)
        }
        XCTAssertNil(AppMilestoneLabels.sendableVersion(nil))
    }

    // MARK: Storage and cleanup

    func testFileStoreRoundTripsAndIsExcludedFromBackup() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppMilestoneTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileAppMilestoneStateStore(directory: directory)
        XCTAssertEqual(store.load(), AppMilestoneState())

        var state = AppMilestoneState()
        state.regionRule = .optOut
        state.choice = .allowed
        state.recorded = ["first_repo|cloned"]
        state.queue = [AppMilestoneEvent(.firstRepo, "cloned")]
        store.save(state)
        XCTAssertEqual(FileAppMilestoneStateStore(directory: directory).load(), state)

        let values = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
        let fileValues = try store.fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(fileValues.isExcludedFromBackup, true)
    }

    func testRetiredOnboardingAnalyticsStateIsDeleted() throws {
        let suiteName = "retired-analytics-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("11111111-1111-4111-8111-111111111111", forKey: "onboarding.analytics.install_id.v1")
        defaults.set(Data("[]".utf8), forKey: "onboarding.analytics.queue.v1")
        defaults.set(true, forKey: "hasCompletedOnboarding")

        RetiredAnalyticsCleanup.run(defaults: defaults)

        XCTAssertNil(defaults.object(forKey: "onboarding.analytics.install_id.v1"))
        XCTAssertNil(defaults.object(forKey: "onboarding.analytics.queue.v1"))
        XCTAssertEqual(defaults.bool(forKey: "hasCompletedOnboarding"), true, "other settings stay")
    }

    // MARK: Contract and label mappings

    /// The server allowlist is copied from docs/analytics/app-milestones.md;
    /// this pins the app's table to it.
    func testContractTable() {
        let expected: [String: Set<String>] = [
            "onboarding_step": ["welcome", "other_ways", "token", "save_location"],
            "github_sign_in": ["succeeded", "cancelled", "failed"],
            "token_sign_in": ["succeeded", "failed"],
            "onboarding_done": ["github", "token", "no_github", "demo"],
            "save_location": ["default", "custom"],
            "first_repo": ["cloned", "linked"],
            "first_sync": ["pull", "push"],
            "paywall_view": ["vault_check", "discover_repos", "suggested_repo", "publish_folder", "link_local_repo", "other"],
            "paywall_price": ["loaded", "unavailable"],
            "paywall_tap": ["lifetime"],
            "purchase_done": ["lifetime", "restored"],
            "purchase_issue": ["cancelled", "pending", "failed", "restore_not_found"],
        ]
        let actual = Dictionary(uniqueKeysWithValues: AppMilestoneName.allCases.map { ($0.rawValue, $0.allowedLabels) })
        XCTAssertEqual(actual, expected)
        for (name, labels) in expected {
            XCTAssertNotNil(name.range(of: #"^[a-z][a-z0-9_]{0,39}$"#, options: .regularExpression), name)
            for label in labels {
                XCTAssertNotNil(label.range(of: #"^[a-z0-9_]{0,40}$"#, options: .regularExpression), label)
            }
        }
    }

    func testUnknownPairsAreNotAllowed() {
        XCTAssertTrue(AppMilestoneEvent(.paywallTap, "lifetime").isAllowed)
        XCTAssertFalse(AppMilestoneEvent(.paywallTap, "").isAllowed)
        XCTAssertFalse(AppMilestoneEvent(.onboardingStep, "demo").isAllowed)
        XCTAssertFalse(AppMilestoneEvent(name: "install", label: "").isAllowed)
    }

    func testStepAndRouteLabelsAreAllowed() {
        for step in [AppMilestoneStep.welcome, .otherWays, .token, .saveLocation] {
            XCTAssertTrue(AppMilestoneEvent(.onboardingStep, step.rawValue).isAllowed, step.rawValue)
        }
        for route in [AppMilestoneSignInRoute.github, .token, .noGitHub, .demo] {
            XCTAssertTrue(AppMilestoneEvent(.onboardingDone, route.rawValue).isAllowed, route.rawValue)
        }
    }

    func testUnlockSheetContextLabels() {
        let expected: [UnlockSheetContext: String] = [
            .vaultCheck: "vault_check",
            .discoverRepos: "discover_repos",
            .suggestedRepo: "suggested_repo",
            .publishFolder: "publish_folder",
            .linkLocalRepo: "link_local_repo",
        ]
        XCTAssertEqual(Set(expected.keys), Set(UnlockSheetContext.allCases))
        for (context, label) in expected {
            XCTAssertEqual(context.rawValue, label)
            XCTAssertTrue(AppMilestoneEvent(.paywallView, label).isAllowed)
        }
    }

    func testGitHubSignInLabels() {
        XCTAssertEqual(AppMilestoneLabels.githubSignIn(.signedIn), "succeeded")
        // Closing the GitHub sheet is counted apart from real failures.
        XCTAssertEqual(AppMilestoneLabels.githubSignIn(.cancelled), "cancelled")
        XCTAssertEqual(AppMilestoneLabels.githubSignIn(.failed(message: "offline")), "failed")
    }

    func testPurchaseLabels() {
        func pair(_ outcome: AppUnlock.PurchaseOutcome) -> String {
            let (name, label) = AppMilestoneLabels.purchase(outcome)
            XCTAssertTrue(AppMilestoneEvent(name, label).isAllowed)
            return "\(name.rawValue)|\(label)"
        }
        XCTAssertEqual(pair(.unlocked), "purchase_done|lifetime")
        XCTAssertEqual(pair(.pending), "purchase_issue|pending")
        XCTAssertEqual(pair(.cancelled), "purchase_issue|cancelled")
        XCTAssertEqual(pair(.failed("x")), "purchase_issue|failed")
        XCTAssertEqual(AppMilestoneLabels.restore(.unlocked).1, "restored")
        XCTAssertEqual(AppMilestoneLabels.restore(.unlocked).0, .purchaseDone)
        XCTAssertEqual(AppMilestoneLabels.restore(.nothingFound).1, "restore_not_found")
        XCTAssertEqual(AppMilestoneLabels.restore(.nothingFound).0, .purchaseIssue)
        XCTAssertEqual(AppMilestoneLabels.restore(.failed("offline")).1, "failed")
        XCTAssertEqual(AppMilestoneLabels.restore(.failed("offline")).0, .purchaseIssue)
    }
}
