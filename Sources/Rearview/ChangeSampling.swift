import CoreGraphics
import Foundation

/// The capture rate and the tolerance for small changes are independent.
enum ChangeSensitivity: String, CaseIterable, Sendable {
    case low, normal, high

    static let key = "captureChangeSensitivity"
    static func load(from defaults: UserDefaults = .standard) -> Self {
        Self(rawValue: defaults.string(forKey: key) ?? "") ?? .normal
    }

    var threshold: Int {
        switch self { case .low: 44; case .normal: 30; case .high: 18 }
    }

    var diffuseThreshold: Int { self == .normal ? 37 : threshold }

    // Sampling pitch in points. Bound the cost for large Retina captures.
    var pitch: Double {
        switch self { case .low: 6.5; case .normal: 3.25; case .high: 3 }
    }

    func minimumPixels(in bounds: CGRect, scale: Double) -> Int {
        // A short stroke can be significant in a small selection.
        switch self {
        case .low: return Int(32 * scale * scale)
        case .normal: return Int(min(18 * scale * scale, max(4, bounds.width * bounds.height / 8_000)))
        case .high: return 1
        }
    }
}

/// A sampled view of the last admitted capture. Color conversion is confined
/// to the thumbnail. Reading CGDataProvider.data may copy the entire image.
struct ChangeSamples: Sendable {
    let sensitivity: ChangeSensitivity
    let scale: Double
    let width: Int
    let height: Int
    let values: [UInt8]

    init?(_ image: CGImage, scale: Double, sensitivity: ChangeSensitivity) {
        self.sensitivity = sensitivity
        self.scale = scale
        let pitch = sensitivity.pitch * max(1, scale)
        func samples(_ span: Int) -> Int {
            let ceiling = Int(ceil(1536 / sensitivity.pitch))
            let floor = min(sensitivity == .high ? 216 : 160, span / 2)
            let target = Int(ceil(Double(span) / pitch))
            return max(1, min(ceiling, max(floor, target)))
        }
        width = samples(image.width)
        height = samples(image.height)
        guard let context = Self.context(width, height), let data = context.data else { return nil }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let p = data.assumingMemoryBound(to: UInt8.self)
        var bytes = [UInt8](repeating: 0, count: width * height)
        for index in bytes.indices {
            let i = index * 4
            bytes[index] = UInt8((Int(p[i]) + 2 * Int(p[i+1]) + Int(p[i+2])) >> 2)
        }
        withExtendedLifetime(context) {}
        values = bytes
    }

