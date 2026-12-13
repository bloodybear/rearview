import AppKit
import NotionAXCore

/// Display-only. The original capture, recognition history, translation requests
/// and hit-test data never include these pixels. All rectangles are in bottom-left
/// capture pixels, as in AXLineRendering and the native OCR renderer.
@MainActor final class TranslationContinuity {
    struct Line {
        let box: CGRect
        let source: String
        enum Origin { case ax, ocr, imageOCR }
        let origin: Origin
        var image: Bool { origin == .imageOCR }
    }

    struct Patch {
        let line: Line
        let bitmap: CGImage
        let started: UInt64
        var changed = false
        var box: CGRect { line.box }

        func draw(in context: CGContext) {
            context.saveGState()
            context.clip(to: box)
            context.setBlendMode(.copy)
            context.draw(bitmap, in: box.integral)
            if changed {
                // A static, non-interactive mark. No animation or timer.
                context.setBlendMode(.normal)
                let side = min(6, box.height * 0.22)
                let dot = CGRect(x: box.maxX - side - 1, y: box.maxY - side - 1, width: side, height: side)
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fillEllipse(in: dot.insetBy(dx: -1, dy: -1))
                context.setFillColor(CGColor(srgbRed: 0.9, green: 0.41, blue: 0, alpha: 1))
                context.fillEllipse(in: dot)
            }
            context.restoreGState()
        }
    }

    struct Observation {
        let box: CGRect
        let source: String
        let eligible: Bool
    }

    private struct Candidate {
        let line: Line
        let started: UInt64
        var patch: Patch?
        var sameSource: Bool?
    }

    private var visible: [Line] = []
    private var visibleOCR: [MirrorItem] = []
    private var raster: CGImage?
    private var pending: [Candidate] = []
    private var latest: UInt64 = 0
    private var observing: UInt64 = 0
    private var unprojected: (change: LocalPaintChange, started: UInt64)?
    private var redraw: (() -> Void)?
    var isPending: Bool { !pending.isEmpty }

    func invalidate() {
        clear(latest, reason: "reset")
        // A view may still own an old submission while the session resets.
        latest = .max
    }

    func admit(_ change: LocalPaintChange?, id: UInt64, at time: UInt64) {
        guard id >= latest else { return }
        latest = id
        visibleOCR.removeAll()
        redraw = nil
        guard let change, change.local else {
            clear(id, reason: "motion_or_scene")
            return
        }
        unprojected = (change, time)
        remove(id, reason: "occluded_or_moved") { !change.permits($0.line.box) }
        for i in pending.indices where change.intersects(pending[i].line.box) {
            // Keep a known-change marker steady through a burst. Only a
            // subsequent observation can confirm the text is back.
            pending[i].sameSource = nil
        }
        // A burst can supersede an intermediate capture before AppKit draws.
        // Keep only disjoint paint, never a chain of old screenshots.
        visible.removeAll { line in
            let margin = line.origin == .ax ? 0 : line.box.height * 0.5
            guard change.intersects(line.box.insetBy(dx: -margin, dy: -margin)) else { return false }
            if change.permits(line.box) { pending.append(Candidate(line: line, started: time)) }
            return true
        }
    }

    func clear(_ id: UInt64, reason: String) {
        guard id >= latest else { return }
        latest = id
        if !pending.isEmpty { record("end", id: id, candidates: pending, reason: reason) }
        unprojected = nil
        pending.removeAll()
        visible.removeAll()
        visibleOCR.removeAll()
        raster = nil
        redraw?()
        redraw = nil
    }

    func recognizeAX(_ frame: SessionCoordinator.AXFrameSnapshot, regions: [AXPreviewWork.Key: [CGRect]]) {
        guard frame.frameID >= latest else { return }
        unprojected = nil
        guard !pending.isEmpty else { return }
        // Reuse the already clipped, corrected regions from the cancellation
        // plan. A missing line in an incomplete AX traversal proves nothing.
        if pending.contains(where: { !$0.line.image }) {
            var observations: [Observation] = []
            for paragraph in frame.renderSnapshot.paragraphUnits {
                guard let boxes = regions[.paragraph(paragraph.node)] else { continue }
                let source = paragraph.translationSourceText ?? paragraph.text
                for box in boxes {
                    observations.append(Observation(box: box, source: source, eligible: !source.isEmpty))
                }
            }
            recognize(observations, id: frame.frameID, complete: frame.snapshot.status == .complete)
        }
        if frame.snapshot.status == .complete, pending.contains(where: { $0.line.image }) {
            let images = regions.compactMap { key, boxes -> CGRect? in
                guard case .image = key else { return nil }
                return boxes.first
            }
            remove(frame.frameID, reason: "image_removed") { candidate in
                candidate.line.image && !images.contains { $0.intersects(candidate.line.box) }
            }
        }
    }

