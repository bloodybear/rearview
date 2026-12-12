#if DEBUG
import AppKit
import XCTest
@testable import NotionAXCore
@testable import Rearview

/// Four distinguishable high-contrast rows, with a fixed sidebar on the left.
/// The real AX renderer supplies masks, glyphs and interaction geometry.
enum PreviewTestPage {
    static let bounds = CGRect(x: 0, y: 0, width: 320, height: 200)
    static let sources = ["検索", "設定", "説明", "変更"]
    static let translated = ["검색", "설정", "설명", "변경"]
    static let boxes = [CGRect(x: 10, y: 153, width: 66, height: 20)] +
        [120, 79, 38].map { CGRect(x: 106, y: $0, width: 114, height: 20) }

    static func area(_ row: Int, dy: Int) -> CGRect {
        boxes[row].offsetBy(dx: 0, dy: row == 0 ? 0 : CGFloat(dy))
    }

    static func image(dy: Int = 0, edit: Int? = nil, repeating: Bool = false, hide: Set<Int> = [],
                      scrollbar: Bool = false) -> CGImage {
        let context = CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 1280,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(bounds)
        if scrollbar {
            context.setFillColor(gray: 0.5, alpha: 1)
            context.fill(CGRect(x: 314, y: 40, width: 4, height: 80))
        }
        for row in boxes.indices where !hide.contains(row) {
            let box = area(row, dy: dy)
            context.setFillColor(gray: 0, alpha: 1)
            for i in 0...((repeating && row > 0) ? 3 : row + 2) {
                context.fill(CGRect(x: box.minX + 4 + CGFloat(i * 7), y: box.minY + 3, width: 4, height: 13))
            }
            if edit == row {
                context.fill(CGRect(x: box.minX + 47, y: box.minY + 5, width: 4, height: 5))
            }
        }
        return context.makeImage()!
    }

    static func snapshot(dy: Int = 0, selection: CGRect = bounds, rows: [Int] = [0, 1, 2, 3],
                         lineOffset: [Int: CGFloat] = [:]) throws -> AXExtractionSnapshot {
        func rect(_ box: CGRect) -> [String: Double] {
            ["x":box.minX, "y":box.minY, "width":box.width, "height":box.height]
        }
        let paragraphs = rows.map { row -> [String: Any] in
            let position = area(row, dy: dy)
            let box = rect(CGRect(x: selection.minX + position.minX, y: selection.minY + bounds.height - position.maxY,
                                  width: position.width, height: position.height))
            let text = sources[row]
            var line = box
            line["y"]! += lineOffset[row, default: 0]
            return ["node": row + 1, "text": text, "box": box, "lineSourceText": text,
                    "lineRangeStatus": "complete_unverified", "members": [row + 1],
                    "lineRanges": [["text": text, "rangeStart": 0, "rangeLength": text.utf16.count, "box": line]],
                    "isCodeBlock": false, "protectNonSourceText": false]
        }
        return try AXExtractionSnapshot(nodes: [], selected: [], paragraphs: paragraphs,
            metadata: ["status":"complete", "selectionRegion": rect(selection)])
    }

    static func frame(_ id: UInt64, dy: Int = 0, image: CGImage? = nil,
                      rows: [Int] = [0, 1, 2, 3], suffix: String = "", lineOffset: [Int: CGFloat] = [:]) throws -> MirrorFrame {
        let source = image ?? self.image(dy: dy)
        let entries = rows.map { i in
            AXParagraphTranslation(node: i + 1, source: sources[i], sourceLanguage: "ja", targetLanguage: "ko",
                protectNonSourceText: false, parts: nil, mathPolicy: nil, sourceLanguageEligible: true,
                status: "translated", translation: translated[i] + suffix)
        }
        let input = SessionCoordinator.AXTranslatedFrame(frame: .init(snapshot: try snapshot(dy: dy, lineOffset: lineOffset),
            image: source, frameID: id, receivedAt: id), entries: entries)
        let art = AXLineRendering.build(input, trackPreview: true)
        var frame = MirrorFrame(image: source, translatedItems: art.items, frameID: id)
        frame.axArtwork = art
        return frame
    }

    static func capture(_ id: UInt64, _ image: CGImage) -> AXPreviewCapture {
        .init(image: image, id: id, receivedAt: id)
    }
}

@MainActor
final class AXProgressivePreviewTests: XCTestCase {
    private typealias Page = PreviewTestPage

    private final class Output {
        var frames: [MirrorFrame] = []
        var changes: [(UInt64, Bool)] = []
    }

