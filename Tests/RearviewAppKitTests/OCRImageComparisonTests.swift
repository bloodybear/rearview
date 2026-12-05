import XCTest
@testable import Rearview

final class OCRImageComparisonTests: XCTestCase {
    func testRenderedPixelsKeepCaptureTopLeftOriginAndOddDimensions() throws {
        let width = 65, height = 97
        var pixels = [UInt8](repeating: 255, count: width * height)
        for y in 8..<24 { for x in 8..<24 { pixels[y*width+x] = 0 } }
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8,
            bitsPerPixel: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: CGDataProvider(data: Data(pixels) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent))
        let result = try XCTUnwrap(FrameComparisonImage.make(image, frameID: 1, divisor: 1))
        XCTAssertEqual(result.pixels[10*width+10], 0)
        XCTAssertEqual(result.pixels[80*width+10], 255)
        let small = try XCTUnwrap(FrameComparisonImage.make(image, frameID: 1, divisor: 32))
        XCTAssertEqual(small.width, 3); XCTAssertEqual(small.height, 4)
    }

    func testTransparentPixelsDoNotAccumulateInReusedDestination() throws {
        let rgba = [UInt8](repeating: 100, count: 64*64*4)
        let image = try XCTUnwrap(CGImage(width: 64, height: 64, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 64*4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: Data(rgba) as CFData)!, decode: nil, shouldInterpolate: true, intent: .defaultIntent))
        let reference = try XCTUnwrap(FrameComparisonImage.make(image, frameID: 1, divisor: 16, quality: .medium))
        var pixels = [UInt8](repeating: 255, count: 16)
        for _ in 0..<4 {
            let result = try XCTUnwrap(FrameComparisonImage.render(image, frameID: 2, divisor: 16, quality: .medium, pixels: &pixels))
            XCTAssertEqual(result.pixels, reference.pixels)
        }
    }

    func testSeparatedChangesAndDiagonalConnectivity() throws {
        let old = FrameComparisonImage(frameID: 1, sourceSize: CGSize(width: 320, height: 320), width: 10, height: 10, pixels: Array(repeating: 100, count: 100))
        var new = old
        new.pixels[11] = 150; new.pixels[22] = 150; new.pixels[88] = 150
        let regions = try XCTUnwrap(new.regions(comparedTo: old))
        XCTAssertEqual(regions.count, 2)
        XCTAssertTrue(regions.contains { $0.contains(CGRect(x: 32, y: 32, width: 64, height: 64)) })
    }
    func testPartialReferenceUpdatePreservesUnprocessedChange() throws {
        var old = FrameComparisonImage(frameID: 1, sourceSize: CGSize(width: 320, height: 320), width: 10, height: 10, pixels: Array(repeating: 100, count: 100))
        var new = old
        new.pixels[11] = 150; new.pixels[88] = 150
        old.apply(new, inside: [CGRect(x: 32, y: 32, width: 32, height: 32)])
        XCTAssertEqual(old.pixels[11], 150)
        XCTAssertEqual(old.pixels[88], 100)
        XCTAssertEqual(try XCTUnwrap(new.regions(comparedTo: old)).count, 1)
    }
    func testSubthresholdDifferencesAreNotConsumed() throws {
        let old = FrameComparisonImage(frameID: 1, sourceSize: CGSize(width: 32, height: 32), width: 1, height: 1, pixels: [100])
        var current = old; current.pixels[0] = 107
        XCTAssertEqual(current.regions(comparedTo: old)?.count, 0)
        current.pixels[0] = 109
        XCTAssertEqual(current.regions(comparedTo: old)?.count, 1)
    }
}
