#if DEBUG
import AppKit
import ImageIO
import XCTest
@testable import NotionAXCore
@testable import Rearview

/// Optional replay of recorded AX collection pairs. Only explicitly linked
/// references are compared. A saved collection is not evidence of a live draw.
@MainActor final class TranslationContinuityReplayTests: XCTestCase {
    private func snapshot(_ rows: [RefreshTraceRow], root: URL, image: CGImage,
                          id: UInt64) throws -> (MirrorFrame, SessionCoordinator.AXFrameSnapshot, AXBodyScope) {
        let files = Dictionary(rows.filter { $0.event == "asset" }.compactMap { row -> (String, String)? in
            guard let name = row.fields["label"], let file = row.fields["file"] else { return nil }
            return (name, file)
        }, uniquingKeysWith: { $1 })
        func data(_ name: String) throws -> Data {
            try Data(contentsOf: root.appendingPathComponent(XCTUnwrap(files[name])))
        }
        let snapshot = try AXExtractionSnapshot(nodes: data("ax-nodes.json"), selected: data("ax-selected.json"),
            paragraphs: data("ax-paragraphs.json"), metadata: data("ax-metadata.json"))
        let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot.metadata) as? [String: Any])
        let region = try XCTUnwrap(metadata["selectionRegion"] as? [String: Double])
        let selection = CGRect(x: try XCTUnwrap(region["x"]), y: try XCTUnwrap(region["y"]),
                               width: try XCTUnwrap(region["width"]), height: try XCTUnwrap(region["height"]))
        let size = CGSize(width: image.width, height: image.height)
        let scope = AXBodyScope(generation: 1, processID: 1, windowID: 1, window: selection,
                                selection: selection, pixels: size, direction: "recorded", protection: false)
        var frame = SessionCoordinator.AXFrameSnapshot(snapshot: snapshot, image: image, frameID: id, receivedAt: id)
        if files["yomi-recognition.json"] != nil {
            let lines = try JSONDecoder().decode([YomiOCRResult.Line].self, from: data("yomi-recognition.json"))
            let input = AXYomiAlignment.Prepared(result: .init(reason: "prepared"), lines: Array(lines.enumerated()))
            let local = AXYomiTraceReplayTests.localReuse(rows, region: selection, pixels: size)
            frame.renderingSnapshot = AXYomiAlignment().finish(input, snapshot: snapshot, selection: selection,
                                                              localReuse: local).snapshot
        }
        let entries = try JSONDecoder().decode([AXParagraphTranslation].self, from: data("ax-translations.json"))
        let art = AXLineRendering.build(.init(frame: frame, entries: entries), trackPreview: true)
        var result = MirrorFrame(image: image, translatedItems: art.items, frameID: id)
        result.axArtwork = art
        return (result, frame, scope)
    }

    func testRecordedPartialAndScrollPairs() async throws {
        guard let paths = ProcessInfo.processInfo.environment["REARVIEW_CONTINUITY_TRACES"] else {
            throw XCTSkip("Requires local refresh traces")
        }
        for path in paths.split(separator: ":") {
            let root = URL(fileURLWithPath: String(path))
            let journal = try Data(contentsOf: root.appendingPathComponent("events.jsonl"))
            let rows = try journal.split(separator: 10).map { try JSONDecoder().decode(RefreshTraceRow.self, from: Data($0)) }
            let captures = Dictionary(grouping: rows.filter { $0.event == "capture" }, by: \.capture)
            let tasks = Dictionary(grouping: rows.filter { $0.task != nil }, by: \.task)
            let applied = rows.filter { $0.event == "ax.actual" }
            var pairs = 0
            for actual in applied where ["partial", "scroll"].contains(actual.fields["strategy"] ?? "") {
                guard let events = tasks[actual.task],
                      let plan = events.last(where: { $0.event == "ax.plan" }),
                      let reference = plan.fields["referenceCapture"],
                      let previous = applied.last(where: { $0.capture == reference && $0.sequence < plan.sequence }),
                      let earlier = tasks[previous.task],
                      let base = captures[reference]?.first, let next = captures[actual.capture]?.first,
                      let scale = Double(next.fields["scale"] ?? "") else { continue }
                func image(_ row: RefreshTraceRow) throws -> CGImage {
                    let url = root.appendingPathComponent(try XCTUnwrap(row.fields["image"]))
                    let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
                    return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
                }
                let (before, _, scope) = try snapshot(earlier, root: root, image: image(base), id: 1)
                let (after, observed, _) = try snapshot(events, root: root, image: image(next), id: 2)
                let detector = ChangeDetector()
                _ = detector.analyze(before.image, scale: scale)
                let old = detector.samples
                let change = detector.analyze(after.image, scale: scale)
                let hint = LocalPaintChange(change, size: scope.pixels, previous: old, current: detector.samples)
                let request = AXPreviewRequest(capture: .init(image: after.image, id: 2, receivedAt: 2),
                    latest: .init(frame: before, task: 1, final: true), history: [], displayed: before.image,
                    publishing: false, opacity: 1, allowScroll: true, excluded: [], documentTask: 1)
                guard case var .composite(projected) = await AXPreviewWorker().render(request) else { continue }
                let view = NativeTranslationMirrorView(frame: CGRect(origin: .zero, size: scope.pixels))
                view.setRenderingActive(true)
                let owner = TranslationContinuity()
                var initial = before
                initial.continuity = owner
                view.frameSnapshot = initial
                _ = view.presentedImageForTesting()
                owner.admit(hint, id: 2, at: 1)
                if projected.axPreview?.moved ?? 0 > 0 { owner.clear(2, reason: "scroll") }
                projected.continuity = owner
                view.frameSnapshot = projected
                _ = view.presentedImageForTesting()
                let held = view.heldLinesForTesting.count
                if actual.fields["strategy"] == "scroll" { XCTAssertEqual(held, 0) }
                let panels = observed.snapshot.documentSurfaces.flatMap { surface in
                    surface.dialogBoxes.map { AXBodyRetention.pixel($0.cgRect, scope: scope) }
                }
                owner.exclude(panels, id: 2)
                let work = AXPreviewWork(task: 2, frame: observed, scope: scope, images: [])
                owner.recognizeAX(observed, regions: work.reference.regions)
                _ = view.presentedImageForTesting()
                let retained = view.heldLinesForTesting.count
                let changed = view.heldLinesForTesting.filter(\.changed).count
                for patch in view.heldLinesForTesting {
                    XCTAssertFalse(panels.contains { $0.intersects(patch.box) })
                }
                owner.finish(2, failed: false)
                var completed = after
                completed.continuity = owner
                view.frameSnapshot = completed
                let final = try XCTUnwrap(FramePixels(XCTUnwrap(view.presentedImageForTesting())))
                view.frameSnapshot = after
                let direct = try XCTUnwrap(FramePixels(XCTUnwrap(view.presentedImageForTesting())))
                XCTAssertTrue(final.data == direct.data)
                XCTAssertFalse(owner.isPending)
                pairs += 1
                print("Continuity \(root.lastPathComponent.prefix(6)) \(reference) → \(actual.capture ?? "?") \(change.motion.kind) clips \(before.axPaintCount) exact \(projected.axPaintCount) held \(held) observed \(retained) changed \(changed)")
            }
            XCTAssertGreaterThan(pairs, 0)
        }
    }
}
#endif
