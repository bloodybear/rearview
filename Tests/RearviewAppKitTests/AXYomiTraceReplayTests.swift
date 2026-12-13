import XCTest
import AppKit
@testable import Rearview
@testable import NotionAXCore

/// Opt-in local trace replay: no live AX, OCR, translation, or changes to saved evidence.
final class AXYomiTraceReplayTests: XCTestCase {
    // A missing scroll plan is ambiguous. Recover both planned damage and
    // actual AX reuse from this task, just as the live session does.
    static func localReuse(_ events: [RefreshTraceRow], region: CGRect, pixels: CGSize) -> Bool {
        guard pixels.width > 0, pixels.height > 0,
              let plan = events.last(where: { $0.event == "ax.plan" }),
              plan.fields["strategy"] == "partial",
              !plan.boxes.contains(where: { $0.kind == "body" }),
              let actual = events.last(where: { $0.event == "ax.actual" }) else { return false }
        let changes = plan.boxes.filter { $0.kind == "planned" && $0.rect.count == 4 }.map {
            CGRect(x: region.minX + $0.rect[0] * region.width / pixels.width,
                   y: region.minY + $0.rect[1] * region.height / pixels.height,
                   width: $0.rect[2] * region.width / pixels.width,
                   height: $0.rect[3] * region.height / pixels.height)
        }
        return AXYomiAlignment.isLocalReuse(strategy: actual.fields["strategy"], scroll: nil, changes: changes, selection: region)
    }

