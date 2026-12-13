import CoreGraphics

/// Popup-only paint validation. Compare with the capture that supplied the
/// artwork, even when several intermediate captures have already been admitted.
/// AX/render rectangles are bottom-up pixels, thumbnail samples are top-down.
struct AXBodyVisibility {
    private let original: ChangeSamples
    private let current: ChangeSamples
    private let sx, sy, height: CGFloat
    private let threshold: Int

    init?(original: ChangeSamples?, current: ChangeSamples?, size: CGSize) {
        guard let original, let current, original.width == current.width, original.height == current.height,
              original.sensitivity == current.sensitivity, size.width > 0, size.height > 0 else { return nil }
        self.original = original
        self.current = current
        sx = CGFloat(current.width) / size.width
        sy = CGFloat(current.height) / size.height
        height = size.height
        threshold = current.sensitivity.threshold
    }

    private func samples(_ r: CGRect) -> (Range<Int>, Range<Int>) {
        func edge(_ p: CGFloat, _ limit: Int) -> Int {
            Int(min(CGFloat(limit), max(0, ceil(p - 0.5))))
        }
        let x = edge(r.minX * sx, current.width)..<edge(r.maxX * sx, current.width)
        let y = edge((height-r.maxY) * sy, current.height)..<edge((height-r.minY) * sy, current.height)
        return (x, y)
    }

    func permits(_ box: CGRect, excluding panels: [CGRect] = []) -> Bool {
        // A thumbnail pixel straddling a known panel edge blends both sides.
        // Ignore that half-sample for validation only. Keep the exact paint clip.
        var area = box
        for panel in panels {
            let overlap = panel.insetBy(dx:-0.5/sx,dy:-0.5/sy).intersection(area)
            if overlap.isNull || overlap.isEmpty { continue }
            if panel.maxX <= box.minX {
                area = area.divided(atDistance:overlap.width,from:.minXEdge).remainder
            } else if panel.minX >= box.maxX {
                area = area.divided(atDistance:overlap.width,from:.maxXEdge).remainder
            } else if panel.maxY <= box.minY {
                area = area.divided(atDistance:overlap.height,from:.minYEdge).remainder
            } else if panel.minY >= box.maxY {
                area = area.divided(atDistance:overlap.height,from:.maxYEdge).remainder
            }
            if area.isEmpty { return false }
        }
        let (xs, ys) = samples(area)
        guard !xs.isEmpty, !ys.isEmpty else { return false }
        var changed = 0, last = 0
        for y in ys {
            let base = y * current.width
            for x in xs {
                let i = base + x
                if abs(Int(original.values[i]) - Int(current.values[i])) >= threshold {
                    changed += 1
                    last = i
                }
            }
        }
        if changed == 0 { return true }
        if changed == 1 {
            // Ignore an isolated speck, but not the thin edge of a larger
            // obstruction continuing just beyond this paragraph.
            let x = last % current.width, y = last / current.width
            var neighbors = 0
            for row in max(0,y-5)...min(current.height-1,y+5) {
                for column in max(0,x-5)...min(current.width-1,x+5) {
                    let i = row * current.width + column
                    if abs(Int(original.values[i]) - Int(current.values[i])) >= threshold {
                        neighbors += 1
                        if neighbors >= 4 { return false }
                    }
                }
            }
            return true
        }
        // A dimmed modal backdrop or reversed selection can change nearly
        // every sample while leaving the glyphs in place. Require strong
        // correlation AND actual contrast on both sides, never two flat fills.
        let count = xs.count * ys.count
        guard changed * 2 >= count, count >= 8 else { return false }
        var a = 0, b = 0, aa = 0, bb = 0, ab = 0
        for y in ys {
            for x in xs {
                let i = y * current.width + x
                let u = Int(original.values[i]), v = Int(current.values[i])
                a += u; b += v; aa += u*u; bb += v*v; ab += u*v
            }
        }
        let va = Double(count*aa - a*a), vb = Double(count*bb - b*b)
        let covariance = Double(count*ab - a*b)
        return min(va,vb) >= Double(64*count*count) && covariance*covariance >= 0.96*va*vb
    }

    /// A submenu may replace its parent in AX while the parent is still
    /// painted. Require persistent evidence *outside* the newly reported menu.
    func persists(_ parent: CGRect, excluding panels: [CGRect], previous: ChangeSamples?) -> Bool {
        guard let previous, previous.width == current.width, previous.height == current.height else { return false }
        let pieces = panels.reduce([parent]) { parts, panel in parts.flatMap { AXBodyRetention.subtract($0, panel) } }
        var evidence = 0, matches = 0
        for piece in pieces {
            let (xs, ys) = samples(piece)
            for y in ys {
                for x in xs {
                    let i = y * current.width + x
                    let before = Int(original.values[i]), prior = Int(previous.values[i]), now = Int(current.values[i])
                    if abs(before-prior) >= threshold {
                        evidence += 1
                        if abs(prior-now) < threshold && abs(before-now) >= threshold { matches += 1 }
                    }
                }
            }
        }
        return matches >= 4 && matches*3 >= evidence*2
    }
}
