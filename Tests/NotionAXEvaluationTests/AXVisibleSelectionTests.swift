import XCTest
import ApplicationServices
@testable import NotionAXCore

final class AXVisibleSelectionTests: XCTestCase {
    func testOnlySearchableOffscreenElementsAreExcluded() {
        XCTAssertTrue(AXVisibleSelection.excludes(discovered:true,visible:false))
        XCTAssertFalse(AXVisibleSelection.excludes(discovered:true,visible:true))
        XCTAssertFalse(AXVisibleSelection.excludes(discovered:false,visible:false))
        XCTAssertFalse(AXVisibleSelection.excludes(discovered:false,visible:true))
    }
    func testMembershipUsesAXIdentity() {
        let first = AXUIElementCreateApplication(123)
        let same = AXUIElementCreateApplication(123)
        let other = AXUIElementCreateApplication(456)
        let membership = AXElementMembership([first])
        XCTAssertTrue(membership.contains(same))
        XCTAssertFalse(membership.contains(other))
    }

    func testOnlyFirstMissQueriesWholeWebArea() {
        let visible = AXUIElementCreateApplication(101)
        let hidden = AXUIElementCreateApplication(102)
        let native = AXUIElementCreateApplication(103)
        var searches = 0
        func all() -> [AXUIElement] {
            searches += 1
            return [visible, hidden]
        }
        let root = AXVisibilityIndex(visible: [visible])
        let match = root.match(AXUIElementCreateApplication(101), searchAll: all)
        XCTAssertTrue(match.visible)
        XCTAssertFalse(match.excluded)
        XCTAssertNil(match.discovered)
        XCTAssertEqual(searches, 0)
        XCTAssertTrue(root.match(hidden, searchAll: all).excluded)
        XCTAssertFalse(root.match(native, searchAll: all).excluded)
        XCTAssertEqual(root.match(visible, searchAll: all).discovered, true)
        XCTAssertEqual(searches, 1)
        let laterRoot = AXVisibilityIndex(visible: [hidden])
        XCTAssertFalse(laterRoot.match(hidden, searchAll: all).excluded)
        XCTAssertTrue(laterRoot.match(visible, searchAll: all).excluded)
        XCTAssertEqual(searches, 2)
    }

    func testFailedSearchIsNeverTreatedAsAnEmptyResult() {
        let root = AXVisibilityIndex(visible: [])
        let item = AXUIElementCreateApplication(123)
        XCTAssertThrowsError(try root.match(item) { throw AXReadinessError.visibilitySearchUnavailable(-25204) })
        XCTAssertTrue(root.match(item) { [item] }.excluded)
        let diagnostics = AXVisibilityIndex(visible: [], all: [])
        XCTAssertFalse(diagnostics.match(item) { XCTFail("Unexpected second search"); return [] }.excluded)
    }
}
