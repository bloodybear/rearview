import XCTest
@testable import Rearview
@testable import NotionAXCore

final class AXYomiTemporalCorrectionTests: XCTestCase {
    private func observation(_ time:UInt64,_ provenance:String="native",_ request:String="capture") -> [String:Any] {
        ["request":request,"startedNanoseconds":time-2,"endedNanoseconds":time+2,"provenance":provenance]
    }
    private func snapshot() throws -> AXExtractionSnapshot {
        func row(_ id:Int,_ parent:Int?,_ classes:[String],_ y:Double,_ h:Double) -> [String:Any] {
            var r:[String:Any]=["id":id,"role":"AXGroup","value":"","title":"","domClasses":classes,
                "frame":["x":0.0,"y":y,"width":800.0,"height":h],"frameObservation":observation(100)]
            if let parent {r["parent"]=parent};return r
        }
        let rows=[row(0,nil,[],0,1200),row(1,0,["notion-scroller","vertical"],0,1200),
                  row(2,1,["notion-selectable"],100,60),row(3,2,[],100,60),
                  row(4,1,["notion-selectable"],400,60),row(5,4,[],400,60),
                  row(6,0,["notion-topbar"],0,20)]
        func paragraph(_ node:Int,_ member:Int,_ y:Double,_ lines:[(String,Double,UInt64)]) -> [String:Any] {
            var offset=0
            return ["node":node,"text":lines.map{$0.0}.joined(),"box":["x":10.0,"y":y,"width":700.0,"height":60.0],
                    "boxObservation":observation(100),"members":[member],"isCodeBlock":false,"protectNonSourceText":false,
                    "lineRangeStatus":"complete_unverified","lineSourceText":lines.map{$0.0}.joined(),
                    "occlusionBoxes":[["x":0.0,"y":900.0,"width":800.0,"height":20.0]],
                    "lineRanges":lines.enumerated().map { index,line -> [String:Any] in
                        defer {offset+=line.0.utf16.count}
                        return ["text":line.0,"rangeStart":offset,"rangeLength":line.0.utf16.count,"line":index,
                                "box":["x":10.0,"y":line.1,"width":600.0,"height":20.0],"boxObservation":observation(line.2)]
                    }]
        }
        return try AXExtractionSnapshot(nodes:rows,selected:[],paragraphs:[
            paragraph(2,3,100,[("最初の日本語の文章です",105,200)]),
            paragraph(4,5,400,[("別の日本語の文章です",625,300),("続きの日本語の文章です",649,310)])
        ],metadata:["status":"complete","selectionRegion":["x":0,"y":0,"width":800,"height":1200],
                    "documentSurfaces":[["node":0,"url":"page","bodyNodes":[2,4],"dialogBoxes":[]]]])
    }
    func testDifferentTimesCorrectParagraphAndLinesIndependently() throws {
        let source=try snapshot(),body=try XCTUnwrap(AXYomiBody(snapshot:source))
        let plan=AXYomiTemporalCorrection(snapshot:source,body:body,matches:[
            .init(detection:0,node:2,line:0,dy:0),.init(detection:1,node:4,line:0,dy:-220)])
        var records:[AXYomiTemporalCorrection.Record]=[]
        let result=try AXYomiGeometry.applying(0,body:body,to:source,plan:plan,record:{records.append($0)})
        XCTAssertEqual(result.paragraphUnits[1].box.y,400)
        XCTAssertEqual(result.paragraphUnits[1].lineRanges.map{$0.box.y},[405,429])
        XCTAssertEqual(result.paragraphUnits[1].occlusionBoxes?.first?.y,900)
        XCTAssertEqual(result.observations.first{$0.id==6}?.frame?.y,0)
        XCTAssertEqual(source.paragraphUnits[1].lineRanges[0].box.y,625)
        XCTAssertTrue(result.paragraphUnits[1].displayRegions.contains { $0.cgRect.intersects(result.paragraphUnits[1].lineRanges[0].box.cgRect) })
        XCTAssertEqual(records.first{$0.node==4 && $0.geometry=="line:1"}?.decision.method,"nearest_query_time")
    }
    func testNearestTimeWinsInsteadOfScreenPositionAndTiePrefersEarlier() throws {
        let source=try snapshot(),body=try XCTUnwrap(AXYomiBody(snapshot:source))
        let plan=AXYomiTemporalCorrection(snapshot:source,body:body,matches:[.init(detection:0,node:2,line:0,dy:0),.init(detection:1,node:4,line:0,dy:-220)])
        func obs(_ t:UInt64,_ provenance:String="native",_ request:String="capture") -> AXCoordinateObservation? { AXCoordinateObservation.decode(observation(t,provenance,request)) }
        XCTAssertEqual(plan.decision(observation:obs(249)).dy,0)
        XCTAssertEqual(plan.decision(observation:obs(250)).dy,0)
        XCTAssertEqual(plan.decision(observation:obs(251)).dy,-220)
        XCTAssertEqual(plan.decision(observation:obs(20)).dy,0)
        XCTAssertEqual(plan.decision(observation:obs(900)).dy,-220)
        XCTAssertEqual(plan.decision(observation:obs(301,"cached")).method,"retained_reused")
        XCTAssertEqual(plan.decision(observation:obs(301,"scroll_reused")).dy,0)
        XCTAssertEqual(plan.decision(observation:obs(301,"native","other")).method,"retained_no_evidence")
    }
    func testConflictingDirectEvidenceDoesNotDisableOtherLines() throws {
        let source=try snapshot(),body=try XCTUnwrap(AXYomiBody(snapshot:source))
        let plan=AXYomiTemporalCorrection(snapshot:source,body:body,matches:[.init(detection:0,node:2,line:0,dy:0),.init(detection:1,node:2,line:0,dy:20),.init(detection:2,node:4,line:0,dy:-220)])
        XCTAssertNil(plan.direct[.init(node:2,line:0)])
        XCTAssertEqual(plan.direct[.init(node:4,line:0)]?.dy,-220)
        XCTAssertEqual(plan.decision(observation:nil).dy,0)
    }
    func testFinishUsesIndividualEvidenceWithoutGlobalMajority() throws {
        let source=try snapshot()
        // Geometry/selection uses pt; OCR words carry capture-local coordinates.
        func ocr(_ text:String,_ y:Float) throws -> YomiOCRResult.Line {
            let data=try JSONSerialization.data(withJSONObject:["Words":[["Chars":[],"Confidence":1,"Text":text,"Box":["Min":["X":10,"Y":y],"Max":["X":610,"Y":y+20]]]],"Box":["Min":["X":10,"Y":y],"Max":["X":610,"Y":y+20]]])
            return try JSONDecoder().decode(YomiOCRResult.Line.self,from:data)
        }
        let prepared=AXYomiAlignment.Prepared(result:.init(reason:"prepared"),lines:[(0,try ocr("最初の日本語の文章です",105)),(1,try ocr("別の日本語の文章です",405))])
        let result=AXYomiAlignment().finish(prepared,snapshot:source,selection:CGRect(x:0,y:0,width:800,height:1200))
        XCTAssertEqual(result.reason,"matched_individual")
        XCTAssertEqual(result.snapshot?.paragraphUnits[1].lineRanges[0].box.y,405)
        XCTAssertEqual(result.inliers.count,2)
    }
    @MainActor func testIndividualCorrectionRestoresRenderingInsteadOfOnlyChangingDiagnostics() throws {
        let source=try snapshot(),body=try XCTUnwrap(AXYomiBody(snapshot:source))
        let plan=AXYomiTemporalCorrection(snapshot:source,body:body,matches:[.init(detection:0,node:2,line:0,dy:0),.init(detection:1,node:4,line:0,dy:-220)])
        let corrected=try AXYomiGeometry.applying(0,body:body,to:source,plan:plan)
        let context=try XCTUnwrap(CGContext(data:nil,width:800,height:1200,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray:1,alpha:1));context.fill(CGRect(x:0,y:0,width:800,height:1200))
        let image=try XCTUnwrap(context.makeImage())
        let entries=try source.paragraphUnits.map { p in
            try JSONDecoder().decode(AXParagraphTranslation.self,from:JSONSerialization.data(withJSONObject:["node":p.node,"source":p.text,"sourceLanguage":"ja","targetLanguage":"ko","protectNonSourceText":false,"sourceLanguageEligible":true,"status":"translated","translation":"확인된 한국어 번역입니다","provider":"test"]))
        }
        func artwork(_ snapshot:AXExtractionSnapshot)->AXRenderArtwork {
            AXLineRendering.build(.init(frame:.init(snapshot:snapshot,image:image,frameID:1,receivedAt:0),entries:entries))
        }
        XCTAssertTrue(artwork(source).diagnostics.contains {$0.node==4 && $0.backgroundFailureDetail=="no_line_clip_pixels"})
        let output=artwork(corrected)
        XCTAssertEqual(output.diagnostics.filter{$0.status=="rendered"}.count,2)
        XCTAssertFalse(output.clipRects.isEmpty)
    }

