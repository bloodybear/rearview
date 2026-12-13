import CoreGraphics
import Foundation

/// A line is always projected from its *unpainted* capture. Never move a
/// previously moved rectangle, or sample an overlay as the next OCR input.
struct OCRLineProjection: Sendable {
    let tracking: AXPreviewTracking
    let areas: [CGRect]
    let size: CGSize

    init(pixels: FramePixels, rects: [CGRect], scale: CGFloat) {
        let size = CGSize(width: pixels.width, height: pixels.height)
        self.size = size
        let bounds = CGRect(origin: .zero, size: size)
        areas = rects.map {
            let box = CGRect(x: $0.minX * size.width, y: $0.minY * size.height,
                             width: $0.width * size.width, height: $0.height * size.height)
            // Include the end of the word. An appended digit can otherwise
            // leave every pixel inside the old OCR box unchanged.
            return box.insetBy(dx: -max(3 * scale, box.height * 0.4), dy: -scale)
                .integral.intersection(bounds)
        }
        tracking = AXPreviewTracking(original: pixels, areas: areas)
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
                to: CGRect(x: 0, y: CGFloat(dy), width: size.width, height: size.height), frameSize: size),
            ocrProvider: ocrProvider, recognizedSource: recognizedSource)
    }
}

struct OCRPreviewUpdate: Sendable {
    let frame: MirrorFrame
    let final: Bool
    let complete: Bool
    var provisional = false
}

struct OCRPreviewResult: Sendable {
    let frame: MirrorFrame
    let canonicalID: UInt64?
    let carried: Int
    let moved: Int
    var confirmedCount = 0
    var confirmedVisible = 0
    var localEdit = false
    var exposedBand: CGRect?
    var hasCompleteMatch = false
    var finishedCurrent = false
}

