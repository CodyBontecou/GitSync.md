import Foundation
import XCTest
@testable import Sync_md

/// Onboarding analytics count offline sign-in errors apart from GitHub or
/// callback failures, and a closed sheet is never a failure.
final class GitHubSignInResultTests: XCTestCase {
    func testOfflineErrorsAreNetworkUnavailable() {
        for code: URLError.Code in [.notConnectedToInternet, .timedOut, .networkConnectionLost, .cannotFindHost] {
            XCTAssertEqual(GitHubSignInResult.category(for: URLError(code)), .networkUnavailable, "\(code)")
        }
    }

    func testBridgedNSURLErrorIsNetworkUnavailable() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertEqual(GitHubSignInResult.category(for: error), .networkUnavailable)
    }

    func testOAuthAndServerErrorsAreAuthFailed() {
        XCTAssertEqual(GitHubSignInResult.category(for: OAuthError.stateMismatch), .authFailed)
        XCTAssertEqual(GitHubSignInResult.category(for: OAuthError.noToken), .authFailed)
        XCTAssertEqual(GitHubSignInResult.category(for: URLError(.badServerResponse)), .authFailed)
    }

    func testCancelledOutcomeIsSentAsCancelled() {
        XCTAssertEqual(OnboardingAnalyticsAuthOutcome.cancelled.rawValue, "cancelled")
    }
}
