import CoreGraphics
import Foundation

/// A line is always projected from its *unpainted* capture. Never move a
/// previously moved rectangle, or sample an overlay as the next OCR input.
struct OCRLineProjection: Sendable {
    let tracking: AXPreviewTracking
    let size: CGSize

    init(pixels: AXPreviewPixels, rects: [CGRect], scale: CGFloat) {
        let size = CGSize(width: pixels.width, height: pixels.height)
        self.size = size
        let bounds = CGRect(origin: .zero, size: size)
        tracking = AXPreviewTracking(original: pixels, areas: rects.map {
            let box = CGRect(x: $0.minX * size.width, y: $0.minY * size.height,
                             width: $0.width * size.width, height: $0.height * size.height)
            // Include the end of the word. An appended digit can otherwise
            // leave every pixel inside the old OCR box unchanged.
            return box.insetBy(dx: -max(3 * scale, box.height * 0.4), dy: -scale)
                .integral.intersection(bounds)
        })
    }
}

extension MirrorItem {
    func movingOCR(by dy: Int, in size: CGSize) -> Self {
        guard dy != 0 else { return self }
        let shift = CGFloat(dy) / size.height
        return Self(id: id, translatedText: translatedText, presentation: presentation,
            normalizedRect: normalizedRect.offsetBy(dx: 0, dy: shift), background: background, foreground: foreground,
            sourceSelectionFragments: sourceSelectionFragments.map {
                .init(text: $0.text, normalizedRect: $0.normalizedRect.offsetBy(dx: 0, dy: shift))
            }, selectionGeometrySource: selectionGeometrySource?.mapped(
                to: CGRect(x: 0, y: CGFloat(dy), width: size.width, height: size.height), frameSize: size))
    }
}

struct OCRPreviewUpdate: Sendable {
    let frame: MirrorFrame
    let final: Bool
    let complete: Bool
}

struct OCRPreviewResult: Sendable {
    let frame: MirrorFrame
    let canonicalID: UInt64?
    let carried: Int
    let moved: Int
    let changed: Bool
}

