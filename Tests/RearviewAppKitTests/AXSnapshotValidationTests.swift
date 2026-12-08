#if DEBUG
import XCTest
@testable import Rearview
@testable import NotionAXCore

final class AXSnapshotValidationTests: XCTestCase {
    func testDuplicateObservationsRejectedAndUniqueSnapshotAccepted() throws {
        let node: [String:Any] = ["id":7,"role":"AXGroup","value":"","title":""]
        // Use an existing serialized schema with optional node properties.
        let snapshot = try AXExtractionSnapshot(nodes:[node,node],selected:[],paragraphs:[],metadata:["status":"complete"])
        XCTAssertThrowsError(try AXSnapshotIdentityFailure.validate(snapshot,phase:"rendering",frameID:42)) { error in
            let failure = error as? AXSnapshotIdentityFailure
            XCTAssertEqual(failure?.frameID,42)
            XCTAssertEqual(failure?.collisions.first?.kind,"observation")
            XCTAssertEqual(failure?.collisions.first?.indices,[0,1])
        }
        let unique = try AXExtractionSnapshot(nodes:[node],selected:[],paragraphs:[],metadata:["status":"complete"])
        XCTAssertNoThrow(try AXSnapshotIdentityFailure.validate(unique,phase:"extraction",frameID:43))
    }
    func testFailureHoldUsesFiveSecondsAndCanBeResetForNewSession() {
        var hold = MirrorFailureHold()
        XCTAssertFalse(hold.isActive(at:0))
        hold.begin(at:100)
        XCTAssertTrue(hold.isActive(at:104.999))
        XCTAssertFalse(hold.isActive(at:105))
        hold.reset()
        XCTAssertFalse(hold.isActive(at:101))
    }
}
#endif
