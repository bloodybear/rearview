import CoreGraphics
import Foundation

/// A preview never becomes an AX collection, a translation cache entry, or a
/// source for future pixel comparisons. Only actual captures can be sources.
struct AXPreviewComposite: Sendable {
    struct Paint: Sendable {
        let background: CGImage?
        let text: CGImage?
        let dy: CGFloat
        let clips: [CGRect]
    }

    let paint: [Paint]
    let carried: Int
    let moved: Int
    let opacity: CGFloat
    let contributors: Set<UUID>
    /// Only set for a byte-identical capture with no reprojected artwork.
    let canonicalFrameID: UInt64?
    var raster: CGImage?
    var onDraw: (@MainActor @Sendable (Int) -> Void)?

    func draw(in context: CGContext, bounds: CGRect, opacity: CGFloat) {
        for layer in paint {
            context.saveGState()
            context.addRects(layer.clips)
            context.clip()
            let destination = bounds.offsetBy(dx: 0, dy: layer.dy)
            if let background = layer.background {
                context.setAlpha(opacity)
                context.draw(background, in: destination)
            }
            if let text = layer.text {
                context.setAlpha(1)
                context.draw(text, in: destination)
            }
            context.restoreGState()
        }
    }

    mutating func prepare(source: CGImage, artwork: AXRenderArtwork) {
        let bounds = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        guard let context = CGContext(data: nil, width: source.width, height: source.height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.setBlendMode(.copy)
        context.draw(source, in: bounds)
        context.setBlendMode(.normal)
        draw(in: context, bounds: bounds, opacity: opacity)
        if let bg = artwork.background {
            context.setAlpha(opacity)
            context.draw(bg, in: bounds)
        }
        if let text = artwork.text {
            context.setAlpha(1)
            context.draw(text, in: bounds)
        }
        raster = context.makeImage()
    }
}

struct AXPreviewCapture: Sendable {
    let image: CGImage
    let id: UInt64
    let receivedAt: UInt64
}

extension AXImageOCRLayer {
    var hasTranslationPaint: Bool {
        displayPixelBoxes?.isEmpty != true && items.contains(where: \.isTranslated)
    }
}

extension MirrorFrame {
    var axPaintCount: Int {
        (axArtwork?.clipRects.count ?? 0) + imageOCRLayers.lazy.filter(\.hasTranslationPaint).count
    }
}

struct AXPreviewSource: Sendable {
    let frame: MirrorFrame
    let task: UInt64
    let final: Bool
    let replacesAll: Bool

    init(frame: MirrorFrame, task: UInt64, final: Bool, complete: Bool = true) {
        self.frame = frame
        self.task = task
        self.final = final
        // AX can finish while line bounds and the viewport still describe
        // different scroll positions. A failed visible layout cannot revoke
        // verified paint. Explicitly excluded regions remain authoritative.
        replacesAll = final && complete && frame.axArtwork?.diagnostics.contains {
            switch $0.status {
            case "background_sample_unavailable": return $0.backgroundFailureDetail != "no_display_region"
            case "line_unavailable", "insufficient_line_height", "measurement_failed", "code_geometry_unavailable": return true
            default: return false
            }
        } != true
    }

    var areas: [CGRect] {
        (frame.axArtwork?.previewLines.map(\.clip) ?? []) + frame.imageOCRLayers.map(\.pixelBox)
    }

    var hasPaint: Bool { frame.axPaintCount > 0 }
}

/// All geometry in this type, including hit testing, has the same bottom-left
/// origin as AXLineRendering. A placement is always relative to its source.
struct AXPreviewProjection {
    struct Piece {
        let line: AXPreviewLine
        let dy: Int
        var destination: CGRect { line.clip.offsetBy(dx: 0, dy: CGFloat(dy)) }
    }

    let frame: MirrorFrame
    var pieces: [Piece] = []
    var images: [AXImageOCRLayer] = []
    var movedImages: Set<CGRect> = []

