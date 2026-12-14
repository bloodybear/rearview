import CoreImage
import CoreVideo
import Foundation

/// A captured image must own its pixels: retaining a CI-created CGImage can
/// retain a ScreenCaptureKit surface and exhaust the stream's small buffer pool.
enum CaptureImageRenderer {
    static func makeImage(from pixelBuffer: CVPixelBuffer, context: CIContext) -> CGImage? {
        let width = CVPixelBufferGetWidth(pixelBuffer), height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0, let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let rowBytes = width * 4
        var pixels = Data(count: rowBytes * height)
        pixels.withUnsafeMutableBytes { buffer in
            context.render(CIImage(cvPixelBuffer: pixelBuffer), toBitmap: buffer.baseAddress!,
                rowBytes: rowBytes, bounds: CGRect(x: 0, y: 0, width: width, height: height),
                format: .BGRA8, colorSpace: colorSpace)
        }
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: rowBytes, space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue).union(.byteOrder32Little),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
