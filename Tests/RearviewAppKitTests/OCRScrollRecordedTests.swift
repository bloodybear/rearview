#if DEBUG
import CoreGraphics
import ImageIO
import XCTest
@testable import Rearview

final class OCRScrollRecordedTests: XCTestCase {
    /// Opt-in saved-image replay: no windows, live capture, AX calls or user input.
    func testSavedImagesProduceValidatedScrollPlan() throws {
        let env = ProcessInfo.processInfo.environment
        guard let previousPath = env["REARVIEW_SCROLL_PREVIOUS"],
              let currentPath = env["REARVIEW_SCROLL_CURRENT"],
              let expected = env["REARVIEW_SCROLL_DELTA"].flatMap(Int.init) else {
            throw XCTSkip("Provide saved images and expected displacement for offline replay")
        }
        func load(_ path: String, frame: UInt64) throws -> FrameComparisonImage {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            return try XCTUnwrap(FrameComparisonImage.make(image, frameID: frame, divisor: 1))
        }
        let previous = try load(previousPath, frame: 1)
        let current = try load(currentPath, frame: 2)
        let plan = try XCTUnwrap(OCRScrollPlan.make(previous: previous, current: current,
            coarsePrevious: nil, coarseCurrent: nil))
        XCTAssertEqual(plan.geometry.deltaY, expected)
        XCTAssertFalse(plan.dirty.isEmpty, "Newly exposed strip must still be collected")
    }
}
#endif
