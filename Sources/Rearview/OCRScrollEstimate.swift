import CoreGraphics

/// Coordinates follow the comparison bitmap's top-left origin. This estimate is
/// only a candidate: callers must validate source pixels before reusing OCR.
struct OCRScrollEstimate: Sendable {
    let deltaY: Int
    let meanError: Double
    let overlapFraction: Double

    static func candidate(previous: FrameComparisonImage, current: FrameComparisonImage) -> Self? {
        guard previous.sourceSize == current.sourceSize,
              previous.width == current.width, previous.height == current.height,
              previous.width >= 8, previous.height >= 12 else { return nil }
        let width = current.width, height = current.height
        guard previous.pixels.count == width * height, current.pixels.count == width * height else { return nil }
        // Ignore the outermost columns, which commonly contain scrollbars.
        let inset = max(1, width / 16)
        func error(_ shift: Int) -> Double {
            let first = max(0, -shift), last = min(height, height - shift)
            var sum = 0
            for y in first..<last {
                for x in inset..<(width - inset) {
                    sum += min(48, abs(Int(previous.pixels[y * width + x]) -
                        Int(current.pixels[(y + shift) * width + x])))
                }
            }
            return Double(sum) / Double((last - first) * (width - inset * 2))
        }
        let zero = error(0)
        var best = Double.infinity, runnerUp = Double.infinity, winner = 0
        for shift in (-height / 3)...(height / 3) where shift != 0 {
            let score = error(shift)
            if score < best { runnerUp = best; best = score; winner = shift }
            else { runnerUp = min(runnerUp, score) }
        }
        // Repeated rows and weak texture must remain unresolved.
        guard best <= 8, zero - best >= 4, runnerUp - best >= 1 else { return nil }
        return Self(deltaY: winner, meanError: best,
                    overlapFraction: Double(height - abs(winner)) / Double(height))
    }
}

struct OCRScrollGeometry: Sendable {
    let deltaY: Int
    let body: CGRect
    let error: Double
    let support: Int
}