    @MainActor func testRecordedFramesAndCorrectionCost() throws {
        guard let path=ProcessInfo.processInfo.environment["REARVIEW_YOMI_TRACE"] else {throw XCTSkip("Requires a locally recorded RefreshTrace")}
        let root=URL(fileURLWithPath:path)
        let output=URL(fileURLWithPath:ProcessInfo.processInfo.environment["REARVIEW_YOMI_OUTPUT"] ?? NSTemporaryDirectory()+"Rearview-YomiReplay-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
        let rows=try Data(contentsOf:root.appendingPathComponent("events.jsonl")).split(separator:10).map {try JSONDecoder().decode(RefreshTraceRow.self,from:Data($0))}
        let tasks=Dictionary(grouping:rows.filter{$0.task != nil},by:{$0.task!})
        let aligner=AXYomiAlignment()
        var results:[[String:Any]]=[]
        for (task,events) in tasks.sorted(by:{$0.key<$1.key}) {
            let assets=Dictionary(events.filter{$0.event=="asset"}.compactMap { e -> (String,String)? in
                guard let name=e.fields["label"],let file=e.fields["file"] else{return nil};return(name,file)
            },uniquingKeysWith:{$1})
            guard events.contains(where:{$0.event=="display.drawn"}),let recognition=assets["yomi-recognition.json"],
                  let nodeFile=assets["ax-nodes.json"],let selectedFile=assets["ax-selected.json"],let paragraphFile=assets["ax-paragraphs.json"],let metadataFile=assets["ax-metadata.json"] else {continue}
            func data(_ file:String) throws -> Data {try Data(contentsOf:root.appendingPathComponent(file))}
            let snapshot=try AXExtractionSnapshot(nodes:data(nodeFile),selected:data(selectedFile),paragraphs:data(paragraphFile),metadata:data(metadataFile))
            guard let body=AXYomiBody(snapshot:snapshot) else {continue}
            let metadata=try JSONSerialization.jsonObject(with:snapshot.metadata) as! [String:Any]
            let selection=metadata["selectionRegion"] as! [String:Double]
            let region=CGRect(x:selection["x"]!,y:selection["y"]!,width:selection["width"]!,height:selection["height"]!)
            let capture = rows.first { $0.event == "capture" && $0.capture == events.first?.capture }
            let pixels = CGSize(width: Double(capture?.fields["width"] ?? "") ?? 0,
                                height: Double(capture?.fields["height"] ?? "") ?? 0)
            let localReuse = Self.localReuse(events, region: region, pixels: pixels)
            let lines=try JSONDecoder().decode([YomiOCRResult.Line].self,from:data(recognition))
            let prepared=AXYomiAlignment.Prepared(result:.init(reason:"prepared"),lines:Array(lines.enumerated()))
            let sources=snapshot.paragraphUnits.filter{body.paragraphIDs.contains($0.node)}.flatMap { p in p.lineRanges.enumerated().map { i,l in AXYomiMatching.Source(node:p.node,line:i,text:l.text,y:l.box.y,height:l.box.height) } }
            var oldTimes:[Double]=[],newTimes:[Double]=[],oldCPU:[Double]=[],newCPU:[Double]=[]
            var last:AXYomiAlignment.Result?
            for iteration in 0..<25 {
                // Alternate order to avoid systematically favoring warm caches.
                func old() throws {
                    let start=DispatchTime.now().uptimeNanoseconds,cpu=clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    let matches=AXYomiMatching.matches(sources:sources,lines:prepared.lines,originY:region.minY)
                    if let dy=AXYomiMatching.displacement(matches) {_ = try AXYomiGeometry.applying(dy,body:body,to:snapshot)}
                    let elapsed=Double(DispatchTime.now().uptimeNanoseconds-start)/1e6
                    if iteration>=5 {oldTimes.append(elapsed);oldCPU.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)-cpu)/1e6)}
                }
                func new() {
                    let start=DispatchTime.now().uptimeNanoseconds,cpu=clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    last=aligner.finish(prepared,snapshot:snapshot,selection:region,localReuse:localReuse)
                    let elapsed=Double(DispatchTime.now().uptimeNanoseconds-start)/1e6
                    if iteration>=5 {newTimes.append(elapsed);newCPU.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)-cpu)/1e6)}
                }
                if iteration%2==0 {try old();new()} else {new();try old()}
            }
            func stats(_ values:[Double])->[String:Double] {let s=values.sorted();return ["median":(s[(s.count-1)/2]+s[s.count/2])/2,"p95":s[Int(ceil(Double(s.count)*0.95))-1]]}
            var row:[String:Any]=["task":task,"capture":events.first?.capture ?? "","paragraphs":snapshot.paragraphUnits.count,"matches":last?.matches.count ?? 0,
                "oldMs":stats(oldTimes),"newMs":stats(newTimes),"oldCPUMs":stats(oldCPU),"newCPUMs":stats(newCPU),"reason":last?.reason ?? ""]
            if let translations=assets["ax-translations.json"],let imageName=capture?.fields["image"],
               let bitmap=NSBitmapImageRep(data:try data(imageName)),let image=bitmap.cgImage {
                let entries=try JSONDecoder().decode([AXParagraphTranslation].self,from:data(translations))
                let matches=AXYomiMatching.matches(sources:sources,lines:prepared.lines,originY:region.minY)
                let old=try AXYomiMatching.displacement(matches).map {try AXYomiGeometry.applying($0,body:body,to:snapshot)} ?? snapshot
                func art(_ s:AXExtractionSnapshot)->AXRenderArtwork {AXLineRendering.build(.init(frame:.init(snapshot:s,image:image,frameID:1,receivedAt:0),entries:entries))}
                let oldArt=art(old),newArt=art(last?.snapshot ?? snapshot)
                row["oldRenderStatuses"]=Dictionary(grouping:oldArt.diagnostics,by:{$0.status}).mapValues(\.count)
                row["newRenderStatuses"]=Dictionary(grouping:newArt.diagnostics,by:{$0.status}).mapValues(\.count)
                // A modest sample of actual composites is enough for visual review.
                if results.count<12 {
                    for (name,artwork) in [("old",oldArt),("new",newArt)] {
                        let context=CGContext(data:nil,width:image.width,height:image.height,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
                        let bounds=CGRect(x:0,y:0,width:image.width,height:image.height)
                        context.draw(image,in:bounds)
                        if let background=artwork.background {context.draw(background,in:bounds)}
                        if let text=artwork.text {context.draw(text,in:bounds)}
                        try NSBitmapImageRep(cgImage:context.makeImage()!).representation(using:.png,properties:[:])!.write(to:output.appendingPathComponent("\(row["capture"]!)-\(name).png"))
                    }
                }
            }
            results.append(row)
        }
        XCTAssertFalse(results.isEmpty,"Trace must contain completed Yomi frames and saved recognition")
        try JSONSerialization.data(withJSONObject:results,options:[.prettyPrinted,.sortedKeys]).write(to:output.appendingPathComponent("benchmark.json"))
        print("Yomi replay frames=\(results.count), output=\(output.path)")
    }
}
