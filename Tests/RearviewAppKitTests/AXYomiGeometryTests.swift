import XCTest
@testable import Rearview
@testable import NotionAXCore

final class AXYomiGeometryTests: XCTestCase {
    private func snapshot(emptyPortal: Bool = false) throws -> AXExtractionSnapshot {
        func row(_ id:Int,_ parent:Int?,_ classes:[String],_ y:Double,_ height:Double) -> [String:Any] {
            var r:[String:Any] = ["id":id,"role":"AXGroup","value":"","title":"","domClasses":classes,
                "frame":["x":0.0,"y":y,"width":200.0,"height":height]]
            if let parent {r["parent"]=parent};return r
        }
        var rows=[row(0,nil,[],0,200),row(1,0,["notion-scroller","vertical"],20,160),
                  row(2,1,["notion-selectable"],40,30),row(3,2,[],40,20),row(4,0,["notion-topbar"],0,20)]
        if emptyPortal { rows.append(row(5,0,["sticky-portal-target"],180,0)) }
        let box:[String:Double] = ["x":10,"y":40,"width":100,"height":30]
        let paragraph:[String:Any] = ["node":2,"text":"原文","box":box,"members":[3],
            "lineRanges":[["text":"原文","rangeStart":0,"rangeLength":2,"box":["x":10,"y":40,"width":60,"height":20]]],
            "isCodeBlock":false,"protectNonSourceText":false,"occlusionBoxes":[["x":0,"y":80,"width":200,"height":20]]]
        return try AXExtractionSnapshot(nodes:rows,selected:[],paragraphs:[paragraph],metadata:["status":"complete",
            "documentSurfaces":[["node":0,"url":"page","bodyNodes":[2],"dialogBoxes":[]]]])
    }
    func testCollapsedStickyPortalDoesNotDisableBody() throws {
        XCTAssertNotNil(AXYomiBody(snapshot:try snapshot(emptyPortal:true)))
    }
    func testMovesContentAndPreservesRawDataAndStationaryMasks() throws {
        let source=try snapshot(), original=source.nodes
        let body=try XCTUnwrap(AXYomiBody(snapshot:source))
        let adjusted=try AXYomiGeometry.applying(50,body:body,to:source)
        XCTAssertEqual(source.nodes,original)
        XCTAssertEqual(source.paragraphUnits[0].lineRanges[0].box.y,40)
        XCTAssertEqual(adjusted.paragraphUnits[0].lineRanges[0].box.y,90)
        XCTAssertEqual(adjusted.paragraphUnits[0].occlusionBoxes?.first?.y,80)
        XCTAssertEqual(adjusted.observations.first {$0.id==3}?.frame?.y,90)
        XCTAssertEqual(adjusted.observations.first {$0.id==4}?.frame?.y,0)
    }
    func testReclipsMovedContentToFixedViewport() throws {
        let source=try snapshot(),body=try XCTUnwrap(AXYomiBody(snapshot:source))
        let adjusted=try AXYomiGeometry.applying(130,body:body,to:source)
        let region=try XCTUnwrap(adjusted.paragraphUnits[0].visibleBoxes?.first)
        XCTAssertEqual(region.y,170);XCTAssertEqual(region.height,10)
        XCTAssertEqual(adjusted.paragraphUnits[0].lineRanges[0].box.height,20)
    }
    func testAlreadyClippedContainerKeepsViewportEdgeStationary() throws {
        let initial=try snapshot()
        var object=try JSONSerialization.jsonObject(with:initial.paragraphs) as! [String:Any]
        var units=object["units"] as! [[String:Any]]
        units[0]["box"]=["x":10.0,"y":20.0,"width":100.0,"height":30.0]
        units[0]["lineRanges"]=[["text":"原文","rangeStart":0,"rangeLength":2,"box":["x":10,"y":-100,"width":60,"height":20]]]
        object["units"]=units
        let source=try AXExtractionSnapshot(nodes:initial.nodes,selected:initial.selected,paragraphs:JSONSerialization.data(withJSONObject:object),metadata:initial.metadata)
        let body=try XCTUnwrap(AXYomiBody(snapshot:source))
        let adjusted=try AXYomiGeometry.applying(140,body:body,to:source)
        let region=try XCTUnwrap(adjusted.paragraphUnits[0].visibleBoxes?.first)
        XCTAssertEqual(region.y,20)
        XCTAssertEqual(region.height,160)
        XCTAssertEqual(adjusted.paragraphUnits[0].lineRanges[0].box.y,40)
        XCTAssertEqual(source.paragraphUnits[0].box.y,20)
    }
    func testBottomViewportClipDoesNotMoveUpWithContent() throws {
        let initial=try snapshot()
        var object=try JSONSerialization.jsonObject(with:initial.paragraphs) as! [String:Any]
        var units=object["units"] as! [[String:Any]]
        units[0]["box"]=["x":10.0,"y":150.0,"width":100.0,"height":30.0]
        units[0]["lineRanges"]=[["text":"原文","rangeStart":0,"rangeLength":2,"box":["x":10,"y":250,"width":60,"height":20]]]
        object["units"]=units
        let source=try AXExtractionSnapshot(nodes:initial.nodes,selected:initial.selected,paragraphs:JSONSerialization.data(withJSONObject:object),metadata:initial.metadata)
        let adjusted=try AXYomiGeometry.applying(-120,body:XCTUnwrap(AXYomiBody(snapshot:source)),to:source)
        let region=try XCTUnwrap(adjusted.paragraphUnits[0].visibleBoxes?.first)
        XCTAssertEqual(region.y,30);XCTAssertEqual(region.height,150)
    }

}