    static func context(_ width: Int, _ height: Int) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.setBlendMode(.copy)
        return context
    }

    struct Difference {
        let box: CGRect
        let count: Int
        let clustered: Bool
        let indices: [Int]
        let isDiffuse: Bool
    }

    func compare(to old: Self, image: CGImage, threshold: Int) -> Difference? {
        precondition(width == old.width && height == old.height)
        var x0 = width, y0 = height, x1 = 0, y1 = 0, count = 0, strong = 0
        var indices = [Int]()
        var clustered = false
        let diffuseThreshold = sensitivity.diffuseThreshold
        for i in values.indices {
            let diff = abs(Int(values[i]) - Int(old.values[i]))
            if diff < threshold { continue }
            if diff >= diffuseThreshold { strong += 1 }
            let x = i % width, y = i / width
            x0 = min(x0, x); x1 = max(x1, x)
            y0 = min(y0, y); y1 = max(y1, y)
            count += 1
            if count <= 12 { indices.append(i) }
            if !clustered && count > 1 {
                for row in max(0, y-2)...y {
                    for column in max(0, x-2)...min(width-1, x+2) {
                        let j = row * width + column
                        if j < i && abs(Int(values[j]) - Int(old.values[j])) >= threshold {
                            clustered = true
                            break
                        }
                    }
                    if clustered { break }
                }
            }
        }
        guard count > 0 else { return nil }
        let sx = CGFloat(image.width) / CGFloat(width), sy = CGFloat(image.height) / CGFloat(height)
        let box = CGRect(x: CGFloat(x0)*sx, y: CGFloat(y0)*sy, width: CGFloat(x1-x0+1)*sx,
                         height: CGFloat(y1-y0+1)*sy).integral
        // Weak brightness fluctuations in distant blocks of a shared screen
        // should not drown out an edit. A dense patch or fade stays eligible
        // even at the lower threshold.
        let area = (x1-x0+1) * (y1-y0+1)
        let diffuse = count > indices.count && area * 4 >= values.count && count * 8 < area && strong * 2 < count
        return Difference(box: box, count: count, clustered: clustered, indices: indices, isDiffuse: diffuse)
    }

    /// A few changes at opposite ends of the page can be multiple edits
    /// or two marks left by one small moving object. Inspect them separately
    /// within the same work budget as a single patch.
    private func patches(for delta: Difference, in bounds: CGRect) -> [CGRect]? {
        let margin = ceil(12 * scale)
        let budget = min(128_000, bounds.width * bounds.height / 3)
        func padded(_ box: CGRect) -> CGRect {
            box.insetBy(dx: -margin, dy: -margin).integral.intersection(bounds)
        }
        func fits(_ patch: CGRect) -> Bool {
            patch.width <= 160 * scale && patch.height <= 96 * scale && patch.width * patch.height <= budget
        }
        let whole = padded(delta.box)
        if fits(whole) { return [whole] }
        guard delta.indices.count == delta.count else { return nil }
        let sx = bounds.width / CGFloat(width), sy = bounds.height / CGFloat(height)
        var parts = [CGRect]()
        for index in delta.indices {
            let cell = CGRect(x: CGFloat(index % width) * sx, y: CGFloat(index / width) * sy,
                              width: sx, height: sy)
            let patch = padded(cell)
            if let i = parts.firstIndex(where: { $0.intersects(patch) }) {
                parts[i] = parts[i].union(patch)
            } else {
                guard parts.count < 3 else { return nil }
                parts.append(patch)
            }
        }
        guard parts.allSatisfy(fits), parts.reduce(0, { $0 + $1.width * $1.height }) <= budget else { return nil }
        return parts
    }

    func inspect(_ delta: Difference, from a: CGImage, to b: CGImage, threshold: Int) -> (damage: [CGRect], bar: CGRect?)? {
        let bounds = CGRect(x: 0, y: 0, width: b.width, height: b.height)
        guard let patches = patches(for: delta, in: bounds) else { return nil }
        let minimum = sensitivity.minimumPixels(in: bounds, scale: scale)
        var damage = [CGRect]()
        for patch in patches {
            guard let detail = Self.detail(a, b, in: patch, threshold: threshold) else { return nil }
            let box = detail.bounds
            if patches.count == 1, detail.solid, box.width <= 2 * scale,
               (8 * scale...40 * scale).contains(box.height) {
                return ([box], box)
            }
            if detail.pixels >= minimum { damage.append(box) }
        }
        return (damage, nil)
    }

    /// Render just the ambiguous patch in native coordinates. Drawing into a
    /// clipped bitmap avoids copying both full providers to inspect one glyph.
    private static func detail(_ a: CGImage, _ b: CGImage, in box: CGRect, threshold: Int)
        -> (bounds: CGRect, pixels: Int, solid: Bool)? {
        let w = Int(box.width), h = Int(box.height)
        guard let ca = context(w, h), let cb = context(w, h),
              let pa = ca.data, let pb = cb.data else { return nil }
        let rect = CGRect(x: -box.minX, y: box.maxY - CGFloat(a.height), width: CGFloat(a.width), height: CGFloat(a.height))
        ca.draw(a, in: rect)
        cb.draw(b, in: rect)
        let p = pa.assumingMemoryBound(to: UInt8.self), q = pb.assumingMemoryBound(to: UInt8.self)
        var x0 = w, y0 = h, x1 = 0, y1 = 0, count = 0
        var rows = [Int](repeating: 0, count: h), columns = [Int](repeating: 0, count: w)
        for y in 0..<h {
            for x in 0..<w {
                let k = 4 * (y*w + x)
                let blue = Int(p[k]) - Int(q[k])
                let green = Int(p[k+1]) - Int(q[k+1])
                let red = Int(p[k+2]) - Int(q[k+2])
                let delta = blue + 2 * green + red
                if abs(delta) < threshold * 4 { continue }
                x0 = min(x0, x); x1 = max(x1, x)
                y0 = min(y0, y); y1 = max(y1, y)
                count += 1
                rows[y] += 1
                columns[x] += 1
            }
        }
        withExtendedLifetime((ca, cb)) {}
        let bounds = CGRect(x: x0, y: y0, width: x1-x0+1, height: y1-y0+1)
            .offsetBy(dx: box.minX, dy: box.minY)
        // A moving speck changes both its old and new locations. Do not
        // combine distant marks into one larger edit.
        func strongestBand(_ histogram: [Int]) -> Int {
            var run = 0, peak = 0
            for pixels in histogram {
                run = pixels == 0 ? 0 : run + pixels
                peak = max(peak, run)
            }
            return peak
        }
        let support = min(strongestBand(rows), strongestBand(columns))
        return (bounds, support, count > 0 && count == (x1-x0+1)*(y1-y0+1))
    }
}

extension ChangeSamples {
    /// A recognition job may finish several edits behind. Compare that job's
    /// samples to the admitted frame at the same pitch. Keep separate bands
    /// to avoid invalidating all the content between two distant edits.
    func bands(since old: Self, size: CGSize, sampleArea: CGRect? = nil, threshold: Int? = nil) -> [CGRect] {
        precondition(width == old.width && height == old.height)
        let sx = size.width / CGFloat(width), sy = size.height / CGFloat(height)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let area = sampleArea?.integral.intersection(bounds) ?? bounds
        guard !area.isEmpty else { return [] }
        let columns = Int(area.minX)..<Int(area.maxX)
        let rows = Int(area.minY)..<Int(area.maxY)
        let limit = threshold ?? sensitivity.threshold
        var boxes: [CGRect] = []
        var lastRow = -2
        for y in rows {
            var left = width, right = -1
            for x in columns {
                let i = y * width + x
                if abs(Int(values[i]) - Int(old.values[i])) >= limit {
                    left = min(x, left)
                    right = x
                }
            }
            if right < 0 { continue }
            let box = CGRect(x: CGFloat(left) * sx, y: CGFloat(y) * sy,
                             width: CGFloat(right-left+1) * sx, height: sy).integral
            if lastRow == y - 1 {
                boxes[boxes.count-1] = boxes[boxes.count-1].union(box)
            } else {
                boxes.append(box)
            }
            lastRow = y
        }
        return boxes
    }
}
