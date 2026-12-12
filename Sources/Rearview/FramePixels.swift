import CoreGraphics
import Foundation

/// Top-down, tightly packed BGRA view of an original capture.
struct FramePixels: Sendable {
    let width: Int
    let height: Int
    let data: Data
    private static let format = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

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
}

extension FramePixels {
    /// Compare complete rows first. Only a differing row needs individual pixel
    /// inspection. Keep separate horizontal bands so edits to distant lines
    /// don't invalidate everything between them.
    func difference(to other: Self) -> (boxes: [CGRect], verticalBar: CGRect?) {
        precondition(compatible(other))
        return data.withUnsafeBytes { (a: UnsafeRawBufferPointer) in
            other.data.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                let p = a.baseAddress!, q = b.baseAddress!
                let stride = width * 4
                var boxes: [CGRect] = []
                var solid = true
                for y in 0..<height {
                    let row = y * stride
                    guard memcmp(p + row, q + row, stride) != 0 else { continue }
                    func same(_ x: Int) -> Bool {
                        let offset = row + x * 4
                        return p.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                            == q.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                    }
                    var left = 0, right = width - 1
                    while same(left) { left += 1 }
                    while right > left && same(right) { right -= 1 }
                    let line = CGRect(x: left, y: y, width: right - left + 1, height: 1)
                    if let last = boxes.last, last.maxY == line.minY {
                        if line.minX != last.minX || line.width != last.width { solid = false }
                        boxes[boxes.count - 1] = last.union(line)
                    } else {
                        boxes.append(line)
                    }
                    if solid && (right - left > 8 || (left...right).contains(where: same)) { solid = false }
                }
                return (boxes, solid && boxes.count == 1 ? boxes.first : nil)
            }
        }
    }
}