    func testMathAndCodeUseTheirOwnCoordinateTimesAndPreserveMasksAndDimensions() throws {
        let initial=try snapshot()
        var document=try JSONSerialization.jsonObject(with:initial.paragraphs) as! [String:Any]
        var units=document["units"] as! [[String:Any]]
        var lines=units[1]["lineRanges"] as! [[String:Any]]
        for index in lines.indices {lines[index]["segment"]=7;lines[index]["segmentRangeStart"]=lines[index]["rangeStart"]}
        units[1]["lineRanges"]=lines
        units[1]["inlineContent"]=[["kind":"math","id":6,"node":40],["kind":"text","id":7,"text":units[1]["text"]!,"sourceNodes":[5],"lineRanges":lines,"lineRangeStatus":"complete_unverified"]]
        units[1]["codeSegments"]=[["id":0,"rangeStart":0,"rangeLength":10,"text":"日本語","translates":true,"status":"complete","style":["foregroundColorStatus":"mixed_or_unavailable"],"pieces":[["sourceNode":5,"rangeStart":0,"rangeLength":3,"text":"日本語","box":["x":10,"y":625,"width":45,"height":20],"boxObservation":observation(305),"status":"complete"]]]]
        document["units"]=units
        let source=try AXExtractionSnapshot(nodes:initial.nodes,selected:initial.selected,paragraphs:JSONSerialization.data(withJSONObject:document),metadata:initial.metadata)
        let body=try XCTUnwrap(AXYomiBody(snapshot:source))
        let plan=AXYomiTemporalCorrection(snapshot:source,body:body,matches:[.init(detection:0,node:2,line:0,dy:0),.init(detection:1,node:4,line:0,dy:-220)])
        let result=try AXYomiGeometry.applying(0,body:body,to:source,plan:plan)
        XCTAssertEqual(result.paragraphUnits[1].inlineContent?[0].kind,"math")
        XCTAssertEqual(result.paragraphUnits[1].inlineContent?[1].lineRanges?.map{$0.box.y},[405,429])
        XCTAssertEqual(result.paragraphUnits[1].codeSegments?[0].pieces[0].box?.y,405)
        XCTAssertEqual(result.paragraphUnits[1].codeSegments?[0].pieces[0].box?.width,45)
        let decoded=try AXExtractionSnapshot(nodes:result.nodes,selected:result.selected,paragraphs:result.paragraphs,metadata:result.metadata)
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        XCTAssertEqual(try encoder.encode(result.paragraphUnits),try encoder.encode(decoded.paragraphUnits))
        XCTAssertEqual(try encoder.encode(result.observations),try encoder.encode(decoded.observations))
        XCTAssertEqual(result.paragraphUnits[1].lineRanges[0].box.height,20)
        XCTAssertEqual(result.paragraphUnits[1].occlusionBoxes?.first?.y,900)
    }

