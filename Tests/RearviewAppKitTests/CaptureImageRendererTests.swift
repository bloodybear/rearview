import CoreImage
import CoreVideo
import XCTest
@testable import Rearview

final class CaptureImageRendererTests: XCTestCase {
    private func makeBuffer() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 8, 6, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer), kCVReturnSuccess)
        return try XCTUnwrap(buffer)
    }
    private func fill(_ buffer: CVPixelBuffer, transparent: Bool = false) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let bytes = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<6 { for x in 0..<8 {
            let i = y*stride+x*4
            bytes[i] = transparent ? 0 : (y < 3 ? 0 : 255)
            bytes[i+1] = 0
            bytes[i+2] = transparent ? 0 : (y < 3 ? 255 : 0)
            bytes[i+3] = transparent ? 0 : 255
        } }
    }
    private func rgba(_ image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width*image.height*4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: image.width,
                height: image.height, bitsPerComponent: 8, bytesPerRow: image.width*4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }
    func testOwnedPixelsKeepExistingColorAndOrientationAfterSourceIsReused() throws {
        let buffer = try makeBuffer(); fill(buffer)
        let context = CIContext(options: [.cacheIntermediates: false])
        let reference = try XCTUnwrap(context.createCGImage(CIImage(cvPixelBuffer: buffer),
            from: CGRect(x: 0, y: 0, width: 8, height: 6)))
        let expected = try rgba(reference)
        let owned = try XCTUnwrap(CaptureImageRenderer.makeImage(from: buffer, context: context))
        XCTAssertEqual(owned.width, 8); XCTAssertEqual(owned.height, 6)
        XCTAssertEqual(try rgba(owned), expected)
        XCTAssertNotEqual(Array(expected.prefix(4)), Array(expected.suffix(4)))
        fill(buffer, transparent: true)
        XCTAssertEqual(try rgba(owned), expected)
        let transparent = try XCTUnwrap(CaptureImageRenderer.makeImage(from: buffer, context: context))
        XCTAssertTrue(try rgba(transparent).allSatisfy { $0 == 0 })
    }
}