    private func make(_ frame: MirrorFrame, _ output: Output) -> AXProgressivePresenter {
        AXProgressivePresenter(scope: .init(stream: UUID(), selection: Page.bounds, scale: 1,
            size: Page.bounds.size, window: 4), capture: Page.capture(frame.frameID, frame.image),
            opacity: 1, allowScroll: true, display: { frame, _ in output.frames.append(frame) },
            changed: { capture, lost in output.changes.append((capture.id, lost)) })
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    private func pixels(_ frame: MirrorFrame, opacity: CGFloat = 1) throws -> AXPreviewPixels {
        let view = NativeTranslationMirrorView(frame: Page.bounds)
        view.showsCapturedImage = true
        view.setRenderingActive(true)
        view.backgroundOpacity = opacity
        view.frameSnapshot = frame
        let image = try XCTUnwrap(view.compositedImage()?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        return try XCTUnwrap(AXPreviewPixels(image))
    }

    func testScrollMovesOnlyVerifiedRowsAndNativeSelectionAndMasks() async throws {
        let first = try Page.frame(1)
        let output = Output(), presenter = make(first, output)
        await presenter.submit(first, task: 1, final: true)
        XCTAssertEqual(first.axArtwork?.previewLines.map(\.clip), Page.boxes)
        for (i, dy) in [14, -23, 8].enumerated() {
            let id = UInt64(i + 2)
            let next = Page.image(dy: dy, edit: 2)
            presenter.receive(Page.capture(id, next), gridChanged: true)
            try await waitFor { output.frames.last?.frameID == id }
            let preview = try XCTUnwrap(output.frames.last)
            XCTAssertTrue(preview.image === next)
            XCTAssertEqual(preview.axPreview?.carried, 3)
            XCTAssertEqual(preview.axPreview?.moved, 2)
            let expected = try Page.frame(id, dy: dy, image: next, rows: [0, 1, 3])
            for opacity: CGFloat in [1, 0.3] {
                let actual = try pixels(preview, opacity: opacity)
                XCTAssertTrue(actual.data == (try pixels(expected, opacity: opacity)).data)
            }
            XCTAssertEqual(preview.axArtwork?.fragments.map(\.text), expected.axArtwork?.fragments.map(\.text))
            let view = NativeTranslationMirrorView(frame: Page.bounds)
            view.setRenderingActive(true)
            view.frameSnapshot = preview
            view.setSelectionModeActive(true)
            view.selectAll(nil)
            XCTAssertTrue(view.clipboardText().contains("변경"))
            XCTAssertFalse(view.clipboardText().contains("설명"))
            var hits = 0
            view.onSearchCountChange = { hits = $0; _ = $1 }
            view.setSearch(query: "설정", caseSensitive: true, regex: false)
            XCTAssertEqual(hits, 1)
            view.setSearch(query: "설명", caseSensitive: true, regex: false)
            XCTAssertEqual(hits, 0)
            for fragment in preview.axArtwork?.fragments ?? [] {
                let original = try XCTUnwrap(first.axArtwork?.fragments.first {
                    $0.itemID == fragment.itemID && $0.characterOffset == fragment.characterOffset
                })
                let row = try XCTUnwrap(first.translatedItems.firstIndex { $0.id == fragment.itemID })
                XCTAssertEqual(fragment.rect, original.rect.intersection(Page.boxes[row])
                    .offsetBy(dx: 0, dy: row == 0 ? 0 : CGFloat(dy)))
            }
        }
    }

    func testTinyEditWithoutGridChangeDoesNotRedrawIdenticalCapture() async throws {
        let first = try Page.frame(1)
        let output = Output(), presenter = make(first, output)
        await presenter.submit(first, task: 1, final: true)
        presenter.receive(Page.capture(2, Page.image(edit: 1)), gridChanged: false)
        try await waitFor { !output.changes.isEmpty }
        XCTAssertEqual(output.changes.first?.0, 2)
        XCTAssertEqual(output.changes.first?.1, false)
        XCTAssertEqual(output.frames.last?.axPreview?.carried, 3)
        presenter.receive(Page.capture(3, Page.image(edit: 1)), gridChanged: false)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(output.frames.count, 2)
        XCTAssertEqual(output.changes.count, 1)
    }

    func testPartialAndLateResultsStayOnLatestCaptureAndCannotRestoreAnEditedLine() async throws {
        let first = try Page.frame(1)
        let output = Output(), presenter = make(first, output)
        await presenter.submit(first, task: 1, final: true)
        let next = Page.image(dy: 14)
        presenter.receive(Page.capture(2, next), gridChanged: true)
        try await waitFor { output.frames.last?.frameID == 2 }
        let unpainted = try Page.frame(2, dy: 14, image: next, rows: [])
        await presenter.submit(unpainted, task: 2, final: false)
        XCTAssertEqual(output.frames.count, 2)
        let partial = try Page.frame(2, dy: 14, image: next, rows: [1], suffix: "!")
        await presenter.submit(partial, task: 2, final: false)
        let firstProgress = try XCTUnwrap(output.frames.last)
        XCTAssertEqual(firstProgress.axPreview?.carried, 3)
        XCTAssertEqual(Set(firstProgress.translatedItems.map(\.translatedText)), ["검색", "설정!", "설명", "변경"])
        let newest = Page.image(dy: 33, edit: 2)
        presenter.receive(Page.capture(3, newest), gridChanged: true)
        let complete = try Page.frame(2, dy: 14, image: next, suffix: "!")
        await presenter.submit(complete, task: 2, final: true)
        let late = try XCTUnwrap(output.frames.last)
        XCTAssertEqual(late.frameID, 3)
        XCTAssertTrue(late.image === newest)
        XCTAssertEqual(late.axPreview?.moved, 2)
        XCTAssertEqual(Set(late.translatedItems.map(\.translatedText)), ["검색!", "설정!", "변경!"])
        let count = output.frames.count
        await presenter.submit(partial, task: 2, final: false)
        await presenter.submit(first, task: 1, final: true)
        presenter.receive(Page.capture(2, next), gridChanged: true)
        XCTAssertEqual(output.frames.count, count)
        let settled = try Page.frame(3, dy: 33, image: newest, suffix: "?")
        await presenter.submit(settled, task: 3, final: true)
        XCTAssertEqual(output.frames.last?.axArtwork?.identity, settled.axArtwork?.identity)
        XCTAssertNil(output.frames.last?.axPreview)
        XCTAssertEqual(output.frames.map(\.frameID), output.frames.map(\.frameID).sorted())
    }

    func testLateFirstLineCannotDisplaceTheOnlyVerifiedOlderArtwork() async throws {
        let first = try Page.frame(1)
        let output = Output(), presenter = make(first, output)
        await presenter.submit(first, task: 1, final: true)
        // Two jobs finish after the source moved again. Neither has two
        // independent rows from which to infer the new scroll offset.
        let second = try Page.frame(2, dy: 10, rows: [1])
        let third = try Page.frame(3, dy: 20, rows: [2])
        let newest = Page.image(dy: 30)
        presenter.receive(Page.capture(4, newest), gridChanged: true)
        try await waitFor { output.frames.last?.frameID == 4 }
        await presenter.submit(second, task: 2, final: true)
        await presenter.submit(third, task: 3, final: false)
        XCTAssertEqual(output.frames.last?.axPaintCount, 4)
        presenter.receive(Page.capture(5, Page.image(dy: 31)), gridChanged: true)
        try await waitFor { output.frames.last?.frameID == 5 }
        XCTAssertTrue(output.frames.allSatisfy { $0.axPaintCount == 4 })
    }

    func testDialogExcludesEarlierBodyButNotIncomingDialogAndDocumentChangeResets() async throws {
        let first = try Page.frame(1)
        let output = Output(), presenter = make(first, output)
        presenter.updateDocument("doc-A", panels: [], task: 1, imageViewer: false)
        await presenter.submit(first, task: 1, final: true)
        presenter.updateDocument("doc-A", panels: [Page.boxes[2]], task: 2, imageViewer: false)
        let partial = try Page.frame(1, image: first.image, rows: [0])
        await presenter.submit(partial, task: 2, final: false)
        XCTAssertEqual(Set(output.frames.last!.translatedItems.map(\.translatedText)), ["검색", "설정", "변경"])
        let dialog = try Page.frame(1, image: first.image, rows: [0, 2], suffix: "!")
        await presenter.submit(dialog, task: 2, final: false)
        XCTAssertTrue(output.frames.last!.translatedItems.contains { $0.translatedText == "설명!" })
        presenter.updateDocument("doc-B", panels: [], task: 3, imageViewer: false)
        XCTAssertTrue(output.frames.last!.translatedItems.isEmpty)
        await presenter.submit(first, task: 2, final: true)
        XCTAssertTrue(output.frames.last!.translatedItems.isEmpty)
        await presenter.submit(partial, task: 3, final: false)
        XCTAssertEqual(output.frames.last!.translatedItems.map(\.translatedText), ["검색"])
        presenter.updateDocument("doc-B", panels: [], task: 4, imageViewer: true)
        XCTAssertTrue(output.frames.last!.translatedItems.isEmpty)
    }

    func testCoalescesBurstAndInvalidatesPendingDraws() async throws {
        let first = try Page.frame(1)
        let output = Output(), presenter = make(first, output)
        await presenter.submit(first, task: 1, final: true)
        for tick in 2...42 {
            presenter.receive(Page.capture(UInt64(tick), Page.image(dy: tick)), gridChanged: true)
        }
        try await waitFor { output.frames.last?.frameID == 42 }
        XCTAssertEqual(output.frames.map(\.frameID), [1, 42])
        presenter.receive(Page.capture(43, Page.image(dy: 14)), gridChanged: true)
        presenter.invalidate()
        await presenter.submit(first, task: 2, final: true)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(output.frames.map(\.frameID), [1, 42])
    }

    func testInFlightWorkCanBeWithdrawnBeforeFirstPaintWithoutCancellingAnotherWaiter() async throws {
        let first = try Page.frame(1)
        let output = Output(), presenter = make(first, output)
        let reference = AXPreviewWork.Reference(task: 1, frame: Page.capture(1, first.image),
            regions: [.paragraph(1):[Page.boxes[1]], .paragraph(2):[Page.boxes[2]], .image(0):[Page.boxes[3]]])
        let work = AXPreviewWork(reference: reference)
        presenter.begin(work)
        let task = Task { try await AXPreviewWork.run(work, key: .paragraph(2)) {
            try await Task.sleep(for: .seconds(5))
            return "removed"
        }}
        presenter.receive(Page.capture(2, Page.image(dy: 15, edit: 2)), gridChanged: false)
        try await waitFor { work.incomplete }
        let value = try await task.value
        XCTAssertNil(value)
        let kept = try await AXPreviewWork.run(work, key: .paragraph(1)) { "kept" }
        XCTAssertEqual(kept, "kept")
        XCTAssertEqual(output.changes.first?.1, false)
        XCTAssertTrue(output.frames.isEmpty)
        presenter.receive(Page.capture(3, Page.image(hide: [1, 2, 3])), gridChanged: true)
        try await waitFor { output.changes.last?.1 == true }
        let image = try await AXPreviewWork.run(work, key: .image(0)) { "image" }
        XCTAssertNil(image)
        XCTAssertTrue(output.frames.isEmpty)
        presenter.finish(task: 1)
    }

    func testIncompleteFinalKeepsVerifiedPaintButAuthoritativeRemovalClears() async throws {
        let first = try Page.frame(1)
        let output = Output(), presenter = make(first, output)
        await presenter.submit(first, task: 1, final: true)
        let none = try Page.frame(1, image: first.image, rows: [])
        await presenter.submit(none, task: 2, final: true, complete: false)
        XCTAssertEqual(output.frames.last?.axPaintCount, 4)
        await presenter.submit(none, task: 3, final: true)
        XCTAssertEqual(output.frames.last?.axPaintCount, 0)
    }

    func testSettledCollectionWithDisjointLineBoxesCannotEraseTheVisibleTable() async throws {
        let first = try Page.frame(1)
        let output = Output(), presenter = make(first, output)
        await presenter.submit(first, task: 1, final: true)
        let misaligned = try Page.frame(1, image: first.image, lineOffset: [0: 18, 1: 38, 2: 38, 3: 38])
        XCTAssertTrue(misaligned.axArtwork?.diagnostics.contains { $0.backgroundFailureDetail == "no_line_clip_pixels" } == true)
        let published = await presenter.submit(misaligned, task: 2, final: true)
        XCTAssertFalse(published)
        XCTAssertEqual(output.frames.last?.axPaintCount, 4)
        presenter.receive(Page.capture(2, Page.image(scrollbar: true)), gridChanged: false)
        try await waitFor { output.frames.last?.frameID == 2 }
        XCTAssertEqual(output.frames.last?.axPaintCount, 4)
        XCTAssertTrue(output.changes.isEmpty)
        presenter.receive(Page.capture(3, Page.image(edit: 2)), gridChanged: false)
        try await waitFor { output.frames.last?.frameID == 3 }
        XCTAssertEqual(output.frames.last?.axPaintCount, 3)
        XCTAssertEqual(output.changes.first?.0, 3)
    }

    func testPartlyUsableFinalReplacesOnlyTheLinesItCanDraw() async throws {
        let first = try Page.frame(1)
        let output = Output(), presenter = make(first, output)
        await presenter.submit(first, task: 1, final: true)
        let partial = try Page.frame(1, image: first.image, suffix: "!", lineOffset: [1: 38, 2: 38, 3: 38])
        await presenter.submit(partial, task: 2, final: true)
        let visible = try XCTUnwrap(output.frames.last)
        XCTAssertEqual(visible.axPreview?.carried, 3)
        XCTAssertEqual(Set(visible.translatedItems.map(\.translatedText)), ["검색!", "설정", "설명", "변경"])
    }

    func testUnchangedPaintWithLowContrastClipsDoesNotRequestAXForScrollbarAnimation() async throws {
        let first = try Page.frame(1, image: Page.image(hide: [2]))
        let output = Output(), presenter = make(first, output)
        await presenter.submit(first, task: 1, final: true)
        presenter.receive(Page.capture(2, Page.image(hide: [2], scrollbar: true)), gridChanged: false)
        try await waitFor { output.frames.last?.frameID == 2 }
        XCTAssertEqual(output.frames.last?.axPreview?.carried, 4)
        XCTAssertTrue(output.changes.isEmpty)
    }

    func testImageCropAndItsDisplayMaskMoveTogetherAndAreDroppedOnEdit() async throws {
        var first = try Page.frame(1, rows: [0, 1, 2])
        let crop = Page.boxes[3]
        let topLeft = CGRect(x: crop.minX, y: Page.bounds.height - crop.maxY, width: crop.width, height: crop.height)
        let image = try XCTUnwrap(first.image.cropping(to: topLeft))
        let item = MirrorItem(id: UUID(), translatedText: "이미지", presentation: .translated,
                              normalizedRect: CGRect(x: 0, y: 0, width: 0.5, height: 1),
                              background: .lightBackground, foreground: .darkText)
        let clip = crop.insetBy(dx: 2, dy: 1)
        first.imageOCRLayers = [.init(image: image, pixelBox: crop, items: [item], debugItems: [],
                                     displayPixelBoxes: [clip])]
        let output = Output(), presenter = make(first, output)
        await presenter.submit(first, task: 1, final: true)
        presenter.receive(Page.capture(2, Page.image(dy: 18)), gridChanged: true)
        try await waitFor { output.frames.last?.frameID == 2 }
        let moved = try XCTUnwrap(output.frames.last)
        XCTAssertEqual(moved.imageOCRLayers.first?.pixelBox, crop.offsetBy(dx: 0, dy: 18))
        XCTAssertEqual(moved.imageOCRLayers.first?.displayPixelBoxes, [clip.offsetBy(dx: 0, dy: 18)])
        XCTAssertTrue(moved.translatedItems.contains { $0.id == item.id })
        _ = try pixels(moved)
        presenter.receive(Page.capture(3, Page.image(dy: 18, edit: 3)), gridChanged: false)
        try await waitFor { output.frames.last?.frameID == 3 }
        XCTAssertTrue(output.frames.last!.imageOCRLayers.isEmpty)
        XCTAssertFalse(output.frames.last!.translatedItems.contains { $0.id == item.id })
    }

    func testUniformPatchCannotProveContentOnANewPage() throws {
        let original = try XCTUnwrap(AXPreviewPixels(Page.image(hide: [1])))
        let changed = try XCTUnwrap(AXPreviewPixels(Page.image(hide: [0, 1, 2, 3])))
        let tracker = AXPreviewTracking(original: original, areas: Page.boxes)
        XCTAssertTrue(tracker.placements(in: changed, allowScroll: true).isEmpty)
    }

    func testRepeatedRowsAndDisabledScrollDoNotGuessMovement() throws {
        let repeated = try XCTUnwrap(AXPreviewPixels(Page.image(repeating: true)))
        let moved = try XCTUnwrap(AXPreviewPixels(Page.image(dy: 14, repeating: true)))
        let tracker = AXPreviewTracking(original: repeated, areas: Page.boxes)
        XCTAssertEqual(tracker.placements(in: moved, allowScroll: true), [.init(index: 0, dy: 0)])
        let original = try XCTUnwrap(AXPreviewPixels(Page.image()))
        let shifted = try XCTUnwrap(AXPreviewPixels(Page.image(dy: 14)))
        let full = AXPreviewTracking(original: original, areas: Page.boxes)
        XCTAssertEqual(full.placements(in: shifted, allowScroll: false), [.init(index: 0, dy: 0)])
        let single = AXPreviewTracking(original: original, areas: [Page.boxes[1]])
        XCTAssertTrue(single.placements(in: shifted, allowScroll: true).isEmpty)
    }
}
#endif