    func testCachedTimelinesShareOnlyTheSameOriginalCaptureAndProjection() throws {
        let initial=try snapshot()
        var object=try JSONSerialization.jsonObject(with:initial.paragraphs) as! [String:Any]
        var units=object["units"] as! [[String:Any]]
        for index in units.indices {
            units[index]["boxObservation"]=observation(100,"scroll_reused","history")
            var lines=units[index]["lineRanges"] as! [[String:Any]]
            for j in lines.indices {lines[j]["boxObservation"]=observation(UInt64(200+index*100+j*10),"scroll_reused","history")}
            units[index]["lineRanges"]=lines
        }
        object["units"]=units
        let source=try AXExtractionSnapshot(nodes:initial.nodes,selected:initial.selected,paragraphs:JSONSerialization.data(withJSONObject:object),metadata:initial.metadata)
        let plan=AXYomiTemporalCorrection(snapshot:source,body:try XCTUnwrap(AXYomiBody(snapshot:source)),matches:[.init(detection:0,node:2,line:0,dy:10),.init(detection:1,node:4,line:0,dy:-200)])
        XCTAssertEqual(plan.decision(observation:AXCoordinateObservation.decode(observation(305,"cached","history"))).dy,-200)
        XCTAssertEqual(plan.decision(observation:AXCoordinateObservation.decode(observation(305,"native","history"))).dy,0)
        var moved=AXCoordinateObservation.decode(observation(305,"scroll_reused","history"))!
        moved.projectedY=15
        XCTAssertEqual(plan.decision(observation:moved).method,"retained_reused")
    }

