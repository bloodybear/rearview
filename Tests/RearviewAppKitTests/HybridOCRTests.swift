import AppKit
import XCTest
@testable import Rearview

@MainActor final class HybridOCRTests: XCTestCase {
    private let box = CGRect(x: 0.1, y: 0.4, width: 0.6, height: 0.12)

    private func line(_ text: String, _ confidence: Float, _ rect: CGRect? = nil) -> RecognizedLine {
        RecognizedLine(sourceText: text, normalizedRect: rect ?? box, confidence: confidence,
            background: .lightBackground, foreground: .darkText)
    }

    private func batch(_ lines: [RecognizedLine]) -> OCRService.RecognitionBatch {
        .init(lines: lines, debugItems: lines.map { .init(id: $0.id, status: .translationPending, rawText: $0.sourceText,
            confidence: $0.confidence, recognitionLanguages: [], normalizedRect: $0.normalizedRect) },
            rawObservationCount: lines.count, missingCandidateCount: 0, confidenceRejected: [])
    }

    private func merge(_ v: [RecognizedLine], _ y: [RecognizedLine], regions: [CGRect]? = nil) -> HybridOCRReconciliation.Result {
        HybridOCRReconciliation.merge(vision: batch(v), yomi: batch(y), size: OCRPreviewFixture.size,
                                     regions: regions, direction: .japaneseToKorean, includesEnglish: false)
    }

    private func preview(moved: Int = 0) -> OCRPreviewResult {
        let input = OCRPreviewFixture.capture(1)
        return OCRPreviewResult(frame: OCRPreviewFixture.frame(input, []), canonicalID: nil,
                               carried: 0, moved: moved)
    }

    func testPreviewBoundsAndConfirmationRespectTheHybridPreset() {
        for timing in [HybridTiming.balanced, .responsive, .efficient] {
            var input = preview(moved: 3)
            input.exposedBand = CGRect(x: 0, y: 0, width: 1, height: 0.18)
            let large = HybridOCRPlan(input, first: false, scene: false, continuous: true, timing: timing)
            XCTAssertEqual(large.roi, input.exposedBand)
            XCTAssertEqual(large.delay, .milliseconds(timing.motionDelay))
            input.confirmedCount = 4
            input.confirmedVisible = 3
            let small = HybridOCRPlan(input, first: false, scene: false, continuous: true, timing: timing, partial: false)
            XCTAssertNil(small.roi)
            XCTAssertEqual(small.delay, .milliseconds(timing.localDelay))
            var schedule = OCRRefreshSchedule()
            let start = ContinuousClock.now
            schedule.started(.full, at: start)
            let remaining = schedule.hybridYomiWait(for: .partial, fullMilliseconds: timing.previewFull,
                partialMilliseconds: timing.previewPartial, floor: timing.previewFloor, now: start)
            XCTAssertEqual(remaining, .milliseconds(max(timing.previewPartial, timing.previewFloor)))
        }
    }

    func testColdStartAndContinuousEditsHaveSeparateBudgets() {
        var input = preview()
        let first = HybridOCRPlan(input, first: true, scene: false)
        XCTAssertEqual(first.budget, 4)
        XCTAssertEqual(first.delay, .zero)
        XCTAssertEqual(first.minimumConfidence, 0.90)
        input.localEdit = true
        let edit = HybridOCRPlan(input, first: false, scene: false)
        XCTAssertEqual(edit.delay, .zero)
        XCTAssertEqual(edit.budget, 0)
        let typing = HybridOCRPlan(input, first: false, scene: false, continuous: true)
        XCTAssertGreaterThan(typing.delay, .milliseconds(150))
        XCTAssertEqual(typing.budget, 0)
        input = preview(moved: 3)
        input.exposedBand = CGRect(x: 0, y: 0, width: 1, height: 0.12)
        input.confirmedCount = 4
        input.confirmedVisible = 3
        let covered = HybridOCRPlan(input, first: false, scene: false)
        XCTAssertEqual(covered.budget, 0)
        XCTAssertEqual(covered.delay, .zero)
        let burst = HybridOCRPlan(input, first: false, scene: false, continuous: true)
        XCTAssertEqual(burst.delay, .milliseconds(190))
        XCTAssertEqual(burst.budget, 0)
        input.confirmedVisible = 2
        let scroll = HybridOCRPlan(input, first: false, scene: false)
        XCTAssertEqual(scroll.budget, 8)
        XCTAssertEqual(scroll.roi, input.exposedBand)
        XCTAssertEqual(scroll.delay, .milliseconds(320))
    }

