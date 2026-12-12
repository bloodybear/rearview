import AppKit
import XCTest
@testable import Rearview

struct OCRPreviewFixture {
    static let size = CGSize(width: 400, height: 300)
    static let boxes = [CGRect(x: 40, y: 260, width: 100, height: 20),
                        CGRect(x: 40, y: 160, width: 100, height: 20),
                        CGRect(x: 40, y: 80, width: 100, height: 20)]
    static func capture(_ id: UInt64, shift: Int = 0, edited: Int? = nil,
                        dx: Int = 0, blank: Bool = false, repeating: Bool = false, tiny: Bool = false) -> AXPreviewCapture {
        let context = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 1600,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        context.setFillColor(gray: 0, alpha: 1)
        if !blank {
            for (i, box) in boxes.enumerated() {
                let rect = box.offsetBy(dx: CGFloat(dx), dy: i == 0 ? 0 : CGFloat(shift))
                for x in stride(from: 0, to: 92, by: 11) {
                    context.fill(CGRect(x: rect.minX + CGFloat(x), y: rect.minY,
                                        width: repeating ? 4 : CGFloat(2 + i * 2), height: rect.height))
                }
                if edited == i {
                    context.fill(CGRect(x: rect.maxX + 2, y: rect.minY, width: tiny ? 1 : 3, height: tiny ? 1 : 15))
                }
            }
        }
        return .init(image: context.makeImage()!, id: id, receivedAt: id)
    }

    static func lines() -> [RecognizedLine] {
        boxes.enumerated().map { i, rect in
            let normalized = CGRect(x: rect.minX / size.width, y: rect.minY / size.height,
                width: rect.width / size.width, height: rect.height / size.height)
            let fragment = RecognizedTextFragment(text: "日", normalizedRect: normalized)
            return RecognizedLine(sourceText: "日本語\(i)", normalizedRect: normalized, confidence: 0.95,
                background: .lightBackground, foreground: .darkText, selectionFragments: [fragment],
                selectionGeometrySource: OCRSelectionGeometrySource(fragments: [fragment]))
        }
    }

    static func frame(_ input: AXPreviewCapture, _ lines: [RecognizedLine], count: Int = 3) -> MirrorFrame {
        let items = makeMirrorItems(frameID: input.id, recognizedLines: lines, translations:
            lines.prefix(count).map { MirrorTranslation(frameID: input.id, line: $0, translatedText: "번역") })
        return MirrorFrame(image: input.image, translatedItems: items, frameID: input.id)
    }
}

@MainActor final class OCRProgressivePresenterTests: XCTestCase {
    typealias Fixture = OCRPreviewFixture

    func testPixelsCertifyMovingRowsAndSelectionButNotTheFixedHeader() async throws {
        let worker = OCRPreviewWorker(scale: 2)
        let initial = Fixture.capture(1), next = Fixture.capture(2, shift: 31)
        let lines = Fixture.lines()
        let source = Fixture.frame(initial, lines)
        _ = await worker.compose(initial, update: .init(frame: source, final: true, complete: true),
                                 allowScroll: true, provider: .vision)
        let result = await worker.compose(next, update: nil, allowScroll: true, provider: .vision)
        let output = try XCTUnwrap(result)
        XCTAssertEqual(output.moved, 2)
        let band = try XCTUnwrap(output.exposedBand)
        XCTAssertEqual(band.minY, 0)
        XCTAssertGreaterThan(band.height, 31.0 / 300)
        XCTAssertEqual(output.carried, 3)
        XCTAssertTrue(output.frame.image === next.image)
        XCTAssertNil(output.canonicalID)
        XCTAssertEqual(output.frame.translatedItems.map(\.id), lines.map(\.id))
        for (i, item) in output.frame.translatedItems.enumerated() {
            let y = lines[i].normalizedRect.minY + (i == 0 ? 0 : 31.0 / 300)
            XCTAssertEqual(item.normalizedRect.minY, y, accuracy: 1e-6)
            XCTAssertEqual(try XCTUnwrap(item.sourceSelectionFragments.first).normalizedRect.minY, y, accuracy: 1e-6)
            XCTAssertEqual(try XCTUnwrap(item.selectionGeometrySource?.fragments().first).normalizedRect.minY, y, accuracy: 1e-6)
        }
        let disabled = await worker.compose(Fixture.capture(3, shift: -12), update: nil, allowScroll: false, provider: .vision)
        XCTAssertEqual(disabled?.frame.translatedItems.map(\.id), [lines[0].id])
    }

