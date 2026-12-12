import AppKit
import XCTest
@testable import Rearview

@MainActor final class OCRVisionCropTests: XCTestCase {
    func testBottomRight5KCropOwnsTheLastRowAndKeepsTheTextUpright() async throws {
        let size = CGSize(width: 5120, height: 2880)
        let context = try XCTUnwrap(CGContext(data: nil, width: 5120, height: 2880, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(origin: .zero, size: size))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        ("設定を保存します" as NSString).draw(at: CGPoint(x: 4510, y: 32),
            withAttributes: [.font: NSFont.systemFont(ofSize: 48), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        let image = try XCTUnwrap(context.makeImage())
        let crop = CGRect(x: 4417, y: 2700, width: 703, height: 180)
        let region = try XCTUnwrap(ocrVisionCrop(image, to: crop))
        XCTAssertEqual(region.bytesPerRow, 703 * 4)
        XCTAssertEqual(region.height, 180)
        let batch = try await OCRService().recognize(image: image, mode: .realtime,
            regionOfInterest: OCRPartialSnapshot.normalized(crop, size: size), settings: .init(minimumTextHeight: 0.001),
            context: .init(provider: .vision))
        let line = try XCTUnwrap(batch.lines.first { $0.sourceText.contains("設定") })
        XCTAssertTrue(crop.contains(OCRPartialSnapshot.pixels(line.normalizedRect, size: size)))
        XCTAssertLessThan(line.normalizedRect.midY, 0.04)
        XCTAssertNil(ocrVisionCrop(image, to: crop.offsetBy(dx: 1, dy: 0)))
    }

    func testCroppedRecognitionMapsLineAndCharacterGeometryBackToCapture() async throws {
        let context = CGContext(data:nil,width:1000,height:1000,bitsPerComponent:8,bytesPerRow:0,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(NSColor.white.cgColor);context.fill(CGRect(x:0,y:0,width:1000,height:1000))
        NSGraphicsContext.saveGraphicsState();NSGraphicsContext.current=NSGraphicsContext(cgContext:context,flipped:false)
        ("設定を保存します" as NSString).draw(at:CGPoint(x:150,y:600),withAttributes:[.font:NSFont.systemFont(ofSize:40),.foregroundColor:NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        let image=context.makeImage()!, crop=CGRect(x:100,y:300,width:700,height:150)
        let roi=OCRPartialSnapshot.normalized(crop,size:CGSize(width:1000,height:1000))
        let service=OCRService(), settings=OCRSettings(minimumTextHeight:0.001,imageScale:1)
        let standalone=try await service.recognize(image:image.cropping(to:crop)!,mode:.realtime,settings:settings,context:.init(provider:.vision))
        let placed=try await service.recognize(image:image,mode:.realtime,regionOfInterest:roi,settings:settings,context:.init(provider:.vision))
        XCTAssertFalse(standalone.lines.isEmpty)
        XCTAssertEqual(standalone.lines.map(\.sourceText),placed.lines.map(\.sourceText))
        for (a,b) in zip(standalone.lines,placed.lines) {
            let expected=CGRect(x:0.1+a.normalizedRect.minX*0.7,y:0.55+a.normalizedRect.minY*0.15,width:a.normalizedRect.width*0.7,height:a.normalizedRect.height*0.15)
            XCTAssertEqual(b.normalizedRect.minX,expected.minX,accuracy:1e-6)
            XCTAssertEqual(b.normalizedRect.minY,expected.minY,accuracy:1e-6)
            let fragments=a.selectionGeometrySource!.fragments(), mapped=b.selectionGeometrySource!.fragments()
            XCTAssertEqual(fragments.map(\.text),mapped.map(\.text))
            for (x,y) in zip(fragments,mapped) {
                XCTAssertEqual(y.normalizedRect.minX,0.1+x.normalizedRect.minX*0.7,accuracy:1e-6)
                XCTAssertEqual(y.normalizedRect.minY,0.55+x.normalizedRect.minY*0.15,accuracy:1e-6)
            }
        }
    }
}
