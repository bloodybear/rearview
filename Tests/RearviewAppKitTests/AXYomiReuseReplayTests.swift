#if DEBUG && !LST_EXCLUDE_DEBUG_FEATURES
import AppKit
import ImageIO
import XCTest
import NotionAXCore
@testable import Rearview

final class AXYomiReuseReplayTests: XCTestCase {
    func testSavedCaptureReuseAndFullReference() async throws {
        let env=ProcessInfo.processInfo.environment
        guard let path=env["REARVIEW_YOMI_REUSE_TRACE"],let output=env["REARVIEW_YOMI_REUSE_OUTPUT"] else {throw XCTSkip("Explicit saved trace required")}
        let root=URL(fileURLWithPath:path),dest=URL(fileURLWithPath:output)
        try FileManager.default.createDirectory(at:dest,withIntermediateDirectories:true)
        let library=URL(fileURLWithPath:FileManager.default.currentDirectoryPath).appendingPathComponent("dist/Rearview-dev.app/Contents/Frameworks/librearview_yomi.dylib")
        let ocr=YomiOCR(libraryURL:library)
        let worker=AXYomiRecognition { try await ocr.recognize($0,scale:$1).lines ?? [] }
        func load(_ n:Int)throws->CGImage {
            let url=root.appendingPathComponent("capture-\(n).png")
            let source=try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL,nil))
            return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source,0,nil))
        }
        let before=try load(16),after=try load(19),same=try load(23)
        let rows=try Data(contentsOf:root.appendingPathComponent("events.jsonl")).split(separator:10).map {try JSONDecoder().decode(RefreshTraceRow.self,from:Data($0))}
        let full=try await worker.prepare(image:before,scale:1,key:"replay",frame:16,plan:nil);worker.commit(full)
        let oldPixels=try XCTUnwrap(FrameComparisonImage.make(before,frameID:16,divisor:1))
        let newPixels=try XCTUnwrap(FrameComparisonImage.make(after,frameID:19,divisor:1))
        let scroll=try XCTUnwrap(OCRScrollPlan.make(previous:oldPixels,current:newPixels,coarsePrevious:nil,coarseCurrent:nil))
        XCTAssertEqual(scroll.geometry.deltaY,-2)
        var metrics:[[String:Any]]=[]
        var referenceImage=before
        var referenceLines=full.lines
        func measure(_ image:CGImage,_ frame:UInt64,_ plan:AXYomiRecognition.Plan?) async throws -> AXYomiRecognition.Output {
            let start=CFAbsoluteTimeGetCurrent()
            let result=try await worker.prepare(image:image,scale:1,key:"replay",frame:frame,plan:plan)
            let elapsed=(CFAbsoluteTimeGetCurrent()-start)*1000
            let controlStart=CFAbsoluteTimeGetCurrent()
            let control=try await ocr.recognize(image,scale:1).lines ?? []
            let controlMS=(CFAbsoluteTimeGetCurrent()-controlStart)*1000
            // Full references remain visible; disagreement is not silently called success.
            let texts=result.lines.map {$0.Words.map(\.Text).joined()}
            let expected=control.map {$0.Words.map(\.Text).joined()}
            let overlap=Set(texts).intersection(expected).count
            var correctionMetrics:[String:Any]=[:]
            if frame == 19 {
                let task=try XCTUnwrap(rows.first {$0.capture=="capture-19" && $0.event=="yomi"}?.task)
                let assets=Dictionary(rows.filter{$0.task==task && $0.event=="asset"}.compactMap {r -> (String,String)? in
                    guard let label=r.fields["label"],let file=r.fields["file"] else {return nil};return (label,file)
                },uniquingKeysWith:{$1})
                func data(_ label:String)throws->Data {try Data(contentsOf:root.appendingPathComponent(XCTUnwrap(assets[label])))}
                let snapshot=try AXExtractionSnapshot(nodes:data("ax-nodes.json"),selected:data("ax-selected.json"),paragraphs:data("ax-paragraphs.json"),metadata:data("ax-metadata.json"))
                let meta=try JSONSerialization.jsonObject(with:snapshot.metadata) as! [String:Any]
                let s=meta["selectionRegion"] as! [String:Double]
                let selection=CGRect(x:s["x"]!,y:s["y"]!,width:s["width"]!,height:s["height"]!)
                let aligner=AXYomiAlignment()
                let optimized=await aligner.complete(.init(result:.init(reason:"prepared"),lines:Array(result.lines.enumerated())),snapshot:snapshot,selection:selection)
                let reference=await aligner.complete(.init(result:.init(reason:"prepared"),lines:Array(control.enumerated())),snapshot:snapshot,selection:selection)
                let geometry=(optimized.snapshot ?? snapshot).paragraphUnits.flatMap {$0.lineRanges.map(\.box)}
                let expectedGeometry=(reference.snapshot ?? snapshot).paragraphUnits.flatMap {$0.lineRanges.map(\.box)}
                XCTAssertEqual(geometry.count,expectedGeometry.count)
                let maxY=zip(geometry,expectedGeometry).map {abs($0.y-$1.y)}.max() ?? 0
                correctionMetrics=["optimizedMatches":optimized.matches.count,"fullMatches":reference.matches.count,"maxLineYDifference":maxY]
                XCTAssertLessThanOrEqual(maxY,1,"Optimized AX rendering coordinates must agree with full recognition")
            }

            // Fresh full OCR can read identical glyph pixels differently after a translation
            // changes detector grouping. Preserve that discrepancy and validate reused evidence.
            let a=try XCTUnwrap(FrameComparisonImage.make(referenceImage,frameID:0,divisor:1))
            let b=try XCTUnwrap(FrameComparisonImage.make(image,frameID:frame,divisor:1))
            var supported=true
            for line in result.lines where !control.contains(where:{$0.Words.map(\.Text).joined()==line.Words.map(\.Text).joined()}) {
                let dy=plan?.scroll?.geometry.deltaY ?? 0
                guard let old=referenceLines.first(where:{AXYomiRecognition.moved($0,y:dy)==line}) else {supported=false;continue}
                let from=AXYomiRecognition.rect(old.Box,scale:1).integral
                let to=AXYomiRecognition.rect(line.Box,scale:1).integral
                for y in 0..<Int(from.height) {
                    for x in 0..<Int(from.width) {
                        let p=(Int(from.minY)+y)*a.width+Int(from.minX)+x
                        let q=(Int(to.minY)+y)*b.width+Int(to.minX)+x
                        if p<0 || q<0 || p>=a.pixels.count || q>=b.pixels.count || a.pixels[p] != b.pixels[q] {supported=false}
                    }
                }
            }
            XCTAssertTrue(supported,"Any full-OCR text difference must be supported by identical cached source pixels")
            metrics.append(["coordinateComparison":correctionMetrics,"frame":frame,"strategy":result.strategy,"fallback":result.fallback,"calls":result.calls,"reused":result.reused,
                "ms":elapsed,"fullMS":controlMS,"lines":result.lines.count,"fullLines":control.count,"commonTexts":overlap,
                "textEqual":texts==expected,"differentTextsSupportedByIdenticalPixels":supported,"regions":result.regions.map{[$0.minX,$0.minY,$0.width,$0.height]}])
            try JSONEncoder().encode(result.lines).write(to:dest.appendingPathComponent("\(frame)-optimized.json"))
            try JSONEncoder().encode(control).write(to:dest.appendingPathComponent("\(frame)-full.json"))
            return result
        }
        let moved=try await measure(after,19,.init(reference:16,dirty:scroll.dirty,scroll:scroll));worker.commit(moved);referenceImage=after;referenceLines=moved.lines
        let unchanged=try await measure(same,23,nil)
        XCTAssertEqual(unchanged.strategy,"identical");XCTAssertEqual(unchanged.calls,0);XCTAssertEqual(unchanged.lines,moved.lines);worker.commit(unchanged);referenceImage=same;referenceLines=unchanged.lines
        let ctx=try XCTUnwrap(CGContext(data:nil,width:after.width,height:after.height,bitsPerComponent:8,bytesPerRow:after.width*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(after,in:CGRect(x:0,y:0,width:after.width,height:after.height))
        // Delete a small body fragment. Crops must verify deletion or conservatively go full.
        let dirty=CGRect(x:20,y:300,width:220,height:28)
        ctx.setFillColor(CGColor(gray:1,alpha:1));ctx.fill(CGRect(x:dirty.minX,y:CGFloat(after.height)-dirty.maxY,width:dirty.width,height:dirty.height))
        let changed=try XCTUnwrap(ctx.makeImage())
        _ = try await measure(changed,24,.init(reference:23,dirty:[dirty],scroll:nil))
        try JSONSerialization.data(withJSONObject:metrics,options:[.prettyPrinted,.sortedKeys]).write(to:dest.appendingPathComponent("summary.json"))
        XCTAssertTrue(metrics.allSatisfy{($0["differentTextsSupportedByIdenticalPixels"] as? Bool)==true})
    }
}
#endif