    func recognizeOCR(_ lines: [RecognizedLine], id: UInt64, bounds: CGRect, image: Bool = false) {
        guard id >= latest else { return }
        unprojected = nil
        guard pending.contains(where: { $0.line.image == image }) else { return }
        recognize(lines.map {
            Observation(box: mirrorItemRect(normalizedRect: $0.normalizedRect, imageRect: bounds),
                        source: $0.sourceText, eligible: $0.translationSource != .excluded)
        }, id: id, complete: true, crop: image ? bounds : nil)
    }

    /// A partial recognition also returns neighbouring lines with new IDs.
    /// A cache hit for those lines can trigger a full raster rebuild while the
    /// one missing translation is still running. Only coalesce an intermediate
    /// result against paint actually seen on this very capture.
    func repeatsVisibleOCR(_ frame: MirrorFrame) -> Bool {
        guard frame.frameID == latest, !pending.isEmpty, !visibleOCR.isEmpty else { return false }
        var remaining = Dictionary(grouping: visibleOCR, by: \.recognizedSource)
        var matched = 0
        for item in frame.translatedItems where item.isTranslated {
            guard let source = item.recognizedSource, !source.isEmpty,
                  let index = remaining[source]?.firstIndex(where: { previous in
                      guard previous.translatedText == item.translatedText,
                            previous.ocrProvider == item.ocrProvider else { return false }
                      let a = previous.normalizedRect, b = item.normalizedRect
                      // Permit small OCR jitter, never a move to a different control.
                      let dy = min(a.height, b.height) * 0.2
                      let dx = dy * CGFloat(frame.image.height) / CGFloat(frame.image.width)
                      return abs(a.minY - b.minY) <= dy && abs(a.maxY - b.maxY) <= dy &&
                             abs(a.minX - b.minX) <= dx && abs(a.maxX - b.maxX) <= dx
                  }) else { return false }
            remaining[source]?.remove(at: index)
            matched += 1
        }
        return matched == visibleOCR.count
    }

    func recognize(_ lines: [Observation], id: UInt64, complete: Bool, crop: CGRect? = nil) {
        guard id >= latest, id >= observing, !pending.isEmpty else { return }
        observing = id
        unprojected = nil
        var needsRedraw = false
        var removed: [Candidate] = []
        for i in pending.indices.reversed() where pending[i].line.image == (crop != nil) {
            let old = pending[i].line
            if let crop, crop.intersection(old.box).isEmpty { continue }
            var best: Observation?
            var score: CGFloat = 0
            for line in lines {
                let shared = old.box.intersection(line.box)
                guard !shared.isEmpty,
                      shared.height >= min(old.box.height, line.box.height) * 0.5,
                      shared.width >= min(old.box.width, line.box.width) * 0.3 else { continue }
                let area = shared.width * shared.height
                if area > score { best = line; score = area }
            }
            if let best, best.eligible {
                let same = best.source == old.source
                pending[i].sameSource = same
                let changed = !same
                if let patch = pending[i].patch, patch.changed != changed {
                    pending[i].patch?.changed = changed
                    needsRedraw = true
                }
            } else if complete || best != nil {
                removed.append(pending.remove(at: i))
            }
        }
        if !removed.isEmpty { record("end", id: id, candidates: removed, reason: "absent_or_excluded") }
        if needsRedraw || !removed.isEmpty { redraw?() }
    }

    func exclude(_ boxes: [CGRect], id: UInt64, reason: String = "occluded") {
        guard id >= latest, !boxes.isEmpty else { return }
        unprojected = nil
        remove(id, reason: reason) { candidate in
            boxes.contains { !$0.intersection(candidate.line.box).isEmpty }
        }
    }

    /// Call only after the last result is published. An incomplete batch or a
    /// superseded attempt is not proof of deletion or a terminal failure.
    func finish(_ id: UInt64, failed: Bool) {
        guard id >= latest, id >= observing else { return }
        unprojected = nil
        remove(id, reason: failed ? "failed" : "completed") { !failed || $0.sameSource != true }
    }

    private func remove(_ id: UInt64, reason: String, where test: (Candidate) -> Bool) {
        guard !pending.isEmpty else { return }
        let removed = pending.filter(test)
        guard !removed.isEmpty else { return }
        record("end", id: id, candidates: removed, reason: reason)
        pending.removeAll(where: test)
        redraw?()
    }

