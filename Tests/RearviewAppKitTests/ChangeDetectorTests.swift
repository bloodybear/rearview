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

    func testSensitivityControlsTinyChangesAndTheirRemoval() {
        let detector = ChangeDetector()
        let original = OCRPreviewFixture.capture(1).image
        let edited = OCRPreviewFixture.capture(2, edited: 2, tiny: true).image
        _ = detector.analyze(original)
        XCTAssertEqual(detector.analyze(edited).motion.kind, .unchanged)
        XCTAssertEqual(detector.analyze(original).motion.kind, .unchanged)
        detector.reset()
        _ = detector.analyze(original, sensitivity: .high)
        XCTAssertEqual(detector.analyze(edited, sensitivity: .high).motion.kind, .localOrScroll)
        XCTAssertEqual(detector.analyze(edited, sensitivity: .high).changedRatio, 0)
        XCTAssertEqual(detector.analyze(original, sensitivity: .high).motion.kind, .localOrScroll)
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
        let edit = Self.image(rect, edit: CGRect(x: 60, y: 5, width: 9, height: 13))
        XCTAssertGreaterThan(detector.analyze(edit, scale: 2, now: 4_500_000_000).changedRatio, 0)
        detector.reset()
        XCTAssertEqual(detector.analyze(bar, scale: 2).motion.kind, .initial)
    }
}

extension ChangeDetectorTests {
    private func flat(_ brightness: Int) -> CGImage {
        let context = CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 2560,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        let value = CGFloat(brightness) / 255
        context.setFillColor(red: value, green: value, blue: value, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
        return context.makeImage()!
    }

    func testWeakFramesDoNotMoveReferenceOrHideCumulativeChange() {
        let detector = ChangeDetector()
        _ = detector.analyze(flat(100))
        for brightness in [104, 111, 99, 117, 126] {
            let input = detector.analyze(flat(brightness))
            XCTAssertEqual(input.changedRatio, 0)
            XCTAssertNil(detector.candidateDeadline)
        }
        XCTAssertGreaterThan(detector.analyze(flat(134)).changedRatio, 0)
        XCTAssertEqual(detector.analyze(flat(135)).changedRatio, 0)
        XCTAssertGreaterThan(detector.analyze(flat(100)).changedRatio, 0)
    }

    func testChangingSensitivityResamplesTheAcceptedReference() {
        let detector = ChangeDetector()
        _ = detector.analyze(flat(100), sensitivity: .low)
        XCTAssertEqual(detector.analyze(flat(126), sensitivity: .low).changedRatio, 0)
        XCTAssertEqual(detector.analyze(flat(100), sensitivity: .high).changedRatio, 0)
        XCTAssertGreaterThan(detector.analyze(flat(126), sensitivity: .high).changedRatio, 0)
        XCTAssertEqual(detector.analyze(flat(126), sensitivity: .normal).changedRatio, 0)
        XCTAssertEqual(detector.analyze(Self.image()).motion.kind, .sceneChange)
    }

    func testDiffuseNoiseCannotHideALocalEditOrTriggerAnotherUpdate() {
        func screen(_ noise: Bool, edit: Bool) -> CGImage {
            let c = CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 640 * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            c.setFillColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1)
            c.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
            if noise {
                c.setFillColor(red: 0.63, green: 0.63, blue: 0.63, alpha: 1)
                for y in stride(from: 0, to: 480, by: 40) {
                    for x in stride(from: 0, to: 640, by: 40) {
                        c.fill(CGRect(x: x, y: y, width: 8, height: 8))
                    }
                }
            }
            if edit {
                c.setFillColor(gray: 0, alpha: 1)
                c.fill(CGRect(x: 93, y: 66, width: 10, height: 10))
            }
            return c.makeImage()!
        }
        let detector = ChangeDetector()
        _ = detector.analyze(screen(false, edit: false))
        let noise = detector.analyze(screen(true, edit: false))
        XCTAssertEqual(noise.reason, "diffuse_noise")
        XCTAssertEqual(noise.changedRatio, 0)
        let edited = detector.analyze(screen(true, edit: true))
        XCTAssertEqual(edited.damage, [CGRect(x: 93, y: 404, width: 10, height: 10)])
        XCTAssertEqual(edited.sampleThreshold, ChangeSensitivity.normal.diffuseThreshold)
        XCTAssertEqual(detector.analyze(screen(false, edit: true)).changedRatio, 0)
    }

