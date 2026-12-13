#if DEBUG
import AppKit
import CoreText
import XCTest
@testable import Rearview

@MainActor final class TranslationContinuityTests: XCTestCase {
    private typealias Page = PreviewTestPage
    private typealias OCR = OCRPreviewFixture

    private func view(_ bounds: CGRect = Page.bounds) -> NativeTranslationMirrorView {
        let view = NativeTranslationMirrorView(frame: bounds)
        view.showsCapturedImage = true
        view.setRenderingActive(true)
        view.backgroundOpacity = 1
        return view
    }

    @discardableResult
    private func paint(_ frame: MirrorFrame, in view: NativeTranslationMirrorView,
                       using owner: TranslationContinuity) throws -> FramePixels {
        var next = frame
        next.continuity = owner
        view.frameSnapshot = next
        return try XCTUnwrap(FramePixels(XCTUnwrap(view.presentedImageForTesting())))
    }

    private func change(_ boxes: [CGRect], size: CGSize = Page.bounds.size) -> LocalPaintChange? {
        let damage = boxes.map { CGRect(x: $0.minX, y: size.height - $0.maxY, width: $0.width, height: $0.height) }
        let change = FrameChange(changedRatio: 0.01, motion: .init(kind: .localOrScroll, shift: .zero, residual: 0.01),
                                 damage: damage)
        return LocalPaintChange(change, size: size, previous: nil, current: nil)
    }

    func testAXReplacesOneLineAtATimeWithoutExposingSourceOrCopyingHeldText() throws {
        let owner = TranslationContinuity(), view = view()
        let original = try paint(Page.frame(1), in: view, using: owner)
        let boxes = [Page.boxes[1], Page.boxes[2]]
        owner.admit(change(boxes), id: 2, at: 1)
        let edited = Page.image(edit: 1)
        let preview = try Page.frame(2, image: edited, rows: [0, 3])
        let pending = try paint(preview, in: view, using: owner)
        XCTAssertEqual(view.heldLinesForTesting.count, 2)
        for box in boxes { XCTAssertTrue(original.matches(box, in: pending, dy: 0)) }
        XCTAssertFalse(view.clipboardText().contains(Page.translated[1]))
        XCTAssertTrue(view.clipboardText().contains(Page.translated[3]))
        let first = try paint(Page.frame(2, image: edited, rows: [0,1,3], suffix: "중"), in: view, using: owner)
        XCTAssertEqual(view.heldLinesForTesting.count, 1)
        XCTAssertFalse(original.matches(boxes[0], in: first, dy: 0))
        XCTAssertTrue(original.matches(boxes[1], in: first, dy: 0))
        let final = try Page.frame(2, image: edited, suffix: "완료")
        let actual = try paint(final, in: view, using: owner)
        XCTAssertFalse(owner.isPending)
        let expected = try paint(final, in: self.view(), using: TranslationContinuity())
        XCTAssertTrue(actual.data == expected.data)
    }

    func testBurstUsesLastVisiblePixelsAndRejectsObsoleteEvidenceAndOffscreenResults() throws {
        let owner = TranslationContinuity(), view = view()
        let original = try paint(Page.frame(1), in: view, using: owner)
        let box = Page.boxes[1]
        owner.admit(change([box]), id: 2, at: 1)
        var unseen = try Page.frame(2, suffix: "미표시")
        unseen.continuity = owner
        view.frameSnapshot = unseen
        _ = view.compositedImage()
        owner.admit(change([box]), id: 3, at: 2)
        owner.finish(2, failed: false)
        owner.recognize([], id: 2, complete: true)
        owner.clear(2, reason: "late")
        let pending = try paint(Page.frame(3, rows: [0, 2, 3]), in: view, using: owner)
        XCTAssertTrue(original.matches(box, in: pending, dy: 0))
        XCTAssertEqual(view.heldLinesForTesting.first?.started, 1)
        owner.recognize([], id: 3, complete: false)
        XCTAssertTrue(owner.isPending)
        owner.recognize([], id: 3, complete: true)
        XCTAssertFalse(owner.isPending)
        _ = view.presentedImageForTesting()
        XCTAssertTrue(view.heldLinesForTesting.isEmpty)
    }

