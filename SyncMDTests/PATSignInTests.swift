import XCTest
@testable import Sync_md

@MainActor
final class PATSignInTests: XCTestCase {
    /// A rejected token comes back as `.failed` for the token sheet to show
    /// inline, without the global alert and without signing anyone in.
    func testRejectedTokenFailsInlineWithoutAlert() async {
        let state = AppState(loadPersistedState: false)
        let result = await state.signInWithPAT(token: "invalid-token", showsErrorAlert: false)
        guard case .failed(let message) = result else {
            return XCTFail("expected .failed, got \(result)")
        }
        XCTAssertTrue(message.hasPrefix("Invalid token"))
        XCTAssertFalse(state.isSignedIn)
        XCTAssertFalse(state.showError)
    }

    func testReauthenticateWithRejectedTokenKeepsSyncPaused() async {
        let state = AppState(loadPersistedState: false)
        let result = await state.reauthenticateWithPAT(token: "  invalid-token \n")
        XCTAssertNotEqual(result, .signedIn)
        XCTAssertFalse(state.isSignedIn)
    }
}
