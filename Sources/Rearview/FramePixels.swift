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