    init(_ frame: MirrorFrame, placements: [AXPreviewTracking.Placement]) {
        self.frame = frame
        let lines = frame.axArtwork?.previewLines ?? []
        for placement in placements {
            if placement.index < lines.count {
                pieces.append(Piece(line: lines[placement.index], dy: placement.dy))
                continue
            }
            let original = frame.imageOCRLayers[placement.index - lines.count]
            guard original.hasTranslationPaint else { continue }
            let dy = CGFloat(placement.dy)
            let layer = AXImageOCRLayer(image: original.image, pixelBox: original.pixelBox.offsetBy(dx: 0, dy: dy),
                items: original.items, debugItems: original.debugItems, ocrProvider: original.ocrProvider,
                displayPixelBoxes: original.displayPixelBoxes?.map { $0.offsetBy(dx: 0, dy: dy) })
            images.append(layer)
            if placement.dy != 0 { movedImages.insert(layer.pixelBox) }
        }
    }

    /// A fragment cut by the old viewport may move in front of a complete,
    /// still verified rendering of that line when the scroll reverses.
    mutating func preferCompleteLines(in older: Self) {
        let height = CGFloat(frame.image.height)
        let candidates = older.pieces
        let items = frame.axArtwork?.items ?? []
        pieces.removeAll { piece in
            let clip = piece.line.clip
            guard (clip.minY <= 0 && piece.dy > 0) || (clip.maxY >= height && piece.dy < 0) else { return false }
            return candidates.contains { previous in
                let line = previous.line
                return line.source == piece.line.source && line.line == piece.line.line &&
                    line.offset == piece.line.offset && line.clip.height > clip.height &&
                    line.clip.width >= clip.width && !previous.destination.intersection(piece.destination).isEmpty &&
                    older.frame.axArtwork?.items.first(where: { $0.id == line.itemID })?.translatedText ==
                        items.first(where: { $0.id == piece.line.itemID })?.translatedText
            }
        }
    }

    mutating func exclude(_ boxes: [CGRect]) {
        guard !boxes.isEmpty else { return }
        pieces.removeAll { piece in boxes.contains { !$0.intersection(piece.destination).isEmpty } }
        images.removeAll { layer in boxes.contains { !$0.intersection(layer.pixelBox).isEmpty } }
    }

    /// Two source lines must never paint the same destination after moving
    /// independently. Touching edges do not overlap.
    mutating func removeConflicts() {
        let sorted = pieces.indices.sorted { pieces[$0].destination.minY < pieces[$1].destination.minY }
        var blocked = Set<Int>()
        for (position, i) in sorted.enumerated() {
            let area = pieces[i].destination
            for j in sorted.dropFirst(position + 1) {
                let other = pieces[j].destination
                if other.minY >= area.maxY { break }
                if pieces[i].dy != pieces[j].dy && !area.intersection(other).isEmpty {
                    blocked.insert(i)
                    blocked.insert(j)
                }
            }
        }
        if !blocked.isEmpty { pieces = pieces.indices.compactMap { blocked.contains($0) ? nil : pieces[$0] } }
    }
}

struct AXPreviewBuilder {
    let capture: AXPreviewCapture
    let fresh: MirrorFrame?
    private var occupied: [CGRect]
    private var ids: Set<UUID>
    private var items: [MirrorItem] = []
    private var fragments: [NativeMirrorRenderedFragment] = []
    private var clips: [CGRect] = []
    private var visibleLines: [AXPreviewLine] = []
    private var hover: [AXFullTextHover] = []
    private var images: [AXImageOCRLayer] = []
    private var paint: [AXPreviewComposite.Paint] = []
    private(set) var contributors = Set<UUID>()
    private var moved = 0
    var count: Int { clips.count + images.count }

    init(capture: AXPreviewCapture, fresh: MirrorFrame?) {
        self.capture = capture
        self.fresh = fresh
        occupied = (fresh?.axArtwork?.clipRects ?? []) + (fresh?.axArtwork?.selectionClipRects ?? [])
        occupied += fresh?.imageOCRLayers.map(\.pixelBox) ?? []
        ids = Set(fresh?.translatedItems.map(\.id) ?? [])
        if let fresh, fresh.axPaintCount > 0, let id = fresh.axArtwork?.identity {
            contributors.insert(id)
        }
    }

