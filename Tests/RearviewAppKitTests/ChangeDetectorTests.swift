import AppKit
import XCTest
@testable import Rearview

final class ChangeDetectorTests: XCTestCase {
    /// Different positions cover both a hit and a miss in the original luminance grid.
    static func image(_ rect: CGRect? = nil, size: CGSize = CGSize(width: 400, height: 300),
                      edit: CGRect? = nil) -> CGImage {
        let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
            bitsPerComponent: 8, bytesPerRow: Int(size.width) * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        context.setFillColor(gray: 0.17, alpha: 1)
        if let rect { context.fill(rect) }
        if let edit { context.fill(edit) }
        return context.makeImage()!
    }

    func testGridRetainsScrollDirectionAndSceneChangesAfterColorConversion() {
        func shifted(_ shift: Int) -> CGImage {
            let c = CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 640 * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            for row in 0..<24 {
                for col in 0..<32 {
                    let n = ((row * 73 + col * 37 + row * col * 31) % 256)
                    let v = CGFloat(n) / 255
                    c.setFillColor(red: v, green: v * 0.7, blue: v * 0.4, alpha: 1)
                    c.fill(CGRect(x: 20 * col, y: 20 * (23 - row - shift), width: 20, height: 20))
                }
            }
            return c.makeImage()!
        }
        let detector = ChangeDetector()
        _ = detector.analyze(shifted(0))
        let moved = detector.analyze(shifted(2))
        XCTAssertEqual(moved.motion.kind, .scroll)
        XCTAssertEqual(moved.motion.shift, FrameShift(x: 0, y: 2))
        XCTAssertEqual(detector.analyze(Self.image(size: CGSize(width: 640, height: 480))).motion.kind, .sceneChange)
    }

    func testBlinkDoesNotCauseMotionEvenOnAGridSample() {
        let detector = ChangeDetector()
        let clear = Self.image()
        _ = detector.analyze(clear)
        for x in 40...56 {
            let bar = Self.image(CGRect(x: x, y: 100, width: 2, height: 24))
            XCTAssertEqual(detector.analyze(bar).motion.kind, .unchanged, "x = \(x)")
            XCTAssertEqual(detector.analyze(clear).changedRatio, 0)
        }
    }

    func testTinyEditAndItsRemovalAreDetectedBetweenGridSamples() {
        let detector = ChangeDetector()
        let original = OCRPreviewFixture.capture(1).image
        let edited = OCRPreviewFixture.capture(2, edited: 2, tiny: true).image
        _ = detector.analyze(original)
        XCTAssertEqual(detector.analyze(edited).motion.kind, .localOrScroll)
        XCTAssertEqual(detector.analyze(edited).changedRatio, 0)
        XCTAssertEqual(detector.analyze(original).motion.kind, .localOrScroll)
    }

    func testCandidateHasFixedDeadlineAndARealBarIsEventuallyAdmitted() {
        let detector = ChangeDetector()
        let clear = Self.image()
        let bar = Self.image(CGRect(x: 90, y: 150, width: 2, height: 47))
        _ = detector.analyze(clear, scale: 2, now: 0)
        XCTAssertEqual(detector.analyze(bar, scale: 2, now: 1).changedRatio, 0)
        XCTAssertEqual(detector.analyze(bar, scale: 2, now: 750_000_001).changedRatio, 0)
        XCTAssertEqual(detector.candidateDeadline, 800_000_001)
        let accepted = detector.analyze(bar, scale: 2, now: 800_000_001)
        XCTAssertEqual(accepted.motion.kind, .localOrScroll)
        XCTAssertEqual(accepted.damage, [CGRect(x: 90, y: 103, width: 2, height: 47)])
        XCTAssertNil(detector.candidateDeadline)
        XCTAssertEqual(detector.analyze(bar, scale: 2, now: 900_000_001).changedRatio, 0)
    }

    func testBlinkReturnDoesNotDeferOtherEditsOrSurviveReset() {
        let detector = ChangeDetector()
        let rect = CGRect(x: 92, y: 160, width: 2, height: 33)
        let bar = Self.image(rect)
        let empty = Self.image()
        _ = detector.analyze(empty, scale: 2, now: 0)
        for i in 1...8 {
            let input = i.isMultiple(of: 2) ? empty : bar
            XCTAssertEqual(detector.analyze(input, scale: 2, now: UInt64(i)*500_000_000).changedRatio, 0)
        }
        XCTAssertNil(detector.candidateDeadline)
        let edit = Self.image(rect, edit: CGRect(x: 60, y: 5, width: 1, height: 1))
        XCTAssertGreaterThan(detector.analyze(edit, scale: 2, now: 4_500_000_000).changedRatio, 0)
        detector.reset()
        XCTAssertEqual(detector.analyze(bar, scale: 2).motion.kind, .initial)
    }
}
