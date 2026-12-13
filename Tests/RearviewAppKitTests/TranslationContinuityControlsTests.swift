#if DEBUG
import AppKit
import CoreText
import XCTest
@testable import Rearview

/// Raster controls, independent of AX roles or app-specific strings. The old
/// and new captures also go through the real detector and OCR projection.
enum ContinuityControls {
    static let bounds = CGRect(x: 0, y: 0, width: 344, height: 75)
    static let box = CGRect(x: 48, y: 23, width: 136, height: 24)
    enum Change: CaseIterable {
        case idle, checkbox, nearbyCheck, press, focus, disabled, toggle, label, digit, checkAndLabel
        case append, truncate, shorten, selection, below, missing, menu, popup, largePopup, shift, scene
        var retain: Bool {
            switch self {
            case .missing, .menu, .popup, .largePopup, .shift, .scene: false
            default: true
            }
        }
    }

    static func capture(_ change: Change, scale: Int) -> CGImage {
        let ctx = ChangeSamples.context(Int(bounds.width) * scale, Int(bounds.height) * scale)!
        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        func fill(_ area: CGRect, _ rgb: UInt32) {
            ctx.setFillColor(CGColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                                     blue: CGFloat(rgb & 255) / 255, alpha: 1))
            ctx.fill(area)
        }
        fill(bounds, 0xffffff)
        if change == .selection { fill(CGRect(x: 61, y: 24, width: 46, height: 22), 0xb6d4ee) }
        if change == .press { fill(box.insetBy(dx: -4, dy: -3), 0xc4d6ff) }
        if change == .focus {
            ctx.setStrokeColor(CGColor(srgbRed: 0.1, green: 0.3, blue: 0.9, alpha: 1))
            ctx.setLineWidth(2)
            ctx.stroke(box.insetBy(dx: -3, dy: -2))
        }
        for x in [8, 30] {
            let check = CGRect(x: x, y: 27, width: 16, height: 16)
            let active = x == 8 ? change == .checkbox : (change == .nearbyCheck || change == .checkAndLabel)
            fill(check, 0xcccccc)
            fill(check.insetBy(dx: 1, dy: 1), active ? 0x2463cc : 0xffffff)
        }
        fill(CGRect(x: 186, y: 27, width: 32, height: 16), 0xaaaaaa)
        fill(CGRect(x: change == .toggle ? 204 : 187, y: 28, width: 13, height: 14), 0xffffff)
        let label: String = switch change {
        case .missing: ""
        case .label, .checkAndLabel: "申請を取り消す"
        case .append: "申請を送信 15801"
        case .truncate: "申請を送信"
        case .shorten: "申請"
        case .digit: "申請を送信 1588"
        default: "申請を送信 1580"
        }
        let text = NSAttributedString(string: label, attributes: [
            .font: NSFont(name: "HiraginoSans-W3", size: 16) ?? .systemFont(ofSize: 16),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                CGColor(gray: change == .disabled ? 0.56 : 0.14, alpha: 1)
        ])
        ctx.textPosition = CGPoint(x: 48, y: change == .shift ? 43 : 29)
        CTLineDraw(CTLineCreateWithAttributedString(text), ctx)
        if change == .menu { fill(CGRect(x: 105, y: 0, width: 190, height: 39), 0xe6e6e6) }
        if change == .popup { fill(CGRect(x: 62, y: 17, width: 72, height: 41), 0x414141) }
        if change == .largePopup { fill(CGRect(x: 25, y: 8, width: 174, height: 61), 0x707070) }
        if change == .below { fill(CGRect(x: 18, y: 7, width: 160, height: 13), 0x244eaf) }
        if change == .scene { fill(bounds, 0x3f3f3f) }
        return ctx.makeImage()!
    }

    static func twoRows(_ top: Change, _ bottom: Change, scale: Int) -> CGImage {
        let ctx = ChangeSamples.context(640 * scale, 320 * scale)!
        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 320))
        ctx.draw(capture(top, scale: scale), in: bounds.offsetBy(dx: 100, dy: 202))
        ctx.draw(capture(bottom, scale: scale), in: bounds.offsetBy(dx: 100, dy: 34))
        return ctx.makeImage()!
    }
}