    func testRecognitionMarksChangedOnlyAndKeepsMatchingTextOnFailure() throws {
        let owner = TranslationContinuity(), view = view()
        let original = try paint(Page.frame(1), in: view, using: owner)
        owner.admit(change(Page.boxes), id: 2, at: 1)
        let preview = try Page.frame(2, rows: [])
        _ = try paint(preview, in: view, using: owner)
        owner.recognize([.init(box: Page.boxes[0], source: Page.sources[0], eligible: true),
                         .init(box: Page.boxes[1], source: "保存", eligible: true),
                         .init(box: Page.boxes[2], source: "123", eligible: false)], id: 2, complete: true)
        let marked = try XCTUnwrap(FramePixels(XCTUnwrap(view.presentedImageForTesting())))
        XCTAssertTrue(original.matches(Page.boxes[0], in: marked, dy: 0))
        XCTAssertFalse(original.matches(Page.boxes[1], in: marked, dy: 0))
        XCTAssertEqual(view.heldLinesForTesting.count, 2)
        XCTAssertEqual(view.heldLinesForTesting.filter(\.changed).count, 1)
        owner.finish(2, failed: true)
        _ = view.presentedImageForTesting()
        XCTAssertEqual(view.heldLinesForTesting.map(\.line.source), [Page.sources[0]])
        owner.admit(nil, id: 3, at: 3)
        _ = try paint(Page.frame(3, rows: []), in: view, using: owner)
        XCTAssertFalse(owner.isPending)
        XCTAssertTrue(view.heldLinesForTesting.isEmpty)
    }

    func testMarkerStaysSteadyAcrossAnUnconfirmedEditAndClearsWhenOriginalReturns() throws {
        let owner = TranslationContinuity(), view = view(), box = Page.boxes[1]
        _ = try paint(Page.frame(1), in: view, using: owner)
        owner.admit(change([box]), id: 2, at: 1)
        _ = try paint(Page.frame(2, rows: [0, 2, 3]), in: view, using: owner)
        owner.recognize([.init(box: box, source: "保存", eligible: true)], id: 2, complete: true)
        _ = view.presentedImageForTesting()
        XCTAssertTrue(try XCTUnwrap(view.heldLinesForTesting.first).changed)
        owner.admit(change([box]), id: 3, at: 2)
        _ = try paint(Page.frame(3, rows: [0, 2, 3]), in: view, using: owner)
        XCTAssertTrue(try XCTUnwrap(view.heldLinesForTesting.first).changed)
        owner.recognize([.init(box: box, source: Page.sources[1], eligible: true)], id: 3, complete: true)
        _ = view.presentedImageForTesting()
        XCTAssertFalse(try XCTUnwrap(view.heldLinesForTesting.first).changed)
        owner.invalidate()
        _ = view.presentedImageForTesting()
        XCTAssertTrue(view.heldLinesForTesting.isEmpty)
        owner.admit(change([box]), id: 4, at: 3)
        XCTAssertFalse(owner.isPending)
    }

    func testPanelOnlyInvalidatesIntersectingHoldsAndScrollClearsAll() throws {
        let owner = TranslationContinuity(), view = view()
        _ = try paint(Page.frame(1), in: view, using: owner)
        owner.admit(change(Page.boxes), id: 2, at: 1)
        owner.exclude([Page.boxes[1]], id: 2)
        _ = try paint(Page.frame(2, rows: []), in: view, using: owner)
        XCTAssertEqual(view.heldLinesForTesting.count, 3)
        XCTAssertFalse(view.heldLinesForTesting.contains { $0.box.intersects(Page.boxes[1]) })
        owner.clear(2, reason: "scroll")
        _ = view.presentedImageForTesting()
        XCTAssertTrue(view.heldLinesForTesting.isEmpty)
    }

