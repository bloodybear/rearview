#if DEBUG
import CoreGraphics
import XCTest
@testable import Rearview

final class OCRScrollEstimateTests: XCTestCase {
    private func image(shift: Int) -> FrameComparisonImage {
        let width = 32, height = 48
        let pixels = (0..<(width * height)).map { index -> UInt8 in
            let y = index / width - shift, x = index % width
            guard y >= 0, y < height else { return 255 }
            return UInt8((y * 73 + x * 31 + y * y * 7) % 256)
        }
        return FrameComparisonImage(frameID: 1, sourceSize: CGSize(width: 1024, height: 1536),
                                    width: width, height: height, pixels: pixels)
    }

    func testSignedDisplacement() {
        for shift in [-9, -2, 3, 12] {
            XCTAssertEqual(OCRScrollEstimate.candidate(previous: image(shift: 0),
                current: image(shift: shift))?.deltaY, shift)
        }
    }

    func testUnchangedAndBlankAreUnresolved() {
        let original = image(shift: 0)
        XCTAssertNil(OCRScrollEstimate.candidate(previous: original, current: original))
        var blank = original
        blank.pixels = Array(repeating: 255, count: blank.pixels.count)
        XCTAssertNil(OCRScrollEstimate.candidate(previous: blank, current: blank))
    }

    func testSizeChangeIsUnresolved() {
        var changed = image(shift: 3)
        changed = FrameComparisonImage(frameID: 2, sourceSize: CGSize(width: 100, height: 100),
            width: changed.width, height: changed.height, pixels: changed.pixels)
        XCTAssertNil(OCRScrollEstimate.candidate(previous: image(shift: 0), current: changed))
    }
}
#endif

#if DEBUG
extension OCRScrollEstimateTests {
    func testNativePrecisionOnDocumentWithFixedChrome() throws {
        for delta in [-73, -3, -2, 2, 3, 43, 180] {
            let before = try XCTUnwrap(FrameComparisonImage.make(OCRScrollFixture.image(offset: 240), frameID: 1, divisor: 1))
            let after = try XCTUnwrap(FrameComparisonImage.make(OCRScrollFixture.image(offset: 240-delta), frameID: 2, divisor: 1))
            let result = OCRScrollMatcher.estimate(previous: before, current: after, hint: nil)
            XCTAssertEqual(result?.deltaY, delta)
        }
    }

    func testSubthresholdAndLocalChangesAreRejected() throws {
        let before = try XCTUnwrap(FrameComparisonImage.make(OCRScrollFixture.image(offset: 240), frameID: 1, divisor: 1))
        for delta in [-1, 0, 1] {
            let after = try XCTUnwrap(FrameComparisonImage.make(OCRScrollFixture.image(offset: 240-delta), frameID: 2, divisor: 1))
            XCTAssertNil(OCRScrollMatcher.estimate(previous: before, current: after, hint: nil))
        }
        let changed = try XCTUnwrap(FrameComparisonImage.make(OCRScrollFixture.image(offset: 240, changed: true), frameID: 2, divisor: 1))
        XCTAssertNil(OCRScrollMatcher.estimate(previous: before, current: changed, hint: nil))
    }

    func testAmbiguousRepeatedRowsAndHorizontalMovementAreRejected() throws {
        for horizontal in [0, 100] {
            let before = try XCTUnwrap(FrameComparisonImage.make(OCRScrollFixture.image(offset: 240, repeated: true), frameID: 1, divisor: 1))
            let after = try XCTUnwrap(FrameComparisonImage.make(OCRScrollFixture.image(offset: 420, repeated: true, horizontal: horizontal), frameID: 2, divisor: 1))
            XCTAssertNil(OCRScrollMatcher.estimate(previous: before, current: after, hint: nil))
        }
    }
}
#endif

#if DEBUG
extension OCRScrollEstimateTests {
    func testUniqueHorizontalMovementAndIndependentPanesAreRejected() throws {
        let before = try XCTUnwrap(FrameComparisonImage.make(OCRScrollFixture.image(offset: 240), frameID: 1, divisor: 1))
        let horizontal = try XCTUnwrap(FrameComparisonImage.make(OCRScrollFixture.image(offset: 240, horizontal: 100), frameID: 2, divisor: 1))
        XCTAssertNil(OCRScrollMatcher.estimate(previous: before, current: horizontal, hint: nil))
        var split = try XCTUnwrap(FrameComparisonImage.make(OCRScrollFixture.image(offset: 313), frameID: 2, divisor: 1))
        let other = try XCTUnwrap(FrameComparisonImage.make(OCRScrollFixture.image(offset: 197), frameID: 2, divisor: 1))
        for y in 128..<split.height {
            let range = (y*split.width+1300)..<((y+1)*split.width)
            split.pixels.replaceSubrange(range, with: other.pixels[range])
        }
        XCTAssertNil(OCRScrollMatcher.estimate(previous: before, current: split, hint: nil))
    }

    func testZoomIsRejected() throws {
        let image = OCRScrollFixture.image(offset: 240)
        let before = try XCTUnwrap(FrameComparisonImage.make(image, frameID: 1, divisor: 1))
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: Double(image.width)*1.1, height: Double(image.height)*1.1))
        let zoomed = try XCTUnwrap(context.makeImage())
        let after = try XCTUnwrap(FrameComparisonImage.make(zoomed, frameID: 2, divisor: 1))
        XCTAssertNil(OCRScrollMatcher.estimate(previous: before, current: after, hint: nil))
    }

    func testLargeJumpAndLayoutChangeAreRejected() throws {
        let before = try XCTUnwrap(FrameComparisonImage.make(OCRScrollFixture.image(offset: 240), frameID: 1, divisor: 1))
        let jump = try XCTUnwrap(FrameComparisonImage.make(OCRScrollFixture.image(offset: 1000), frameID: 2, divisor: 1))
        XCTAssertNil(OCRScrollMatcher.estimate(previous: before, current: jump, hint: nil))
        let noChrome = try XCTUnwrap(FrameComparisonImage.make(OCRScrollFixture.image(offset: 240,fixed: false), frameID: 2, divisor: 1))
        XCTAssertNil(OCRScrollMatcher.estimate(previous: before, current: noChrome, hint: nil))
    }
}
#endif