@MainActor final class TranslationContinuityControlsTests: XCTestCase {
    private typealias Controls = ContinuityControls

    func testDistantControlsAndPopupsAreEvaluatedIndependently() throws {
        let pairs: [(Controls.Change, Controls.Change)] = [
            (.label, .label), (.press, .label), (.label, .digit), (.press, .popup),
            (.popup, .press), (.press, .press), (.focus, .press)
        ]
        for scale in [1, 2] {
            let original = Controls.twoRows(.idle, .idle, scale: scale)
            let size = CGSize(width: original.width, height: original.height)
            for (top, bottom) in pairs {
                let detector = ChangeDetector()
                _ = detector.analyze(original, scale: Double(scale))
                let previous = detector.samples
                let delta = detector.analyze(Controls.twoRows(top, bottom, scale: scale), scale: Double(scale))
                let hint = try XCTUnwrap(LocalPaintChange(delta, size: size, previous: previous, current: detector.samples))
                XCTAssertTrue(hint.local)
                for (effect, offset) in [(top, 202), (bottom, 34)] {
                    let line = Controls.box.offsetBy(dx: 100, dy: CGFloat(offset)).applying(
                        .init(scaleX: CGFloat(scale), y: CGFloat(scale)))
                    XCTAssertEqual(hint.permits(line), effect.retain, "\(top) / \(bottom) at \(scale)x")
                }
            }
        }
    }

    func testLocalControlsAndObstructionsAtBothScales() throws {
        for scale in [1, 2] {
            let image = Controls.capture(.idle, scale: scale)
            let size = CGSize(width: image.width, height: image.height)
            let pixels = try XCTUnwrap(FramePixels(image))
            let transform = CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale))
            let box = Controls.box.applying(transform)
            let ax = AXPreviewTracking(original: pixels, areas: [box])
            let ocr = OCRLineProjection(pixels: pixels, rects: [box.applying(.init(
                scaleX: 1 / size.width, y: 1 / size.height))], scale: CGFloat(scale))
            var exactAX = 0, exactOCR = 0, localOnly = 0, context = 0
            for change in Controls.Change.allCases.dropFirst() {
                let detector = ChangeDetector()
                _ = detector.analyze(image, scale: Double(scale))
                let previous = detector.samples
                let next = Controls.capture(change, scale: scale)
                let delta = detector.analyze(next, scale: Double(scale))
                let hint = LocalPaintChange(delta, size: size, previous: previous, current: detector.samples)
                let target = try XCTUnwrap(FramePixels(next))
                let label = "\(change) @\(scale)x"
                XCTAssertGreaterThan(delta.changedRatio, 0, label)
                let canKeep = hint?.local == true && hint?.permits(box) == true
                XCTAssertEqual(canKeep, change.retain, label)
                let tight = box.insetBy(dx: 0, dy: CGFloat(scale * 5))
                XCTAssertEqual(hint?.local == true && hint?.permits(tight) == true, change.retain, label + " tight")
                if change.retain {
                    if !ax.placements(in: target, allowScroll: true).isEmpty { exactAX += 1 }
                    if !ocr.tracking.placements(in: target, allowScroll: true).isEmpty { exactOCR += 1 }
                } else {
                    if hint?.local == true { localOnly += 1 }
                    if canKeep { context += 1 }
                }
            }
            let eligible = Controls.Change.allCases.dropFirst().filter(\.retain).count
            XCTAssertLessThan(exactAX, eligible)
            XCTAssertLessThan(exactOCR, eligible)
            XCTAssertGreaterThan(localOnly, context)
            print("Control replay @\(scale)x · exact AX \(exactAX) OCR \(exactOCR) · unsafe area-only \(localOnly) context \(context)")
        }
    }
}
#endif