    func testAppendDeletionHorizontalMovementAndReversal() async {
        let worker = OCRPreviewWorker(scale: 1)
        let initial = Fixture.capture(1), lines = Fixture.lines()
        let source = Fixture.frame(initial, lines)
        _ = await worker.compose(initial, update: .init(frame: source, final: true, complete: true),
                                 allowScroll: true, provider: .vision)
        let edit = await worker.compose(Fixture.capture(2, edited: 2), update: nil, allowScroll: true, provider: .vision)
        XCTAssertEqual(edit?.frame.translatedItems.map(\.id), Array(lines.prefix(2).map(\.id)))
        XCTAssertEqual(edit?.damage?.reference, 1)
        XCTAssertEqual(edit?.damage?.input, 2)
        XCTAssertEqual(edit?.damage?.regions.count, 1)
        let moved = await worker.compose(Fixture.capture(3, dx: 25), update: nil, allowScroll: true, provider: .vision)
        XCTAssertEqual(moved?.frame.translatedItems.count, 0)
        let blank = Fixture.capture(4, blank: true)
        let cleared = await worker.compose(blank, update: .init(frame: Fixture.frame(blank, []), final: true, complete: true),
                                           allowScroll: true, provider: .vision)
        XCTAssertEqual(cleared?.frame.translatedItems.count, 0)
        let reversed = await worker.compose(Fixture.capture(5), update: nil, allowScroll: true, provider: .vision)
        XCTAssertEqual(reversed?.frame.translatedItems.map(\.id), lines.map(\.id))
    }

    func testLatestRestoredScreenSurvivesANewRecognitionWithoutChangingTheReference() async throws {
        let worker = OCRPreviewWorker(scale: 1)
        let first = Fixture.capture(1), second = Fixture.capture(2, edited: 1)
        for input in [first, second] {
            _ = await worker.compose(input, update: .init(frame: Fixture.frame(input, Fixture.lines()),
                final: true, complete: true), allowScroll: true, provider: .vision)
        }
        let restored = await worker.compose(Fixture.capture(3), update: nil, allowScroll: true, provider: .vision)
        XCTAssertEqual(restored?.canonicalID, 1)
        let next = Fixture.capture(4, edited: 2)
        let moving = await worker.compose(next, update: nil, allowScroll: true, provider: .vision)
        XCTAssertEqual(moving?.damage?.reference, 2)
        _ = await worker.compose(next, update: .init(frame: Fixture.frame(next, Fixture.lines()),
            final: true, complete: true), allowScroll: true, provider: .vision)
        let again = await worker.compose(Fixture.capture(5), update: nil, allowScroll: true, provider: .vision)
        XCTAssertEqual(again?.canonicalID, 1)
        XCTAssertTrue(try XCTUnwrap(again?.hasCompleteMatch))
    }

    func testPartialResultsDoNotCoverValidTranslationsWithPendingSource() async throws {
        let worker = OCRPreviewWorker(scale: 1)
        let initial = Fixture.capture(1), next = Fixture.capture(2, edited: 0)
        let lines = Fixture.lines()
        _ = await worker.compose(initial, update: .init(frame: Fixture.frame(initial, lines), final: true, complete: true),
                                 allowScroll: true, provider: .vision)
        let fresh = Fixture.lines()
        let result = await worker.compose(next, update: .init(frame: Fixture.frame(next, fresh, count: 1),
            final: false, complete: false), allowScroll: true, provider: .vision)
        let items = try XCTUnwrap(result?.frame.translatedItems)
        XCTAssertEqual(items.map(\.id), [fresh[0].id, lines[1].id, lines[2].id])
        XCTAssertTrue(items.allSatisfy(\.isTranslated))
        let late = await worker.compose(Fixture.capture(3, blank: true), update: .init(frame: Fixture.frame(next, fresh),
            final: true, complete: true), allowScroll: true, provider: .vision)
        XCTAssertEqual(late?.frame.translatedItems.count, 0)
        XCTAssertEqual(late?.frame.frameID, 3)
    }

    func testAmbiguousRepeatingCellsCannotVoteForScroll() async {
        let worker = OCRPreviewWorker(scale: 1)
        let initial = Fixture.capture(1, repeating: true)
        _ = await worker.compose(initial, update: .init(frame: Fixture.frame(initial, Fixture.lines()), final: true, complete: true),
                                 allowScroll: true, provider: .vision)
        let result = await worker.compose(Fixture.capture(2, shift: 31, repeating: true), update: nil, allowScroll: true, provider: .vision)
        XCTAssertEqual(result?.moved, 0)
        XCTAssertEqual(result?.carried, 1)
    }
}
