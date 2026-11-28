#if DEBUG
import AppKit
import XCTest
@testable import Rearview

@MainActor
final class RegionInteractionAppKitTests: XCTestCase {

    func testOverlayInputPolicy() {
        XCTAssertFalse(overlayAcceptsMouseEvents(selectionModeEnabled: false, ignoresMouseEvents: true, modifiersMatch: false))
        XCTAssertTrue(overlayAcceptsMouseEvents(selectionModeEnabled: false, ignoresMouseEvents: true, modifiersMatch: true))
        XCTAssertTrue(overlayAcceptsMouseEvents(selectionModeEnabled: false, ignoresMouseEvents: false, modifiersMatch: false))
        XCTAssertTrue(overlayAcceptsMouseEvents(selectionModeEnabled: true, ignoresMouseEvents: true, modifiersMatch: false))
    }

}
#endif
