#if DEBUG && !LST_EXCLUDE_DEBUG_FEATURES
import AppKit
import XCTest
@testable import Rearview
@testable import NotionAXCore

/// Explicit local image replay with real Yomi. Never opens windows or queries live AX.
final class AXYomiCaptureReplayTests: XCTestCase {
    @MainActor func testCapturedImagesWithRealRecognition() async throws {
        let env=ProcessInfo.processInfo.environment
        guard let path=env["REARVIEW_YOMI_CAPTURE_TRACE"] else { throw XCTSkip("Requires an explicit local capture trace") }
        let root=URL(fileURLWithPath:path)
        let output=URL(fileURLWithPath:try XCTUnwrap(env["REARVIEW_YOMI_CAPTURE_OUTPUT"]))
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
        let library=URL(fileURLWithPath:FileManager.default.currentDirectoryPath).appendingPathComponent("dist/Rearview-dev.app/Contents/Frameworks/librearview_yomi.dylib")
        let aligner=AXYomiAlignment(ocr:YomiOCR(libraryURL:library))
        let rows=try Data(contentsOf:root.appendingPathComponent("events.jsonl")).split(separator:10).map {try JSONDecoder().decode(RefreshTraceRow.self,from:Data($0))}
        let captures=Dictionary(rows.filter{$0.event=="capture"}.map{($0.capture!,$0)},uniquingKeysWith:{$1})
        let tasks=Dictionary(grouping:rows.filter{$0.task != nil},by:{$0.task!})
        var results:[[String:Any]]=[],tableMatches=0
        for (task,events) in tasks.sorted(by:{$0.key<$1.key}) {
            guard events.contains(where:{$0.event=="yomi"}),let capture=events.first?.capture.flatMap({captures[$0]}) else { continue }
            let assets=Dictionary(events.filter{$0.event=="asset"}.compactMap { e -> (String,String)? in
                guard let name=e.fields["label"],let file=e.fields["file"] else {return nil};return(name,file)
            },uniquingKeysWith:{$1})
            func data(_ label:String) throws -> Data {try Data(contentsOf:root.appendingPathComponent(XCTUnwrap(assets[label])))}
            let snapshot=try AXExtractionSnapshot(nodes:data("ax-nodes.json"),selected:data("ax-selected.json"),paragraphs:data("ax-paragraphs.json"),metadata:data("ax-metadata.json"))
            let meta=try JSONSerialization.jsonObject(with:snapshot.metadata) as! [String:Any]
            let s=meta["selectionRegion"] as! [String:Double]
            let region=CGRect(x:s["x"]!,y:s["y"]!,width:s["width"]!,height:s["height"]!)
            let imageURL=root.appendingPathComponent(try XCTUnwrap(capture.fields["image"]))
            let source=try XCTUnwrap(CGImageSourceCreateWithURL(imageURL as CFURL,nil))
            let image=try XCTUnwrap(CGImageSourceCreateImageAtIndex(source,0,nil))
            guard let scale=Double(capture.fields["scale"] ?? "") else {
                results.append(["task":task,"capture":capture.capture!,"skipped":"capture_scale_not_recorded"])
                continue
            }
            let prepared=await aligner.prepare(image:image,selection:region,captureScale:scale)
            XCTAssertEqual(prepared.result.reason,"prepared",task)
            let localReuse = AXYomiTraceReplayTests.localReuse(events, region: region, pixels: CGSize(width: image.width, height: image.height))
            let corrected=await aligner.complete(prepared,snapshot:snapshot,selection:region,localReuse:localReuse)
            let nodes=Dictionary(uniqueKeysWithValues:snapshot.observations.map{($0.id,$0)})
            let tableIDs=Set(snapshot.paragraphUnits.compactMap { p -> Int? in
                var cursor:Int?=p.node,seen=Set<Int>()
                while let id=cursor,seen.insert(id).inserted,let node=nodes[id] {
                    if node.role=="AXCell" {return p.node};cursor=node.parent
                }
                return nil
            })
            let matched=corrected.matches.filter{tableIDs.contains($0.node)};tableMatches += matched.count
            var entry:[String:Any]=["task":task,"capture":capture.capture!,"prepared":prepared.result.reason,"result":corrected.reason,"ocrLines":prepared.lines.count,"matches":corrected.matches.count,"tableParagraphs":tableIDs.count,"tableMatches":matched.count,"coordinates":corrected.corrections.count]
            if let final=corrected.snapshot {
                try final.paragraphs.write(to:output.appendingPathComponent(capture.capture!+"-paragraphs.json"))
                if capture.capture == env["REARVIEW_YOMI_CAPTURE_SAMPLE"],assets["ax-translations.json"] != nil {
                    let entries=try JSONDecoder().decode([AXParagraphTranslation].self,from:data("ax-translations.json"))
                    for (name,model) in [("before",snapshot),("after",final)] {
                        let artwork=AXLineRendering.build(.init(frame:.init(snapshot:model,image:image,frameID:1,receivedAt:0),entries:entries))
                        let ctx=CGContext(data:nil,width:image.width,height:image.height,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
                        let bounds=CGRect(x:0,y:0,width:image.width,height:image.height)
                        ctx.draw(image,in:bounds)
                        if let background=artwork.background {ctx.draw(background,in:bounds)}
                        if let text=artwork.text {ctx.draw(text,in:bounds)}
                        try NSBitmapImageRep(cgImage:ctx.makeImage()!).representation(using:.png,properties:[:])!.write(to:output.appendingPathComponent(capture.capture!+"-"+name+".png"))
                    }
                }
                let old=Dictionary(uniqueKeysWithValues:snapshot.paragraphUnits.map{($0.node,$0)})
                entry["changedTableLines"]=final.paragraphUnits.filter{tableIDs.contains($0.node)}.reduce(0) { total,p in total+p.lineRanges.enumerated().filter { i,l in old[p.node]?.lineRanges.indices.contains(i)==true && old[p.node]!.lineRanges[i].box.y != l.box.y }.count }
            }
            results.append(entry)
        }
        XCTAssertFalse(results.isEmpty);XCTAssertGreaterThan(tableMatches,0)
        try JSONSerialization.data(withJSONObject:results,options:[.prettyPrinted,.sortedKeys]).write(to:output.appendingPathComponent("summary.json"))
    }
}
#endif