    func testMatchedLeafStartProvidesAnEarlyQueryAnchorButWrappedInteriorDoesNot() throws {
        let initial=try snapshot()
        var nodes=try JSONSerialization.jsonObject(with:initial.nodes) as! [[String:Any]]
        nodes[3]["value"]=initial.paragraphUnits[0].text
        nodes[5]["value"]=initial.paragraphUnits[1].text
        let source=try AXExtractionSnapshot(nodes:JSONSerialization.data(withJSONObject:nodes),selected:initial.selected,paragraphs:initial.paragraphs,metadata:initial.metadata)
        let body=try XCTUnwrap(AXYomiBody(snapshot:source))
        let plan=AXYomiTemporalCorrection(snapshot:source,body:body,matches:[.init(detection:0,node:4,line:0,dy:-220,startsSourceLine:true)])
        XCTAssertEqual(plan.directNodes[5]?.dy,5)
        XCTAssertEqual(plan.decision(observation:source.paragraphUnits[1].boxObservation).dy,5)
        let result=try AXYomiGeometry.applying(0,body:body,to:source,plan:plan)
        XCTAssertEqual(result.paragraphUnits[1].box.y,405)
        XCTAssertEqual(result.paragraphUnits[1].lineRanges[0].box.y,405)
        let suffix=AXYomiTemporalCorrection(snapshot:source,body:body,matches:[.init(detection:0,node:4,line:0,dy:-220,startsSourceLine:false)])
        XCTAssertNil(suffix.directNodes[5])
        let interior=AXYomiTemporalCorrection(snapshot:source,body:body,matches:[.init(detection:0,node:4,line:1,dy:-220)])
        XCTAssertNil(interior.directNodes[5])
    }

    func testNoMatchesPreservesTheExactOriginalDisplayGeometry() throws {
        let source=try snapshot()
        let result=AXYomiAlignment().finish(.init(result:.init(reason:"prepared")),snapshot:source,selection:CGRect(x:0,y:0,width:800,height:1200))
        XCTAssertEqual(result.reason,"no_individual_evidence")
        XCTAssertNil(result.snapshot)
        XCTAssertTrue(result.corrections.isEmpty)
    }


    func testLocalEditKeepsNativeClipsButMotionStillCorrectsSmallDisplacements() throws {
        let source = try snapshot()
        let aligner = AXYomiAlignment()
        let selection = CGRect(x: 0, y: 0, width: 800, height: 1200)
        let lines = source.paragraphUnits.flatMap(\.lineRanges)
        func run(_ shifts: [Int], local: Bool) -> AXYomiAlignment.Result {
            let matched = zip(lines, shifts).enumerated().map { index, pair -> (Int, YomiOCRResult.Line) in
                let (line, shift) = pair
                // The ink is 14pt high within a 20pt AX line.
                let y = Int(line.box.y) + 3 + shift
                let box = YomiOCRResult.Box(Min: .init(X: 10, Y: y), Max: .init(X: 610, Y: y + 14))
                return (index, .init(Box: box, Words: [.init(Text: line.text, Box: box, Chars: [], Confidence: 1)]))
            }
            let prepared = AXYomiAlignment.Prepared(result: .init(reason: "prepared"), lines: matched)
            return aligner.finish(prepared, snapshot: source, selection: selection, localReuse: local)
        }
        let stationary = run([0, 1, -1], local: true)
        XCTAssertEqual(stationary.reason, "stationary_native")
        XCTAssertNil(stationary.snapshot)
        XCTAssertTrue(stationary.corrections.isEmpty)
        XCTAssertEqual(stationary.inliers.count, 3)
        XCTAssertEqual(stationary.fields["alignment"], "ink_center")
        XCTAssertEqual(run([0, 1, -1], local: false).snapshot?.paragraphUnits[1].lineRanges.map { $0.box.y }, [626, 648])
        XCTAssertEqual(run([0, 1], local: true).reason, "matched_individual")
        XCTAssertEqual(run([0, -220, -220], local: true).snapshot?.paragraphUnits[1].lineRanges.map { $0.box.y }, [405, 429])
    }

    func testLocalEditCannotHideMismatchInEarlyLeafRead() throws {
        let initial = try snapshot()
        var nodes = try XCTUnwrap(JSONSerialization.jsonObject(with: initial.nodes) as? [[String: Any]])
        nodes[5]["value"] = initial.paragraphUnits[1].text
        let source = try AXExtractionSnapshot(nodes: JSONSerialization.data(withJSONObject: nodes),
            selected: initial.selected, paragraphs: initial.paragraphs, metadata: initial.metadata)
        let matches: [AXYomiMatching.Match] = [
            .init(detection: 0, node: 2, line: 0, dy: 0),
            .init(detection: 1, node: 4, line: 0, dy: 0, startsSourceLine: true),
            .init(detection: 2, node: 4, line: 1, dy: 0)
        ]
        let plan = AXYomiTemporalCorrection(snapshot: source, body: try XCTUnwrap(AXYomiBody(snapshot: source)), matches: matches)
        XCTAssertEqual(plan.directNodes[5]?.dy, 225)
        XCTAssertFalse(plan.agreesWithNativeGeometry(matches: matches))
    }
}