    private func lines(_ frame: MirrorFrame, rects: [UUID: CGRect]) -> [Line] {
        var result = frame.axArtwork?.previewLines.map {
            Line(box: $0.clip, source: $0.paragraphSource ?? $0.source, origin: .ax)
        } ?? []
        if frame.axArtwork == nil {
            for item in frame.translatedItems where item.isTranslated {
                guard let rect = rects[item.id] else { continue }
                result.append(Line(box: rect, source: item.recognizedSource ?? "", origin: .ocr))
            }
        } else {
            for layer in frame.imageOCRLayers {
                for item in layer.items where item.isTranslated {
                    guard let rect = rects[item.id] else { continue }
                    for mask in layer.displayPixelBoxes ?? [layer.pixelBox] {
                        let area = rect.intersection(mask)
                        if !area.isEmpty {
                            result.append(Line(box: area, source: item.recognizedSource ?? "", origin: .imageOCR))
                        }
                    }
                }
            }
        }
        return result
    }

    /// A cropped CGImage can keep its full parent alive. Materialize just the
    /// small clip once, when a real presentation first needs it.
    private func crop(_ box: CGRect) -> CGImage? {
        guard let raster, !box.isEmpty else { return nil }
        let r = box.integral
        let top = CGRect(x: r.minX, y: CGFloat(raster.height) - r.maxY, width: r.width, height: r.height)
        guard let piece = raster.cropping(to: top),
              let ctx = CGContext(data: nil, width: piece.width, height: piece.height,
                    bitsPerComponent: 8, bytesPerRow: 0, space: raster.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setBlendMode(.copy)
        ctx.draw(piece, in: CGRect(x: 0, y: 0, width: piece.width, height: piece.height))
        return ctx.makeImage()
    }

    /// Resolve against actual layout, not an OCR recognition rectangle.
    /// Committed only for a visible draw, never when a submission is coalesced.
    func paint(_ frame: MirrorFrame, rects: [UUID: CGRect], raster newRaster: CGImage,
               displayed: Bool, refresh: @escaping () -> Void) -> [Patch] {
        let id = frame.frameID
        guard id >= latest else { return [] }
        let fresh = lines(frame, rects: rects)
        var candidates = pending
        if let unprojected, !visible.isEmpty, frame.isTransientOCR || frame.axPreview != nil {
            let verified = Set(fresh.map(\.box))
            for line in visible where !verified.contains(line.box) &&
                unprojected.change.supportsUnchanged(line.box) {
                candidates.append(Candidate(line: line, started: unprojected.started))
            }
        }
        var patches: [Patch] = []
        var kept: [Candidate] = []
        var replaced: [Candidate] = []
        for var item in candidates {
            let area = item.line.box
            if fresh.contains(where: { !$0.box.intersection(area).isEmpty }) {
                replaced.append(item)
                continue
            }
            if item.patch == nil, let image = crop(area) {
                item.patch = Patch(line: item.line, bitmap: image, started: item.started,
                                   changed: item.sameSource == false)
            }
            guard let patch = item.patch else { continue }
            patches.append(patch)
            kept.append(item)
        }
        if displayed {
            latest = id
            unprojected = nil
            visible = fresh
            visibleOCR = kept.isEmpty || frame.axArtwork != nil ? [] :
                frame.translatedItems.filter { $0.isTranslated && rects[$0.id] != nil }
            raster = newRaster
            pending = kept
            redraw = kept.isEmpty ? nil : refresh
            if !kept.isEmpty { record("drawn", id: id, candidates: kept, reason: "local") }
            if !replaced.isEmpty { record("end", id: id, candidates: replaced, reason: "replaced") }
        }
        return patches
    }

    private func record(_ event: String, id: UInt64, candidates: [Candidate], reason: String) {
#if !LST_EXCLUDE_DEBUG_FEATURES
        guard RefreshTrace.shared.isRecording else { return }
        let candidates = candidates.filter { $0.patch != nil }
        guard !candidates.isEmpty else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let boxes = candidates.map { c -> RefreshTraceBox in
            let b = c.line.box
            let height = CGFloat(raster?.height ?? 0)
            let age = (now - min(now, c.started)) / 1_000_000
            return RefreshTraceBox(CGRect(x: b.minX, y: height - b.maxY, width: b.width, height: b.height),
                                   kind: event == "drawn" ? "held" : "released",
                                   label: "\(reason) · \(age)ms" + (c.patch?.changed == true ? " · 원문 변경" : ""))
        }
        RefreshTrace.shared.detail("translation.hold." + event, frame: id, fields: [
            "reason": reason, "count": String(boxes.count),
            "changed": String(candidates.filter { $0.patch?.changed == true }.count),
            "oldestMs": String((now - min(now, candidates.map(\.started).min() ?? now)) / 1_000_000)
        ], boxes: boxes)
#endif
    }
}