/// Owns the expensive pixel comparisons off the main actor. Committed OCR
/// snapshots and partial-update references never depend on this history.
actor OCRPreviewWorker {
    private struct Source {
        let frame: MirrorFrame
        let pixels: AXPreviewPixels
        let translated: [MirrorItem]
        var projection: OCRLineProjection?
        let final: Bool
        let complete: Bool
    }
    private var history: [Source] = []
    private var live: (id: UInt64, pixels: AXPreviewPixels)?
    private let scale: CGFloat
    init(scale: CGFloat) { self.scale = scale }

    static func overlaps(_ box: CGRect, _ other: CGRect) -> Bool {
        let shared = box.intersection(other)
        return !shared.isNull && shared.width * shared.height >
            0.12 * min(box.width * box.height, other.width * other.height)
    }

    func compose(_ capture: AXPreviewCapture, update: OCRPreviewUpdate?, allowScroll: Bool,
                 provider: OCRProvider, force: Bool = false) -> OCRPreviewResult? {
        let pixels = live?.id == capture.id ? live?.pixels : AXPreviewPixels(capture.image)
        guard let pixels, !Task.isCancelled else { return nil }
        let changed = live?.pixels.data != pixels.data
        live = (capture.id, pixels)
        guard force || changed || update != nil else { return nil }
        if let update {
            let frame = update.frame
            let original = frame.frameID == capture.id ? pixels :
                history.first(where: { $0.frame.frameID == frame.frameID })?.pixels ?? AXPreviewPixels(frame.image)
            if let original, original.compatible(pixels) {
                history.removeAll { !$0.final || $0.frame.frameID == frame.frameID }
                history.insert(Source(frame: frame, pixels: original, translated: frame.translatedItems.filter(\.isTranslated),
                                      final: update.final, complete: update.complete), at: 0)
                // Keep one previous confirmed screen for a short reversal. At
                // very high resolutions avoid retaining another full bitmap.
                history = Array(history.prefix(update.complete && pixels.data.count > 32 * 1024 * 1024 ? 1 : 2))
            }
        }
        var items: [MirrorItem] = []
        var ids = Set<UUID>()
        var deferred: [MirrorItem] = []
        var debug: [OCRDebugItem] = []
        var carried = 0, moved = 0
        var canonical: UInt64?
        for index in history.indices {
            guard !Task.isCancelled else { return nil }
            let frame = history[index].frame
            let exact = frame.frameID == capture.id || history[index].pixels.data == pixels.data
            if index == 0 && exact {
                debug = frame.ocrDebugItems
                canonical = frame.frameID
                if history[index].complete {
                    items = frame.translatedItems
                    break
                }
                deferred = frame.translatedItems.filter { !$0.isTranslated }
            }
            let lines = history[index].translated
            guard !lines.isEmpty else { continue }
            if history[index].projection == nil && !exact {
                history[index].projection = OCRLineProjection(pixels: history[index].pixels,
                    rects: lines.map(\.normalizedRect), scale: scale)
            }
            let placements = history[index].projection?.tracking.placements(in: pixels, allowScroll: allowScroll)
                ?? lines.indices.map { .init(index: $0, dy: 0) }
            let size = CGSize(width: pixels.width, height: pixels.height)
            let higherPriority = items
            for placement in placements {
                let item = lines[placement.index].movingOCR(by: placement.dy, in: size)
                guard !ids.contains(item.id),
                      !higherPriority.contains(where: { Self.overlaps($0.normalizedRect, item.normalizedRect) }) else { continue }
                items.append(item)
                ids.insert(item.id)
                if !exact || index != 0 { carried += 1 }
                if placement.dy != 0 { moved += 1 }
            }
        }
        let painted = items
        items += deferred.filter { item in
            !ids.contains(item.id) && !painted.contains { Self.overlaps($0.normalizedRect, item.normalizedRect) }
        }
        let frame = MirrorFrame(image: capture.image, translatedItems: items, ocrDebugItems: debug,
                                frameID: capture.id, ocrProvider: provider)
        return OCRPreviewResult(frame: frame, canonicalID: canonical, carried: carried, moved: moved, changed: changed)
    }
}

/// One comparison in flight, one latest capture and one cumulative translation
/// update. A burst of cache hits cannot enqueue a redraw per line.
@MainActor final class OCRProgressivePresenter {
    let scope: AXProgressivePresenter.Scope
    private let worker: OCRPreviewWorker
    private let provider: OCRProvider
    private let display: (OCRPreviewResult) -> Void
    private var live: AXPreviewCapture
    private var pending: OCRPreviewUpdate?
    private var processing: Task<Void, Never>?
    private var invalidated = false
    private var dirty = false
    var busy: Bool { processing != nil }

    init(scope: AXProgressivePresenter.Scope, capture: AXPreviewCapture, provider: OCRProvider,
         display: @escaping (OCRPreviewResult) -> Void) {
        self.scope = scope
        self.worker = OCRPreviewWorker(scale: scope.scale)
        self.provider = provider
        self.display = display
        live = capture
        drain()
    }

    func invalidate() {
        invalidated = true
        processing?.cancel()
        pending = nil
    }

    func receive(_ capture: AXPreviewCapture) {
        guard !invalidated, capture.id > live.id else { return }
        live = capture
        drain()
    }

    func submit(_ update: OCRPreviewUpdate) {
        guard !invalidated else { return }
        pending = update
        drain()
    }

    private func drain() {
        dirty = true
        guard processing == nil else { return }
        processing = Task { [weak self] in
            guard let self else { return }
            defer { processing = nil }
            var missed = false
            while dirty && !invalidated {
                dirty = false
                let capture = live, update = pending
                pending = nil
                let result = await worker.compose(capture, update: update,
                    allowScroll: OCRScrollPreference.enabled(), provider: provider, force: missed)
                guard !invalidated, !Task.isCancelled else { return }
                if let result {
                    missed = capture.id != live.id
                    if !missed { display(result) }
                }
            }
        }
    }
}