/// Owns the expensive pixel comparisons off the main actor. Committed OCR
/// snapshots and partial-update references never depend on this history.
actor OCRPreviewWorker {
    private struct Source {
        let frame: MirrorFrame
        let pixels: FramePixels
        let translated: [MirrorItem]
        var projection: OCRLineProjection?
        let final: Bool
        let complete: Bool
        let provisional: Bool
    }
    private var history: [Source] = []
    private var lastCompleteDisplay: UInt64?
    private var live: (id: UInt64, pixels: FramePixels)?
    private let scale: CGFloat
    init(scale: CGFloat) { self.scale = scale }

    static func overlaps(_ box: CGRect, _ other: CGRect) -> Bool {
        let shared = box.intersection(other)
        return !shared.isNull && shared.width * shared.height >
            0.12 * min(box.width * box.height, other.width * other.height)
    }

    private static func exposedBand(_ placements: [AXPreviewTracking.Placement], lines: [MirrorItem],
                                    height: Int) -> CGRect? {
        let moving = placements.filter { $0.dy != 0 }
        guard let first = moving.first, moving.count >= 2, moving.allSatisfy({ $0.dy == first.dy }),
              abs(first.dy) > 4, abs(first.dy) * 2 < height else { return nil }
        let heights = moving.map { lines[$0.index].normalizedRect.height * CGFloat(height) }.sorted()
        let depth = min(1, (CGFloat(abs(first.dy)) + max(24, ceil(heights[heights.count / 2]))) / CGFloat(height))
        // OCR ROIs are normalized, origin at the bottom left.
        return CGRect(x: 0, y: first.dy > 0 ? 0 : 1 - depth, width: 1, height: depth)
    }

    func compose(_ capture: AXPreviewCapture, update: OCRPreviewUpdate?, allowScroll: Bool,
                 provider: OCRProvider) -> OCRPreviewResult? {
        let pixels = live?.id == capture.id ? live?.pixels : FramePixels(capture.image)
        guard let pixels, !Task.isCancelled else { return nil }
        live = (capture.id, pixels)
        if let update {
            let frame = update.frame
            let original = frame.frameID == capture.id ? pixels :
                history.first(where: { $0.frame.frameID == frame.frameID })?.pixels ?? FramePixels(frame.image)
            if let original, original.compatible(pixels) {
                let source = Source(frame: frame, pixels: original, translated: frame.translatedItems.filter(\.isTranslated),
                                    final: update.final, complete: update.complete, provisional: update.provisional)
                let large = pixels.data.count > 32 * 1024 * 1024
                var confirmed = history.filter { !$0.provisional }
                var temporary = history.filter(\.provisional)
                if update.provisional {
                    temporary.removeAll { $0.frame.frameID == frame.frameID }
                    temporary.insert(source, at: 0)
                } else {
                    confirmed.removeAll { !$0.final || $0.frame.frameID == frame.frameID }
                    // A → B → A → C should keep A for the next reversal.
                    // Only change eviction order when inserting C, leaving
                    // B as the recognition reference during the return to A.
                    if let index = confirmed.firstIndex(where: { $0.frame.frameID == lastCompleteDisplay }), index > 0 {
                        let visible = confirmed.remove(at: index)
                        confirmed.insert(visible, at: 0)
                    }
                    confirmed.insert(source, at: 0)
                    if update.complete { temporary.removeAll() }
                }
                // Always prefer confirmed text. Bound the additional history
                // on large displays, retaining the last complete screen while
                // translations are still pending.
                history = Array(confirmed.prefix(update.complete && large ? 1 : 2)) + temporary.prefix(large ? 1 : 2)
            }
        }
        // Returning to an identical confirmed screen is common when the
        // user scrolls back or reopens a panel. Reuse its complete geometry,
        // including untranslated selection and debug data, without promoting
        // it to the comparison baseline.
        if let exact = history.first(where: {
            $0.complete && ($0.frame.frameID == capture.id || $0.pixels.data == pixels.data)
        }) {
            lastCompleteDisplay = exact.frame.frameID
            var frame = MirrorFrame(image: capture.image, translatedItems: exact.frame.translatedItems,
                ocrDebugItems: exact.frame.ocrDebugItems, frameID: capture.id, ocrProvider: provider)
            frame.isTransientOCR = exact.frame.frameID != capture.id
            return OCRPreviewResult(frame: frame, canonicalID: exact.frame.frameID,
                carried: exact.frame.frameID == capture.id ? 0 : exact.translated.count, moved: 0,
                confirmedCount: exact.translated.count, confirmedVisible: exact.translated.count,
                hasCompleteMatch: true)
        }
        var items: [MirrorItem] = []
        var ids = Set<UUID>()
        var deferred: [MirrorItem] = []
        var debug: [OCRDebugItem] = []
        var carried = 0, moved = 0
        var canonical: UInt64?
        var confirmedCount = 0, confirmedVisible = 0
        var band: CGRect?
        let reference = history.firstIndex { $0.final && !$0.provisional }
        for index in history.indices {
            guard !Task.isCancelled else { return nil }
            let frame = history[index].frame
            let exact = frame.frameID == capture.id || history[index].pixels.data == pixels.data
            if index == 0 && exact && !history[index].provisional {
                debug = frame.ocrDebugItems
                canonical = frame.frameID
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
            if index == reference {
                confirmedCount = lines.count
                confirmedVisible = placements.count
                band = Self.exposedBand(placements, lines: lines, height: pixels.height)
            }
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
        var frame = MirrorFrame(image: capture.image, translatedItems: items, ocrDebugItems: debug,
                                frameID: capture.id, ocrProvider: provider)
        frame.isTransientOCR = true
        return OCRPreviewResult(frame: frame, canonicalID: canonical, carried: carried, moved: moved,
            confirmedCount: confirmedCount, confirmedVisible: confirmedVisible,
            exposedBand: band)
    }
}

/// One projection in flight, one newest capture and one cumulative update.
/// A hybrid request can use confirmed coverage even without a display callback.
/// Only a newly admitted input can consume a recognition callback.
@MainActor final class OCRFrameProjection {
    let scope: AXProgressivePresenter.Scope
    private let worker: OCRPreviewWorker
    private let provider: OCRProvider
    private let display: ((OCRPreviewResult) -> Void)?
    private var observation: ((OCRPreviewResult) -> Void)?
    private var live: AXPreviewCapture?
    private var pending: OCRPreviewUpdate?
    private var temporary: OCRPreviewUpdate?
    private var processing: Task<Void, Never>?
    private var invalidated = false
    private var dirty = false
    var busy: Bool { processing != nil }

    init(scope: AXProgressivePresenter.Scope, provider: OCRProvider, display: ((OCRPreviewResult) -> Void)?) {
        self.scope = scope
        worker = OCRPreviewWorker(scale: scope.scale)
        self.provider = provider
        self.display = display
    }

    func invalidate() {
        invalidated = true
        processing?.cancel()
        pending = nil
        temporary = nil
        observation = nil
    }

    func receive(_ capture: AXPreviewCapture, observe: ((OCRPreviewResult) -> Void)? = nil) {
        guard !invalidated, live.map({ capture.id > $0.id }) ?? true else { return }
        live = capture
        observation = observe
        drain()
    }

    func submit(_ update: OCRPreviewUpdate) {
        guard !invalidated else { return }
        if update.provisional {
            temporary = update
        } else {
            if update.complete { temporary = nil }
            pending = update
        }
        drain()
    }

    private func drain() {
        dirty = true
        guard processing == nil else { return }
        processing = Task { [weak self] in
            guard let self else { return }
            defer { processing = nil }
            while dirty && !invalidated, let capture = live {
                dirty = false
                let update = pending ?? temporary
                if pending != nil { pending = nil } else { temporary = nil }
                dirty = temporary != nil
                let result = await worker.compose(capture, update: update,
                    allowScroll: OCRScrollPreference.enabled(), provider: provider)
                guard !invalidated, !Task.isCancelled else { return }
                guard capture.id == live?.id else { continue }
                let notify = observation
                observation = nil
                if var result {
                    if let update, !update.provisional, update.final, update.frame.frameID == capture.id {
                        result.finishedCurrent = true
                    }
                    notify?(result)
                    if !invalidated { display?(result) }
                } else if let notify {
                    // Missing projection evidence must never strand Vision.
                    let frame = MirrorFrame(image: capture.image, translatedItems: [], frameID: capture.id, ocrProvider: provider)
                    notify(OCRPreviewResult(frame: frame, canonicalID: nil, carried: 0, moved: 0))
                }
            }
        }
    }
}
