import XCTest
@testable import Rearview

final class AXYomiScaleTests: XCTestCase {
    func testFractionalSelectionAtOneTimesScaleDoesNotRejectRoundedCapture() {
        XCTAssertEqual(AXYomiAlignment.recognitionScale(pixels:CGSize(width:653,height:1308),
            selection:CGSize(width:653.9659881591797,height:1307.9319763183594),captureScale:1),1)
    }
    func testRetinaRoundingKeepsTheActualCaptureScale() {
        XCTAssertEqual(AXYomiAlignment.recognitionScale(pixels:CGSize(width:1307,height:2616),
            selection:CGSize(width:653.9659881591797,height:1307.9319763183594),captureScale:2),2)
        XCTAssertEqual(AXYomiAlignment.recognitionScale(pixels:CGSize(width:655,height:1309),
            selection:CGSize(width:654.1,height:1308.2),captureScale:1),1)
    }
    func testRealSizeMismatchAndInvalidScaleAreStillRejected() {
        let selection=CGSize(width:654,height:1308)
        for (pixels,scale) in [(CGSize(width:653,height:1250),1.0),(CGSize(width:600,height:1308),1.0),
                               (CGSize(width:654,height:1308),0.998),(CGSize(width:654,height:1308),Double.nan),
                               (CGSize.zero,1.0)] {
            XCTAssertNil(AXYomiAlignment.recognitionScale(pixels:pixels,selection:selection,captureScale:scale))
        }
        XCTAssertNil(AXYomiAlignment.recognitionScale(pixels:selection,selection:CGSize(width:CGFloat.infinity,height:1308),captureScale:1))
    }
}