    mutating func add(_ projection: AXPreviewProjection) {
        let before = count
        defer {
            if count > before, let id = projection.frame.axArtwork?.identity { contributors.insert(id) }
        }
        var part = projection
        part.exclude(occupied)
        for image in part.images {
            guard !image.items.contains(where: { ids.contains($0.id) }),
                  !occupied.contains(where: { !$0.intersection(image.pixelBox).isEmpty }) else { continue }
            occupied.append(image.pixelBox)
            images.append(image)
            if part.movedImages.contains(image.pixelBox) { moved += 1 }
            ids.formUnion(image.items.map(\.id))
        }
        guard let art = part.frame.axArtwork, !part.pieces.isEmpty else { return }
        part.pieces.removeAll { ids.contains($0.line.itemID) }
        part.exclude(images.map(\.pixelBox))
        let byItem = Dictionary(grouping: part.pieces, by: { $0.line.itemID })
        let byID = Dictionary(grouping: art.fragments, by: \.itemID)
        let width = CGFloat(capture.image.width), height = CGFloat(capture.image.height)
        for item in art.items {
            guard let pieces = byItem[item.id] else { continue }
            let boxes = pieces.map(\.destination)
            let rect = boxes.reduce(CGRect.null) { $0.union($1) }
            let normalized = CGRect(x: rect.minX / width, y: rect.minY / height,
                                    width: rect.width / width, height: rect.height / height)
            items.append(MirrorItem(id: item.id, translatedText: item.translatedText,
                presentation: item.presentation, normalizedRect: normalized,
                background: item.background, foreground: item.foreground))
            ids.insert(item.id)
            let sourceFragments = byID[item.id] ?? []
            var wasCut = false
            for fragment in sourceFragments {
                var best: CGRect?
                for piece in pieces {
                    let intersection = fragment.rect.intersection(piece.line.clip)
                    guard !intersection.isEmpty else { continue }
                    if let best, intersection.width * intersection.height <= best.width * best.height { continue }
                    best = intersection.offsetBy(dx: 0, dy: CGFloat(piece.dy))
                }
                guard let best else { wasCut = true; continue }
                fragments.append(.init(itemID: item.id, text: fragment.text, rect: best,
                                       characterOffset: fragment.characterOffset))
            }
            let original = art.fullTextHover.first { $0.itemID == item.id }
            if wasCut || original != nil {
                hover.append(.init(itemID: item.id, text: original?.text ?? item.translatedText, boxes: boxes))
            }
        }
        for (dy, pieces) in Dictionary(grouping: part.pieces, by: \.dy) {
            let boxes = pieces.map(\.destination)
            clips += boxes
            visibleLines += pieces.map {
                .init(itemID: $0.line.itemID, clip: $0.destination, source: $0.line.source,
                      offset: $0.line.offset, line: $0.line.line, paragraphSource: $0.line.paragraphSource)
            }
            occupied += boxes
            if dy != 0 { moved += boxes.count }
            paint.append(.init(background: art.background, text: art.text, dy: CGFloat(dy), clips: boxes))
        }
    }

    func make(opacity: CGFloat) -> MirrorFrame {
        let art = fresh?.axArtwork
        let artwork = AXRenderArtwork(background: art?.background, text: art?.text, debug: art?.debug,
            items: items + (art?.items ?? []), fragments: fragments + (art?.fragments ?? []),
            clipRects: clips + (art?.clipRects ?? []), diagnostics: art?.diagnostics ?? [], elapsed: 0,
            selectionClipRects: art?.selectionClipRects ?? [], itemNodes: art?.itemNodes ?? [:],
            fullTextHover: hover + (art?.fullTextHover ?? []),
            previewLines: visibleLines + (art?.previewLines ?? []))
        let layers = images + (fresh?.imageOCRLayers ?? [])
        let size = CGSize(width: capture.image.width, height: capture.image.height)
        var output = MirrorFrame(image: capture.image,
            translatedItems: artwork.items + layers.flatMap { $0.mappedItems(frameSize: size) },
            ocrDebugItems: fresh?.ocrDebugItems ?? [], frameID: capture.id)
        output.axArtwork = artwork
        output.imageOCRLayers = layers
        var preview = AXPreviewComposite(paint: paint, carried: count, moved: moved,
                                         opacity: opacity, contributors: contributors,
                                         canonicalFrameID: count == 0 ? fresh?.frameID : nil)
        if layers.isEmpty {
            if count == 0 && fresh == nil { preview.raster = capture.image }
            else { preview.prepare(source: capture.image, artwork: artwork) }
        }
        output.axPreview = preview
        return output
    }
}
