import XCTest
import NotionAXCore
@testable import Rearview

final class SessionFailureTests: XCTestCase {
    @MainActor func testPermissionActionUsesCorrectSettingsPane() {
        let ax = SessionFailure.make(AXExtractionError.permissionDenied, stage: .ax)
        let capture = SessionFailure.make(TranslatorError.screenPermission, stage: .capture)
        XCTAssertTrue(ax.settingsURL?.absoluteString.contains("Privacy_Accessibility") == true)
        XCTAssertTrue(capture.settingsURL?.absoluteString.contains("Privacy_ScreenCapture") == true)
        XCTAssertNil(SessionFailure.make(AXExtractionError.windowChanged, stage: .ax).settingsURL)
    }

    func testPermissionClassificationAndDeduplication() {
        let permission = SessionFailure.make(AXExtractionError.permissionDenied, stage: .ax)
        XCTAssertEqual(permission.permission, .accessibility)
        XCTAssertEqual(SessionFailure.make(TranslatorError.screenPermission, stage: .capture).permission, .screenCapture)
        XCTAssertNil(SessionFailure.make(AXExtractionError.windowMappingFailed, stage: .ax).permission)
        var notices = SessionFailureDeduplicator()
        XCTAssertTrue(notices.shouldPresent(permission, userInitiated: false))
        XCTAssertFalse(notices.shouldPresent(permission, userInitiated: false))
        XCTAssertTrue(notices.shouldPresent(permission, userInitiated: true))
        notices.succeeded(.ocr)
        XCTAssertFalse(notices.shouldPresent(permission, userInitiated: false))
        notices.succeeded(.ax)
        XCTAssertTrue(notices.shouldPresent(permission, userInitiated: false))
        notices.reset()
        XCTAssertTrue(notices.shouldPresent(permission, userInitiated: false))
    }
}