    func testTwoDistantSmallEditsStaySeparate() {
        let size = CGSize(width: 960, height: 600)
        let detector = ChangeDetector()
        _ = detector.analyze(Self.image(size: size))
        let edit = Self.image(CGRect(x: 38, y: 56, width: 6, height: 6), size: size,
                              edit: CGRect(x: 828, y: 298, width: 6, height: 6))
        let change = detector.analyze(edit)
        XCTAssertEqual(change.damage.sorted { $0.minX < $1.minX },
                       [CGRect(x: 38, y: 538, width: 6, height: 6),
                        CGRect(x: 828, y: 296, width: 6, height: 6)])
    }

    func testTwoSpecksDoNotCombineIntoOneEdit() {
        let detector = ChangeDetector()
        let size = CGSize(width: 960, height: 600)
        for x in stride(from: 36, to: 880, by: 28) {
            let marker = Self.image(CGRect(x: x, y: 188, width: 4, height: 4), size: size)
            let change = detector.analyze(marker)
            if x != 36 { XCTAssertEqual(change.changedRatio, 0, "x = \(x)") }
        }
        XCTAssertGreaterThan(detector.analyze(Self.image(CGRect(x: 244, y: 168, width: 80, height: 15),
                                                          size: size)).changedRatio, 0)
    }

    func testLocalInspectionPreservesTopDownCoordinatesAtBothEdges() {
        let size = CGSize(width: 959, height: 603)
        for box in [CGRect(x: 0, y: 0, width: 19, height: 25),
                    CGRect(x: 940, y: 578, width: 19, height: 25)] {
            let detector = ChangeDetector()
            _ = detector.analyze(Self.image(size: size))
            let change = detector.analyze(Self.image(box, size: size))
            XCTAssertEqual(change.damage, [CGRect(x: box.minX, y: size.height-box.maxY,
                                                  width: box.width, height: box.height)])
        }
    }

    func testThumbnailsAreBoundedAcrossCaptureScales() throws {
        let large = Self.image(size: CGSize(width: 3840, height: 2160))
        let normal = try XCTUnwrap(ChangeSamples(large, scale: 2, sensitivity: .normal))
        let low = try XCTUnwrap(ChangeSamples(large, scale: 2, sensitivity: .low))
        let high = try XCTUnwrap(ChangeSamples(large, scale: 2, sensitivity: .high))
        XCTAssertLessThan(low.values.count, normal.values.count)
        XCTAssertLessThan(normal.values.count, high.values.count)
        XCTAssertLessThanOrEqual(high.values.count, 512 * 512)
    }

    func testFixedHeaderDoesNotDiscardStrongEvidenceForMovingBody() {
        func grid(_ seed: UInt64) -> [UInt8] {
            var state = seed
            return (0..<(32*24)).map { _ in
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return UInt8(truncatingIfNeeded: state >> 24)
            }
        }
        let page = grid(91)
        let offset = 32 * 5
        var moved = grid(32)
        moved.replaceSubrange(0..<(32*3), with: page.prefix(32*3))
        moved.replaceSubrange((offset+32*3)..<page.count, with: page[(32*3)..<(page.count-offset)])
        let motion = classifyFrameMotion(previous: page, current: moved, columns: 32, rows: 24)
        XCTAssertEqual(motion.kind, .scroll)
        XCTAssertEqual(motion.shift, FrameShift(x: 0, y: 5))
        var replacement = grid(147)
        replacement.replaceSubrange(0..<(32*3), with: page.prefix(32*3))
        XCTAssertEqual(classifyFrameMotion(previous: page, current: replacement, columns: 32, rows: 24).kind,
                       .sceneChange)
    }
}
