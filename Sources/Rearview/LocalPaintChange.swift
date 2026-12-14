import CoreGraphics
import Foundation

/// Geometry is in bottom-left image pixels. No new capture or image sampling here.
struct LocalPaintChange {
    let regions: [CGRect]
    let density: Double
    let size: CGSize
    let previous: ChangeSamples?
    let current: ChangeSamples?

    init?(_ change: FrameChange, size: CGSize, previous: ChangeSamples?, current: ChangeSamples?) {
        guard change.motion.kind == .localOrScroll, change.changedRatio > 0,
              size.width > 0, size.height > 0 else { return nil }
        var boxes = change.damage.isEmpty ? change.sampleBounds.map { [$0] } ?? [] : change.damage
        guard !boxes.isEmpty else { return nil }
        // Two unrelated controls can produce a single tall enclosing box.
        // Reuse the detector's band splitter only within a bounded subset of
        // the thumbnail. Never split adjacent strips of the same popup.
        if boxes.count == 1, let previous, let current,
           previous.width == current.width, previous.height == current.height,
           boxes[0].height >= 64 * current.scale, change.sampleDensity < 0.35 {
            let area = boxes[0].applying(.init(scaleX: CGFloat(current.width) / size.width,
                                               y: CGFloat(current.height) / size.height)).integral
            if area.width * area.height <= 16_384 {
                let bands = current.bands(since: previous, size: size, sampleArea: area,
                                          threshold: change.sampleThreshold)
                var groups: [CGRect] = []
                for band in bands {
                    if let last = groups.last, band.minY - last.maxY < 16 * current.scale {
                        groups[groups.count - 1] = last.union(band)
                    } else { groups.append(band) }
                }
                if (2...4).contains(groups.count), zip(groups, groups.dropFirst()).allSatisfy({
                    $1.minY - $0.maxY >= max($0.height, $1.height)
                }) { boxes = groups }
            }
        }
        self.size = size
        self.previous = previous
        self.current = current
        self.density = change.sampleDensity
        regions = boxes.map { CGRect(x: $0.minX, y: size.height - $0.maxY, width: $0.width, height: $0.height) }
    }

    var local: Bool {
        let fraction = regions.reduce(CGFloat.zero) { $0 + $1.width * $1.height } / (size.width * size.height)
        return fraction <= 0.25 || (fraction <= 0.5 && density < 0.2)
    }

    /// A candidate never outranks a verified projection or new artwork.
    func permits(_ rect: CGRect) -> Bool {
        for damage in regions where damage.intersects(rect) {
            // A single strip can include both the text and its surrounding button.
            // Vertical spill into another row is evidence of movement or occlusion.
            let padding = rect.height * (density >= 0.75 ? 0.35 : 0.4)
            let overlap = damage.intersection(rect)
            if damage.minY < rect.minY - padding || damage.maxY > rect.maxY + padding {
                // Two distant edits can produce one very sparse bounding box.
                // Require positive evidence of unchanged ink at this line.
                if density < 0.04, stableDetail(in: rect) { continue }
                // OCR often returns just the ink. A tightly fitting control
                // can extend further on both sides while keeping its centre.
                guard abs(damage.midY - rect.midY) <= rect.height * 0.20,
                      damage.height <= rect.height * 2.4,
                      overlap.width >= rect.width * 0.75, damage.width <= rect.width * 2
                else { return false }
            }
            if overlap.width >= rect.width * 0.30, overlap.height >= rect.height * 0.25,
               lostDetail(in: overlap) {
                // A label may simply have become shorter. Require unchanged
                // ink on the remaining side, and no spill into adjacent UI.
                let left = CGRect(x: rect.minX, y: rect.minY, width: overlap.minX - rect.minX, height: rect.height)
                let right = CGRect(x: overlap.maxX, y: rect.minY, width: rect.maxX - overlap.maxX, height: rect.height)
                guard damage.minX >= rect.minX - rect.height * 0.2,
                      damage.maxX <= rect.maxX + rect.height * 0.2,
                      stableDetail(in: left.width > right.width ? left : right) else { return false }
            }
        }
        return true
    }

    /// Exact projection can also reject a line outside the change boxes
    /// (e.g. a blinking insertion point elsewhere on the same screen).
    /// Only consider this after projection, for a missing, stationary line.
    func supportsUnchanged(_ rect: CGRect) -> Bool {
        guard !regions.contains(where: {
            $0.height > rect.height * 1.7 && $0.insetBy(dx: -rect.height, dy: -rect.height).intersects(rect)
        }) else { return false }
        return stableDetail(in: rect)
    }

    private func lostDetail(in area: CGRect) -> Bool { checkDetail(in: area, stable: false) }
    private func stableDetail(in area: CGRect) -> Bool { checkDetail(in: area, stable: true) }

    /// At most 16 × 8 *existing* thumbnail samples. An opaque panel may
    /// hide all previous detail even if its colour is close to the old one.
    private func checkDetail(in area: CGRect, stable: Bool) -> Bool {
        guard let a = previous, let b = current, a.width == b.width, a.height == b.height else { return false }
        let sx = CGFloat(b.width) / size.width, sy = CGFloat(b.height) / size.height
        let x0 = max(0, Int(ceil(area.minX * sx - 0.5)))
        let y0 = max(0, Int(ceil((size.height - area.maxY) * sy - 0.5)))
        let x1 = min(b.width, Int(ceil(area.maxX * sx - 0.5)))
        let y1 = min(b.height, Int(ceil((size.height - area.minY) * sy - 0.5)))
        guard x1 - x0 >= 4, y1 - y0 >= 2 else { return false }
        var lo = 255, hi = 0, oldLo = 255, oldHi = 0
        var changed = 0, count = 0
        for y in stride(from: y0, to: y1, by: (y1 - y0 + 7) / 8) {
            for x in stride(from: x0, to: x1, by: (x1 - x0 + 15) / 16) {
                let i = y * b.width + x, v = Int(b.values[i])
                lo = min(lo, v)
                hi = max(hi, v)
                if !stable, hi - lo >= 12 { return false }
                let u = Int(a.values[i])
                if stable {
                    count += 1
                    if abs(u - v) >= b.sensitivity.threshold { changed += 1 }
                }
                oldLo = min(oldLo, u)
                oldHi = max(oldHi, u)
            }
        }
        return oldHi - oldLo >= 40 && (!stable || (hi - lo >= 40 && changed * 12 <= count))
    }

    func intersects(_ rect: CGRect) -> Bool {
        regions.contains { $0.intersects(rect) }
    }
}
