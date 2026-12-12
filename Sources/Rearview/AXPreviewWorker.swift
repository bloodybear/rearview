import CoreGraphics
import Foundation

struct AXPreviewRequest: Sendable {
    let capture: AXPreviewCapture
    let latest: AXPreviewSource
    let history: [AXPreviewSource]
    let displayed: CGImage?
    let publishing: Bool
    let opacity: CGFloat
    let allowScroll: Bool
    let excluded: [CGRect]
    let documentTask: UInt64
}

enum AXPreviewResult: Sendable {
    case unchanged
    case current
    case composite(MirrorFrame, lostContent: Bool)
}

/// One worker per presentation scope. Its small caches only reference source
/// captures and paint geometry, never a reprojected frame.
actor AXPreviewWorker {
    private struct Sample {
        let image: CGImage
        let pixels: AXPreviewPixels
    }

    private var samples: [Sample] = []
    private var tracking: [UUID: AXPreviewTracking] = [:]

    /// Be more conservative about cancelling a request than about painting
    /// it. Even one possible match is enough to keep a waiter alive.
    func missing(_ reference: AXPreviewWork.Reference, in capture: AXPreviewCapture) -> Set<AXPreviewWork.Key> {
        defer { samples.removeAll { $0.image !== capture.image && $0.image !== reference.frame.image } }
        guard !Task.isCancelled, reference.frame.image !== capture.image,
              let old = pixels(reference.frame.image), let current = pixels(capture.image),
              old.compatible(current), old.data != current.data else { return [] }
        var removed = Set<AXPreviewWork.Key>()
        for (key, areas) in reference.regions {
            if Task.isCancelled { return [] }
            if areas.contains(where: { old.matches($0, in: current, dy: 0) }) { continue }
            let possible = areas.contains { area in
                guard let anchor = old.anchor(for: area) else { return false }
                return old.offset(anchor, area: area, in: current, requireUnique: false) != nil
            }
            if !possible { removed.insert(key) }
        }
        return removed
    }

    private func pixels(_ image: CGImage) -> AXPreviewPixels? {
        if let match = samples.first(where: { $0.image === image }) { return match.pixels }
        guard let pixels = AXPreviewPixels(image) else { return nil }
        samples.append(Sample(image: image, pixels: pixels))
        return pixels
    }

    private func project(_ source: AXPreviewSource, into pixels: AXPreviewPixels,
                         allowScroll: Bool) -> AXPreviewProjection? {
        guard let artwork = source.frame.axArtwork else { return nil }
        let tracker: AXPreviewTracking
        if let existing = tracking[artwork.identity] {
            tracker = existing
        } else {
            guard let original = self.pixels(source.frame.image), original.compatible(pixels) else { return nil }
            tracker = AXPreviewTracking(original: original, areas: source.areas)
            tracking[artwork.identity] = tracker
        }
        let matches = tracker.placements(in: pixels, allowScroll: allowScroll)
        var projection = AXPreviewProjection(source.frame, placements: matches)
        projection.removeConflicts()
        return projection
    }

    func render(_ request: AXPreviewRequest) -> AXPreviewResult {
        let capture = request.capture
        let latest = request.latest
        let history = request.history
        var comparisonImage = capture.image
        defer {
            samples.removeAll { sample in
                sample.image !== comparisonImage && sample.image !== latest.frame.image &&
                    !history.contains { $0.frame.image === sample.image }
            }
            tracking = tracking.filter { id, _ in
                id == latest.frame.axArtwork?.identity || history.contains { $0.frame.axArtwork?.identity == id }
            }
        }
        guard !Task.isCancelled, let current = pixels(capture.image) else { return .unchanged }
        func same(_ image: CGImage) -> Bool {
            if image === capture.image { return true }
            guard let sample = pixels(image), sample.compatible(current) else { return false }
            return sample.data == current.data
        }

        // A new capture ID alone does not warrant another draw. A small edit
        // hidden by the coarse motion grid, however, must still be checked.
        if !request.publishing, let shown = request.displayed, same(shown) {
            // A static stream keeps comparing against the last displayed
            // capture. Keep its bytes instead of copying both buffers again.
            comparisonImage = shown
            return .unchanged
        }
        let exact = same(latest.frame.image)
        let original = request.publishing && exact && capture.id == latest.frame.frameID
        if original && (latest.replacesAll || history.isEmpty) { return .current }

        let fresh = exact && latest.task >= request.documentTask ? latest.frame : nil
        var builder = AXPreviewBuilder(capture: capture, fresh: fresh)
        var projections: [AXPreviewProjection] = []
        if fresh == nil {
            if var recent = project(latest, into: current, allowScroll: request.allowScroll) {
                if latest.task < request.documentTask { recent.exclude(request.excluded) }
                projections.append(recent)
            }
        }
        if !exact || !latest.replacesAll {
            for source in history {
                guard var older = project(source, into: current, allowScroll: request.allowScroll) else { continue }
                older.exclude(request.excluded)
                for i in projections.indices { projections[i].preferCompleteLines(in: older) }
                projections.append(older)
            }
        }
        for projection in projections { builder.add(projection) }
        guard !Task.isCancelled else { return .unchanged }
        if original && builder.count == 0 { return .current }
        let lostContent = !exact && latest.hasPaint && builder.count == 0
        if lostContent && request.displayed == nil { return .unchanged }
        if request.publishing && !exact, request.excluded.isEmpty,
           let id = latest.frame.axArtwork?.identity, !builder.contributors.contains(id),
           let displayed = request.displayed, same(displayed) { return .unchanged }
        return .composite(builder.make(opacity: request.opacity), lostContent: lostContent)
    }
}