    func testBudgetCountsOnlyDistinctUncachedTargetLinesAndExcludesCroppedWords() {
        let cached = line("既存", 0.85)
        var candidates = (0..<8).map { line("価格\($0)", 0.92) }
        candidates += [line("価格0", 0.92), cached, line("低い", 0.62), line("Not selected", 1),
                       line("一部", 1, CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1))]
        let eligible = HybridOCRLines.eligible(batch(candidates), roi: CGRect(x: 0, y: 0.2, width: 1, height: 0.6),
            height: 500, direction: .japaneseToKorean, includesEnglish: false)
        XCTAssertFalse(eligible.contains { ["一部", "Not selected"].contains($0.sourceText) })
        let plan = HybridOCRPlan(preview(), first: true, scene: false)
        let chosen = HybridOCRLines.select(eligible, occupied: [], plan: plan, cached: [HybridOCRText(cached)])
        XCTAssertEqual(Set(chosen.map(\.sourceText)).count, 5)
        XCTAssertTrue(chosen.contains { $0.id == cached.id })
        XCTAssertFalse(chosen.contains { $0.sourceText == "低い" })
        XCTAssertTrue(HybridOCRLines.select(eligible, occupied: [box], plan: plan, cached: []).isEmpty)
    }

    func testSparseScrollLimitsBothShortLabelsAndLongProse() {
        var input = preview(moved: 2)
        input.confirmedCount = 9
        input.confirmedVisible = 4
        let plan = HybridOCRPlan(input, first: false, scene: false)
        let labels = (0..<21).map { line("列\($0)", 0.81) }
        XCTAssertEqual(HybridOCRLines.select(labels, occupied: [], plan: plan, cached: []).count, 16)
        let prose = labels.map { line(String(repeating: "確認", count: 30) + $0.sourceText, 0.91) }
        let selected = HybridOCRLines.select(prose, occupied: [], plan: plan, cached: [])
        XCTAssertEqual(selected.count, 5)
        XCTAssertLessThanOrEqual(selected.reduce(0) { $0 + $1.sourceText.count }, 320)
    }

    func testArbitrationRetainsConfidentVisionAndRequiresUniqueGeometry() {
        let weak = line("参照先が変更", 0.6), certain = line("参照先を変更", 0.95)
        let fix = line("参照先を変更する", 0.97, box.insetBy(dx: 0.01, dy: 0.01))
        let result = merge([weak], [fix])
        XCTAssertEqual(result.added, [fix.id])
        XCTAssertEqual(result.replaced, [weak.id])
        XCTAssertEqual(result.batch.lines.first?.normalizedRect, fix.normalizedRect)
        XCTAssertEqual(result.batch.lines.first?.ocrProvider, .yomi)
        XCTAssertEqual(result.batch.debugItems.map(\.id), [fix.id])
        XCTAssertTrue(merge([certain], [fix]).added.isEmpty)
        XCTAssertTrue(merge([weak], [line("参照 先が 変更", 1)]).added.isEmpty)
        XCTAssertTrue(merge([weak], [line("修正", 0.89)]).added.isEmpty)
        XCTAssertTrue(merge([weak], [line("修正", 1, box.offsetBy(dx: 0, dy: 0.06))]).added.isEmpty)
        XCTAssertTrue(merge([weak], [fix, line("追加", 0.4)]).added.isEmpty)
        XCTAssertTrue(merge([weak, certain], [fix]).added.isEmpty)
        XCTAssertTrue(merge([line("metadata", 0.5)], [fix]).added.isEmpty)
        XCTAssertTrue(merge([weak], [line("123", 1)]).added.isEmpty)
    }

    func testYomiFillsOnlyInsideTheFreshRegionAndNeverAcrossCellBoundaries() {
        let vision = line("上の行", 0.91, box.offsetBy(dx: 0, dy: 0.25))
        let yomi = line("下の行", 0.96)
        let whole = merge([vision], [yomi])
        XCTAssertEqual(whole.batch.lines.map(\.id), [vision.id, yomi.id])
        XCTAssertTrue(whole.replaced.isEmpty)
        let region = OCRPartialSnapshot.pixels(box, size: OCRPreviewFixture.size)
        XCTAssertTrue(merge([vision], [yomi], regions: [region.insetBy(dx: 2, dy: 2)]).added.isEmpty)
        XCTAssertEqual(merge([vision], [yomi], regions: [region]).added, [yomi.id])
        let left = line("左", 0.7, CGRect(x: 0.1, y: 0.4, width: 0.29, height: 0.12))
        let right = line("右", 0.6, CGRect(x: 0.4, y: 0.4, width: 0.30, height: 0.12))
        XCTAssertTrue(merge([left, right], [yomi]).added.isEmpty)
    }

    func testMixedLineCorrectionAndSavedGeometryDoNotDependOnTheCurrentProvider() throws {
        let d = UserDefaults.standard
        let keys = [OCRFontCorrection.key(.vision), OCRFontCorrection.key(.yomi),
                    OCRProvider.defaultsKey, OCRProfile.confirmation.fontKey, OCRProfile.preview.fontKey]
        let old = keys.map { d.object(forKey: $0) }
        defer { for (key, value) in zip(keys, old) { d.set(value, forKey: key) } }
        OCRProvider.vision.save()
        d.set(80, forKey: keys[0])
        d.set(135, forKey: keys[1])
        let image = OCRPreviewFixture.capture(1, blank: true).image
        let items = [OCRProvider.vision, .yomi].enumerated().map { i, provider in
            MirrorItem(id: UUID(), translatedText: "테스트", presentation: .translated,
                       normalizedRect: box.offsetBy(dx: 0, dy: i == 0 ? 0.25 : -0.25),
                       background: .lightBackground, foreground: .darkText, ocrProvider: provider)
        }
        let layer = AXImageOCRSavedLayer(AXImageOCRLayer(image: image, pixelBox: CGRect(origin: .zero, size: OCRPreviewFixture.size),
            items: items, debugItems: [], ocrProvider: .vision))
        let saved = try JSONDecoder().decode(AXImageOCRSavedLayer.self, from: JSONEncoder().encode(layer))
        let restored = try XCTUnwrap(saved.restore(source: image))
        XCTAssertEqual(restored.items.map(\.ocrProvider), [.vision, .yomi])
        let view = NativeTranslationMirrorView(frame: CGRect(origin: .zero, size: OCRPreviewFixture.size))
        view.setRenderingActive(true)
        let frame = MirrorFrame(image: image, translatedItems: restored.items, frameID: 1, ocrProvider: .vision)
        view.frameSnapshot = frame
        func height(_ index: Int) throws -> CGFloat {
            try XCTUnwrap(view.renderedFragmentsForTesting(items[index].id).first?.rect.height)
        }
        let vision = try height(0), yomi = try height(1)
        XCTAssertGreaterThan(yomi, vision * 1.3)
        d.set(85, forKey: keys[1])
        view.frameSnapshot = frame
        XCTAssertEqual(try height(0), vision)
        XCTAssertLessThan(try height(1), yomi * 0.8)
        d.set(135, forKey: OCRProfile.confirmation.fontKey)
        d.set(80, forKey: OCRProfile.preview.fontKey)
        OCRProviderChoice.hybrid.save()
        let hybrid = MirrorFrame(image: image, translatedItems: restored.items, frameID: 2)
        OCRProvider.yomi.save()
        view.frameSnapshot = hybrid
        XCTAssertGreaterThan(try height(0), try height(1) * 1.3)
        view.frameSnapshot = frame
        XCTAssertEqual(try height(0), vision)

    }

    func testOpaquePreviewMatchesLayeredArtworkAndSwitchingOpacityRebuildsLayers() throws {
        let input = OCRPreviewFixture.capture(1)
        var lines = OCRPreviewFixture.lines()
        lines[1].ocrProvider = .yomi
        let normal = OCRPreviewFixture.frame(input, lines)
        var direct = normal
        direct.isTransientOCR = true
        let view = NativeTranslationMirrorView(frame: CGRect(origin: .zero, size: OCRPreviewFixture.size))
        view.setRenderingActive(true)
        func pixels(_ frame: MirrorFrame, opacity: CGFloat) throws -> Data {
            view.backgroundOpacity = opacity
            view.frameSnapshot = frame
            let bitmap = try XCTUnwrap(view.compositedImage()?.cgImage(forProposedRect: nil, context: nil, hints: nil))
            return try XCTUnwrap(FramePixels(bitmap)).data
        }
        let layered = try pixels(normal, opacity: 1)
        let fragments = lines.map { view.renderedFragmentsForTesting($0.id).map(\.rect) }
        let flattened = try pixels(direct, opacity: 1)
        XCTAssertEqual(fragments, lines.map { view.renderedFragmentsForTesting($0.id).map(\.rect) })
        XCTAssertEqual(layered.count, flattened.count)
        let differences = zip(layered, flattened).map { abs(Int($0) - Int($1)) }
        XCTAssertLessThanOrEqual(differences.max() ?? 0, 2)
        let transparent = try pixels(direct, opacity: 0.45)
        XCTAssertNotEqual(transparent, flattened)
        XCTAssertEqual(try pixels(normal, opacity: 0.45), transparent)
        XCTAssertEqual(try pixels(direct, opacity: 1), flattened)
    }
}
