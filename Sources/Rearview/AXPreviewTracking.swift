import CoreGraphics
import Foundation

/// One drawable part of a translated line. All artwork uses bottom-left image
/// pixels. Only AXPreviewPixels converts to top-down bitmap row indices.
struct AXPreviewLine: Sendable {
    let itemID: UUID
    let clip: CGRect
    let source: String
    let offset: Int
    let line: Int

    func clipped(to box: CGRect) -> Self? {
        let area = clip.intersection(box)
        guard !area.isNull, !area.isEmpty else { return nil }
        return Self(itemID: itemID, clip: area, source: source, offset: offset, line: line)
    }
}

struct AXPreviewPixels: Sendable {
    let width: Int
    let height: Int
    let data: Data
    private static let format = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    static func canSample(_ box: CGRect) -> Bool { box.width >= 5 && box.height >= 4 }

    init?(_ image: CGImage) {
        let w = image.width, h = image.height
        guard w > 0, h > 0, w <= Int.max / h / 4 else { return nil }
        width = w
        height = h
        // CaptureImageRenderer already owns a tightly packed sRGB BGRA buffer.
        // A still image or a test capture may use a different format or stride.
        if image.bitsPerComponent == 8, image.bitsPerPixel == 32, image.bytesPerRow == w * 4,
           image.bitmapInfo.rawValue == Self.format, image.colorSpace?.name == CGColorSpace.sRGB,
           let bytes = image.dataProvider?.data, CFDataGetLength(bytes) == w * h * 4 {
            data = Data(referencing: bytes as NSData)
            return
        }
        var pixels = Data(count: w * h * 4)
        let ok = pixels.withUnsafeMutableBytes { bytes in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w * 4, space: space, bitmapInfo: Self.format) else { return false }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        data = pixels
    }

    func compatible(_ other: Self) -> Bool { width == other.width && height == other.height }

    private func rows(_ area: CGRect) -> CGRect {
        CGRect(x: area.minX, y: CGFloat(height) - area.maxY, width: area.width, height: area.height).integral
    }

    func matches(_ area: CGRect, in next: Self, dy: Int) -> Bool {
        guard compatible(next), area.width > 0, area.height > 0 else { return false }
        let box = rows(area)
        return AXYomiRecognition.samePixels(data, next.data, width: width, height: height,
            source: box, destination: box.offsetBy(dx: 0, dy: CGFloat(-dy)))
    }

    struct Anchor: Sendable {
        let index: Int
        let a: UInt32
        let b: UInt32
    }

    func anchor(for area: CGRect) -> Anchor? {
        let box = rows(area)
        guard Self.canSample(box),
              CGRect(x: 0, y: 0, width: width, height: height).contains(box) else { return nil }
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Anchor? in
            var edge = 39
            var best: Anchor?
            for row in stride(from: Int(box.minY) + 1, to: Int(box.maxY) - 1, by: 3) {
                let base = row * width
                for i in stride(from: base + Int(box.minX) + 1, to: base + Int(box.maxX) - 2, by: 3) {
                    let a = raw.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)
                    let b = raw.loadUnaligned(fromByteOffset: (i + 2) * 4, as: UInt32.self)
                    let score = abs(Int((a >> 8) & 255) - Int((b >> 8) & 255))
                    if score > edge {
                        edge = score
                        best = Anchor(index: i, a: a, b: b)
                    }
                }
                if edge >= 146 { break }
            }
            return best
        }
    }

    /// A high-contrast sample only proposes offsets. Full, unscaled original
    /// pixels must agree, and a second match makes a row ambiguous.
    func offset(_ anchor: Anchor, area: CGRect, in next: Self, requireUnique: Bool = true) -> Int? {
        guard compatible(next) else { return nil }
        let box = rows(area)
        return next.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int? in
            var found: Int?
            for dy in (Int(box.maxY) - height)...Int(box.minY) {
                let i = anchor.index - dy * width
                guard raw.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self) == anchor.a,
                      raw.loadUnaligned(fromByteOffset: (i + 2) * 4, as: UInt32.self) == anchor.b,
                      matches(area, in: next, dy: dy) else { continue }
                if !requireUnique { return dy }
                if found != nil { return nil }
                found = dy
            }
            return found
        }
    }
}

struct AXPreviewTracking: Sendable {
    struct Placement: Sendable, Equatable {
        let index: Int
        let dy: Int
    }

    private struct Sample: Sendable {
        let area: CGRect
        let anchor: AXPreviewPixels.Anchor?
        let unique: Bool
    }

    private let samples: [Sample]
    let original: AXPreviewPixels

    init(original: AXPreviewPixels, areas: [CGRect]) {
        self.original = original
        samples = areas.map { area in
            let anchor = original.anchor(for: area)
            let unique = anchor.map { original.offset($0, area: area, in: original) == 0 } ?? false
            return Sample(area: area, anchor: anchor, unique: unique)
        }
    }

    func placements(in next: AXPreviewPixels, allowScroll: Bool) -> [Placement] {
        guard original.compatible(next) else { return [] }
        if original.data == next.data { return samples.indices.map { .init(index: $0, dy: 0) } }
        // A scrollbar may fade outside the translated area. If every painted
        // pixel is stationary and distinct rows still identify the content,
        // even a short, low-contrast clip can stay with the group. A change
        // to any one clip goes through individual verification below.
        if samples.allSatisfy({ original.matches($0.area, in: next, dy: 0) }),
           let first = samples.first(where: { $0.unique }),
           samples.contains(where: { $0.unique && abs($0.area.minY - first.area.minY) >= 1 }) {
            return samples.indices.map { .init(index: $0, dy: 0) }
        }
        var votes: [Int: Set<Int>] = [:]
        if allowScroll {
            for sample in samples {
                if Task.isCancelled { return [] }
                guard sample.unique, let anchor = sample.anchor,
                      let dy = original.offset(anchor, area: sample.area, in: next) else { continue }
                votes[dy, default: []].insert(Int(sample.area.minY.rounded()))
            }
        }
        // A fixed header can coexist with scrolling text. Two cells in the
        // same row alone cannot certify an offset in a repeating table.
        let offsets = votes.compactMap { $0.value.count >= 2 && $0.key != 0 ? $0.key : nil }
        var result: [Placement] = []
        for (index, sample) in samples.enumerated() {
            // A uniform part of a clipped line can match any blank page.
            // Only an identical full capture may use it without evidence.
            guard sample.anchor != nil else { continue }
            let area = sample.area
            let fixed = original.matches(area, in: next, dy: 0)
            let moved = offsets.count <= 2 ? offsets.filter { original.matches(area, in: next, dy: $0) } : []
            if fixed && moved.isEmpty {
                result.append(.init(index: index, dy: 0))
            } else if !fixed && moved.count == 1 {
                result.append(.init(index: index, dy: moved[0]))
            }
        }
        return result
    }
}
