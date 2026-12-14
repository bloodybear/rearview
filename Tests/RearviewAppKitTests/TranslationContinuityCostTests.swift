#if DEBUG
import AppKit
import XCTest
@testable import Rearview

/// Measure the added display work separately from frame analysis, OCR and
/// translation. Run optimized, with no diagnostics, after a warmup.
@MainActor final class TranslationContinuityCostTests: XCTestCase {
    func testRepeatedProgressCost() throws {
        guard ProcessInfo.processInfo.environment["REARVIEW_CONTINUITY_COST"] == "1" else {
            throw XCTSkip("Requires an optimized local benchmark run")
        }
        let size = CGSize(width: 1920, height: 1080)
        let raster = try XCTUnwrap(ChangeSamples.context(1920, 1080)?.makeImage())
        let bounds = CGRect(origin: .zero, size: size)
        for count in [96, 384] {
            let lines = (0..<count).map { index in
                let box = CGRect(x: 15 + (index / 48) * 225, y: 2 + (index % 48) * 22, width: 180, height: 18)
                // Repeated names in different rows must be matched one-to-one.
                return RecognizedLine(sourceText: String(index % 32),
                    normalizedRect: box.applying(.init(scaleX: 1 / size.width, y: 1 / size.height)),
                    confidence: 1, background: .lightBackground, foreground: .darkText)
            }
            let rects = Dictionary(uniqueKeysWithValues: lines.map {
                ($0.id, mirrorItemRect(normalizedRect: $0.normalizedRect, imageRect: bounds))
            })
            let owner = TranslationContinuity()
            let initial = OCRPreviewFixture.frame(PreviewTestPage.capture(1, raster), lines, count: count)
            _ = owner.paint(initial, rects: rects, raster: raster, displayed: true, refresh: {})
            let input = FrameChange(changedRatio: 0.01, motion: .init(kind: .localOrScroll, shift: .zero, residual: 0),
                damage: [CGRect(x: 30, y: 1065, width: 20, height: 10)])
            owner.admit(LocalPaintChange(input, size: size, previous: nil, current: nil), id: 2, at: 1)
            let preview = OCRPreviewFixture.frame(PreviewTestPage.capture(2, raster), Array(lines.dropFirst()), count: count)
            let patches = owner.paint(preview, rects: rects, raster: raster, displayed: true, refresh: {})
            XCTAssertEqual(patches.count, 1)
            var times = [Double]()
            for i in 0..<650 {
                let start = DispatchTime.now().uptimeNanoseconds
                let same = owner.repeatsVisibleOCR(preview)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                XCTAssertTrue(same)
                if i >= 50 { times.append(Double(elapsed) / 1e6) }
            }
            print("Continuity progress p95 ms \(count) lines \(times.sorted()[570])")
        }
    }

    func testCost() throws {
        guard ProcessInfo.processInfo.environment["REARVIEW_CONTINUITY_COST"] == "1" else {
            throw XCTSkip("Requires an optimized local benchmark run")
        }
        for scale in [1, 2] {
            let controls = ContinuityControls.twoRows(.idle, .idle, scale: scale)
            let detector = ChangeDetector()
            _ = detector.analyze(controls, scale: Double(scale))
            let old = detector.samples
            let delta = detector.analyze(ContinuityControls.twoRows(.label, .press, scale: scale), scale: Double(scale))
            var separated = [Double]()
            for i in 0..<650 {
                let t = DispatchTime.now().uptimeNanoseconds
                let hint = LocalPaintChange(delta, size: .init(width: controls.width, height: controls.height),
                                            previous: old, current: detector.samples)
                let elapsed = DispatchTime.now().uptimeNanoseconds - t
                XCTAssertEqual(hint?.regions.count, 2)
                if i >= 50 { separated.append(Double(elapsed) / 1e6) }
            }
            print("Continuity split p95 ms @\(scale)x \(separated.sorted()[570])")
            let width = 1920 * scale, height = 1080 * scale
            let size = CGSize(width: width, height: height)
            let bounds = CGRect(origin: .zero, size: size)
            let context = try XCTUnwrap(ChangeSamples.context(width, height))
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(bounds)
            let raster = try XCTUnwrap(context.makeImage())
            let canvas = try XCTUnwrap(ChangeSamples.context(width, height))
            canvas.draw(raster, in: bounds)
            for cols in [2, 8] {
                let count = 48 * cols
                let lines = (0..<count).map { index -> AXPreviewLine in
                    let box = CGRect(x: 15 + (index % cols) * 225, y: 2 + (index / cols) * 22,
                                     width: 180, height: 18).applying(.init(scaleX: CGFloat(scale), y: CGFloat(scale)))
                    return AXPreviewLine(itemID: UUID(), clip: box, source: String(index), offset: 0, line: 0)
                }
                let observations = lines.map { TranslationContinuity.Observation(box: $0.clip, source: $0.source, eligible: true) }
                func frame(_ lines: [AXPreviewLine], id: UInt64) -> MirrorFrame {
                    var f = MirrorFrame(image: raster, translatedItems: [], frameID: id)
                    f.axArtwork = AXRenderArtwork(background: nil, text: nil, debug: nil, items: [], fragments: [],
                        clipRects: lines.map(\.clip), diagnostics: [], elapsed: 0, previewLines: lines)
                    return f
                }
                let initial = frame(lines, id: 1)
                for missing in [1, 4] {
                    let rest = Array(lines.dropFirst(missing))
                    var preview = frame(rest, id: 2)
                    preview.axPreview = AXPreviewComposite(paint: [], carried: rest.count, moved: 0, opacity: 1,
                                                            contributors: [], canonicalFrameID: nil)
                    let boxes = lines.prefix(missing).map { line in
                        CGRect(x: line.clip.minX, y: size.height - line.clip.maxY, width: 20, height: line.clip.height)
                    }
                    let input = FrameChange(changedRatio: 0.01, motion: .init(kind: .localOrScroll, shift: .zero, residual: 0),
                                            damage: Array(boxes))
                    var decision = [Double](), render = [Double](), recognize = [Double](), total = [Double]()
                    for i in 0..<650 {
                        let owner = TranslationContinuity()
                        _ = owner.paint(initial, rects: [:], raster: raster, displayed: true, refresh: {})
                        let t0 = DispatchTime.now().uptimeNanoseconds
                        let change = LocalPaintChange(input, size: size, previous: nil, current: nil)
                        owner.admit(change, id: 2, at: t0)
                        let t1 = DispatchTime.now().uptimeNanoseconds
                        let patches = owner.paint(preview, rects: [:], raster: raster, displayed: true, refresh: {})
                        for patch in patches { patch.draw(in: canvas) }
                        let t2 = DispatchTime.now().uptimeNanoseconds
                        owner.recognize(observations, id: 2, complete: true)
                        let t3 = DispatchTime.now().uptimeNanoseconds
                        XCTAssertEqual(patches.count, missing)
                        if i >= 50 {
                            decision.append(Double(t1 - t0) / 1e6)
                            render.append(Double(t2 - t1) / 1e6)
                            recognize.append(Double(t3 - t2) / 1e6)
                            total.append(Double(t3 - t0) / 1e6)
                        }
                    }
                    func p95(_ values: [Double]) -> String {
                        String(format: "%.4f", values.sorted()[values.count * 95 / 100])
                    }
                    print("Continuity p95 ms @\(scale)x \(count) lines \(missing) held · admit \(p95(decision)) paint \(p95(render)) evidence \(p95(recognize)) total \(p95(total))")
                }
            }
        }
    }
}
#endif