/// Sparse native-resolution edge matching. Downsampled motion is a search hint,
/// never evidence that OCR may be reused. Fixed chrome can contribute outliers.
enum OCRScrollMatcher {
    static func estimate(previous: FrameComparisonImage, current: FrameComparisonImage,
                         hint: Int?) -> OCRScrollGeometry? {
        guard previous.width == current.width, previous.height == current.height,
              previous.sourceSize == current.sourceSize,
              previous.width == Int(previous.sourceSize.width), previous.height == Int(previous.sourceSize.height),
              previous.width >= 128, previous.height >= 192,
              previous.pixels.count == previous.width * previous.height,
              current.pixels.count == previous.pixels.count else { return nil }
        let w = previous.width, h = previous.height
        struct Point { let x: Int; let y: Int; let value: Int; let prior: Int }
        var points: [Point] = []
        // 12 x 12 spatially distributed high-contrast samples; no whole-image
        // scan for each candidate displacement.
        for band in 0..<12 {
            for column in 1...12 {
                let x = column * w / 13
                var contrast = 24, winner: Int?
                for y in max(1, band * h / 12)..<max(2, (band + 1) * h / 12) {
                    let difference = abs(Int(previous.pixels[y*w+x]) - Int(previous.pixels[(y-1)*w+x]))
                    if difference > contrast { contrast = difference; winner = y }
                }
                if let y = winner { points.append(Point(x: x, y: y,
                    value: Int(previous.pixels[y*w+x]), prior: Int(previous.pixels[(y-1)*w+x]))) }
            }
        }
        guard points.count >= 24 else { return nil }
        let radius = max(16, FrameComparisonProfile.divisor * 2)
        let seed = hint ?? 0
        var best = Double.infinity, second = Double.infinity, dy = 0
        func score(_ delta: Int) -> Double {
            var histogram = [Int](repeating: 0, count: 49)
            for point in points {
                let y = point.y + delta
                let error = y <= 0 || y >= h ? 48 : min(48,
                    max(abs(point.value - Int(current.pixels[y*w+point.x])),
                        abs(point.prior - Int(current.pixels[(y-1)*w+point.x]))))
                histogram[error] += 1
            }
            let count = max(1, points.count * 3 / 4)
            var remaining = count, sum = 0
            for error in histogram.indices {
                let used = min(remaining, histogram[error])
                sum += used * error; remaining -= used
                if remaining == 0 { break }
            }
            return Double(sum) / Double(count)
        }
        // A native fallback search handles aliasing of thin text in the coarse
        // image. Bound motion to one third of the viewport; larger jumps go full.
        let all = Array((-h/3)...(h/3))
        let preferred = all.filter { abs($0-seed) <= radius || abs($0) <= radius }
        // Check distant alternatives too: text repeated at a large line spacing
        // must not look unambiguous merely because it lies outside the hint.
        let candidates = preferred + all.filter { abs($0-seed) > radius && abs($0) > radius }
        for delta in candidates where abs(delta) <= h/3 {
            let error = score(delta)
            if error < best { second = best; best = error; dy = delta }
            else { second = min(second, error) }
        }
        guard abs(dy) >= 2, best <= 6, second - best >= 1, score(0) - best >= 4 else { return nil }
        let supporters = points.filter { point in
            let y = point.y + dy
            return y > 0 && y < h && max(abs(point.value - Int(current.pixels[y*w+point.x])),
                abs(point.prior - Int(current.pixels[(y-1)*w+point.x]))) <= 12
        }
        guard supporters.count * 5 >= points.count * 3,
              Set(supporters.map { $0.y * 12 / h }).count >= 4,
              Set(supporters.map { $0.x * 6 / w }).count >= 3 else { return nil }
        // Infer the moving rectangle from matched support. Uncovered borders
        // remain dirty, so conservative underestimation only costs extra OCR.
        // Changes delimit the moving ink more closely than the sparse sample
        // columns do. Include a margin for whole text boxes, not just the sampled
        // character strokes. A stray local change may broaden this rectangle;
        // fixed-island validation below then conservatively declines reuse.
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in stride(from: 0, to: h, by: 4) {
            for x in stride(from: 0, to: w, by: 4) {
                if abs(Int(previous.pixels[y*w+x]) - Int(current.pixels[y*w+x])) >= 24 {
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let margin = 32
        let x0 = max(0, (minX / margin) * margin - margin)
        let x1 = min(w, ((maxX / margin) + 2) * margin)
        let y0 = max(0, (minY / margin) * margin - margin)
        let y1 = min(h, ((maxY / margin) + 2) * margin)
        let body = CGRect(x: x0, y: y0, width: x1-x0, height: y1-y0)
        // Reject fixed textured islands inside the proposed moving body. This
        // also declines multi-pane layouts rather than applying one shift to all.
        let fixed = points.filter { point in
            guard body.contains(CGPoint(x: point.x, y: point.y)) else { return false }
            let unchanged = max(abs(point.value - Int(current.pixels[point.y*w+point.x])),
                abs(point.prior - Int(current.pixels[(point.y-1)*w+point.x]))) <= 6
            return unchanged && !supporters.contains { $0.x == point.x && $0.y == point.y }
        }
        var movingBody = body
        if fixed.count > 2 {
            // Keep only the supported vertical interior. The subsequent pixel
            // comparison still marks exposed or changed areas outside it dirty.
            guard let first = supporters.map(\.y).min(), let last = supporters.map(\.y).max() else { return nil }
            guard fixed.allSatisfy({ $0.y < first || $0.y > last }) else { return nil }
            movingBody = body.intersection(CGRect(x: x0, y: first, width: x1-x0, height: last-first))
            guard !movingBody.isEmpty else { return nil }
        }
        return OCRScrollGeometry(deltaY: dy, body: movingBody, error: best, support: supporters.count)
    }
}