    func testOCRFreshPaintWinsAndOnlyActualPaddedEditIsHeldForBothProviders() async throws {
        for provider in [OCRProvider.vision, .yomi] {
            let owner = TranslationContinuity(), view = view(CGRect(origin: .zero, size: OCR.size))
            var lines = OCR.lines()
            for i in lines.indices { lines[i].ocrProvider = provider }
            let worker = OCRPreviewWorker(scale: 1)
            let base = OCR.capture(1), edited = OCR.capture(2, edited: 1)
            let full = OCR.frame(base, lines)
            _ = await worker.compose(base, update: .init(frame: full, final: true, complete: true),
                                     allowScroll: true, provider: provider)
            let original = try paint(full, in: view, using: owner)
            let detector = ChangeDetector()
            _ = detector.analyze(base.image)
            let old = detector.samples
            let diff = detector.analyze(edited.image)
            owner.admit(LocalPaintChange(diff, size: OCR.size, previous: old, current: detector.samples), id: 2, at: 1)
            let value = await worker.compose(edited, update: nil, allowScroll: true, provider: provider)
            let projected = try XCTUnwrap(value)
            XCTAssertEqual(projected.confirmedVisible, 2)
            let pending = try paint(projected.frame, in: view, using: owner)
            let patch = try XCTUnwrap(view.heldLinesForTesting.first)
            XCTAssertTrue(original.matches(patch.box.insetBy(dx: 1, dy: 1), in: pending, dy: 0))
            XCTAssertEqual(patch.line.source, lines[1].sourceText)
            owner.recognizeOCR(lines, id: 2, bounds: CGRect(origin: .zero, size: OCR.size))
            let untranslated = OCR.frame(edited, [lines[1]], count: 0)
            _ = try paint(untranslated, in: view, using: owner)
            XCTAssertTrue(view.clipboardText().isEmpty)
            owner.finish(2, failed: true)
            XCTAssertTrue(owner.isPending)
            _ = try paint(OCR.frame(edited, lines), in: view, using: owner)
            XCTAssertFalse(owner.isPending)
        }
    }

    func testOnlyAlreadyVisibleOCRProgressCanBeCoalescedDuringAHold() throws {
        let owner = TranslationContinuity(), view = view(CGRect(origin: .zero, size: OCR.size))
        let input = OCR.capture(1), edited = OCR.capture(2, edited: 1)
        let lines = OCR.lines()
        _ = try paint(OCR.frame(input, lines), in: view, using: owner)
        owner.admit(change([OCR.boxes[1]], size: OCR.size), id: 2, at: 1)
        let remaining = [lines[0], lines[2]]
        let progress = OCR.frame(edited, remaining)
        XCTAssertFalse(owner.repeatsVisibleOCR(progress))
        _ = try paint(progress, in: view, using: owner)
        let reread = OCR.lines()
        // Identical neighbouring lines may get different IDs and order.
        XCTAssertTrue(owner.repeatsVisibleOCR(OCR.frame(edited, [reread[2], reread[0]])))
        XCTAssertFalse(owner.repeatsVisibleOCR(OCR.frame(input, remaining)))
        XCTAssertFalse(owner.repeatsVisibleOCR(OCR.frame(edited, lines)))
        XCTAssertFalse(owner.repeatsVisibleOCR(OCR.frame(edited, [lines[0]])))
        XCTAssertFalse(owner.repeatsVisibleOCR(OCR.frame(edited, [lines[0], reread[0]])))
        let moved = RecognizedLine(sourceText: lines[2].sourceText,
            normalizedRect: lines[2].normalizedRect.offsetBy(dx: 0, dy: 0.1),
            confidence: 1, background: .lightBackground, foreground: .darkText)
        XCTAssertFalse(owner.repeatsVisibleOCR(OCR.frame(edited, [lines[0], moved])))
        let translations = remaining.map { MirrorTranslation(frameID: 2, line: $0, translatedText: "수정") }
        let changed = makeMirrorItems(frameID: 2, recognizedLines: remaining, translations: translations)
        XCTAssertFalse(owner.repeatsVisibleOCR(MirrorFrame(image: edited.image, translatedItems: changed, frameID: 2)))
        owner.finish(2, failed: false)
        XCTAssertFalse(owner.repeatsVisibleOCR(progress))
    }

