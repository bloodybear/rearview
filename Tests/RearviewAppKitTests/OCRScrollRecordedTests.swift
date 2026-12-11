#if DEBUG
import CoreGraphics
import ImageIO
import Vision
import XCTest
@testable import Rearview

final class OCRScrollRecordedTests: XCTestCase {
    func testCompareRegistrationOnSavedScrolls() throws {
        guard let path = ProcessInfo.processInfo.environment["REARVIEW_SCROLL_PAIRS"] else {
            throw XCTSkip("Provide saved before and after image pairs")
        }
        let root = URL(fileURLWithPath: path)
        let names = try FileManager.default.contentsOfDirectory(atPath: path)
            .filter { $0.hasSuffix("-before.png") }.sorted()
        XCTAssertFalse(names.isEmpty)
        func load(_ name: String) throws -> CGImage {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(root.appendingPathComponent(name) as CFURL, nil))
            return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        }
        for name in names {
            let before = try load(name)
            let after = try load(name.replacingOccurrences(of: "-before.png", with: "-after.png"))
            let old = try XCTUnwrap(FrameComparisonImage.make(before, frameID: 1, divisor: 1, quality: .none))
            let new = try XCTUnwrap(FrameComparisonImage.make(after, frameID: 2, divisor: 1, quality: .none))
            let coarseOld = FrameComparisonImage.make(before, frameID: 1, divisor: FrameComparisonProfile.divisor)
            let coarseNew = FrameComparisonImage.make(after, frameID: 2, divisor: FrameComparisonProfile.divisor)
            let request = VNTranslationalImageRegistrationRequest(targetedCGImage: before)
            try VNImageRequestHandler(cgImage: after).perform([request])
            let hint = request.results?.first.map { Int((-$0.alignmentTransform.ty).rounded()) }
            let baseline = OCRScrollPlan.make(previous: old, current: new, coarsePrevious: coarseOld, coarseCurrent: coarseNew)
            let candidate = OCRScrollPlan.make(previous: old, current: new, coarsePrevious: coarseOld, coarseCurrent: coarseNew, registrationHint: hint)
            print("saved-scroll", name, "baseline", baseline?.geometry.deltaY as Any,
                  "proposal", hint as Any, "verified", candidate?.geometry.deltaY as Any)
        }
    }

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
