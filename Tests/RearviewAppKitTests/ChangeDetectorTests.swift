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
}