    func testButtonLabelAndCheckboxUseDifferentPixels() throws {
        typealias Controls = ContinuityControls
        for scale in [1, 2] {
            let base = Controls.capture(.idle, scale: scale)
            let changed = Controls.capture(.checkAndLabel, scale: scale)
            let bounds = CGRect(x: 0, y: 0, width: base.width, height: base.height)
            let transform = CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale))
            let box = Controls.box.applying(transform)
            let source = RecognizedLine(sourceText: "申請を送信 1580",
                normalizedRect: box.applying(.init(scaleX: 1 / bounds.width, y: 1 / bounds.height)),
                confidence: 1, background: .lightBackground, foreground: .darkText)
            let initial = OCR.frame(Page.capture(1, base), [source])
            let owner = TranslationContinuity(), view = view(bounds)
            let original = try paint(initial, in: view, using: owner)
            let detector = ChangeDetector()
            _ = detector.analyze(base, scale: Double(scale))
            let old = detector.samples
            let delta = detector.analyze(changed, scale: Double(scale))
            owner.admit(LocalPaintChange(delta, size: bounds.size, previous: old, current: detector.samples), id: 2, at: 0)
            var empty = MirrorFrame(image: changed, translatedItems: [], frameID: 2)
            empty.isTransientOCR = true
            let preview = try paint(empty, in: view, using: owner)
            let check = CGRect(x: 30, y: 27, width: 16, height: 16).applying(transform)
            XCTAssertTrue(try XCTUnwrap(FramePixels(changed)).matches(check, in: preview, dy: 0))
            XCTAssertFalse(original.matches(check, in: preview, dy: 0))
            let mask = try XCTUnwrap(view.heldLinesForTesting.first?.box).insetBy(dx: 1, dy: 1)
            XCTAssertTrue(original.matches(mask, in: preview, dy: 0))
            XCTAssertFalse(try XCTUnwrap(FramePixels(changed)).matches(mask, in: preview, dy: 0))
        }
    }

    func testImageOCRRecognizesOnlyItsOwnCropAndClipsHeldPixels() throws {
        let owner = TranslationContinuity(), view = view()
        let crop = CGRect(x: 20, y: 50, width: 160, height: 120)
        let other = crop.offsetBy(dx: 0, dy: -130)
        let local = CGRect(x: 10, y: 18, width: 120, height: 22)
        let line = RecognizedLine(sourceText: "内容", normalizedRect: local.applying(.init(
            scaleX: 1 / crop.width, y: 1 / crop.height)), confidence: 1, background: .lightBackground, foreground: .darkText)
        let input = try Page.frame(1, rows: [])
        let source = try XCTUnwrap(input.image.cropping(to: CGRect(origin: .zero, size: crop.size)))
        let items = makeMirrorItems(frameID: 1, recognizedLines: [line], translations: [
            .init(frameID: 1, line: line, translatedText: "내용")])
        let mask = CGRect(x: 40, y: 54, width: 102, height: 106)
        let layer = AXImageOCRLayer(image: source, pixelBox: crop, items: items,
                                    debugItems: [], displayPixelBoxes: [mask])
        var initial = MirrorFrame(image: input.image, translatedItems: layer.mappedItems(frameSize: Page.bounds.size), frameID: 1)
        initial.axArtwork = input.axArtwork
        initial.imageOCRLayers = [layer]
        let original = try paint(initial, in: view, using: owner)
        owner.admit(change([local.offsetBy(dx: crop.minX, dy: crop.minY)]), id: 2, at: 1)
        let preview = try paint(Page.frame(2, rows: []), in: view, using: owner)
        let patch = try XCTUnwrap(view.heldLinesForTesting.first)
        XCTAssertTrue(mask.contains(patch.box))
        XCTAssertTrue(original.matches(patch.box.insetBy(dx: 1, dy: 1), in: preview, dy: 0))
        owner.recognizeOCR([], id: 2, bounds: other, image: true)
        XCTAssertTrue(owner.isPending)
        owner.recognizeOCR([line], id: 2, bounds: crop, image: true)
        owner.finish(2, failed: true)
        XCTAssertTrue(owner.isPending)
        owner.recognizeOCR([], id: 2, bounds: crop, image: true)
        XCTAssertFalse(owner.isPending)
    }
}
#endif
