import SwiftUI
import XCTest
@testable import Sync_md

/// Opening Vault settings overflowed the iPhone's 1 MB main-thread stack in debug
/// builds, because each modifier on the screen copies the whole view value. The
/// simulator's main thread has a larger stack and hides the crash, so check the size.
final class SettingsViewSizeTests: XCTestCase {
    @MainActor
    func testVaultSettingsBodyStaysSmallEnoughForTheMainThreadStack() {
        let size = MemoryLayout<SettingsView.Body>.size
        XCTAssertLessThan(size, 8 * 1024, "SettingsView.body is \(size) bytes; box its large subviews")
    }
}
