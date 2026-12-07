import XCTest
import ApplicationServices
@testable import NotionAXCore

final class AXPartialCollectionTests: XCTestCase {
    private let a=AXUIElementCreateApplication(111)
    private let b=AXUIElementCreateApplication(222)
    private let box=CGRect(x:10,y:20,width:100,height:30)
    private func store() -> AXPartialReadStore {
        let store=AXPartialReadStore()
        store.reads[.init(element:.init(value:a),name:"AXValue",argument:nil)]="原文" as CFString
        store.boundaries=[.init(element:a,role:"AXTextArea",frame:box,children:[b],footprint:box,
            elements:[.init(value:a),.init(value:b)])]
        return store
    }
    func testTraceReportsCacheReuseAndNativeMissWithoutExtraQueries() throws {
        let reads=AXPartialReads(previous:store(),tracing:true)
        try reads.prepare(dirty:[])
        _=reads.read(a,name:"AXValue",argument:nil) { XCTFail("Must reuse");return (.failure,nil) }
        _=reads.read(b,name:"AXValue",argument:nil) { (.success,"new" as CFString) }
        let trace=reads.diagnostics["traceContainers"] as? [[String:Any]]
        XCTAssertEqual(trace?.first?["kind"] as? String,"reused")
        XCTAssertEqual(trace?.first?["hits"] as? Int,1)
        XCTAssertEqual(trace?.first?["nativeReads"] as? Int,1)
        XCTAssertEqual(reads.nativeReads,1)
        XCTAssertNil(AXPartialReads(previous:store()).diagnostics["traceContainers"])
    }
    func testTraceReportsInvalidatedBox() throws {
        let reads=AXPartialReads(previous:store(),tracing:true)
        try reads.prepare(dirty:[box])
        let trace=reads.diagnostics["traceContainers"] as? [[String:Any]]
        XCTAssertEqual(trace?.first?["kind"] as? String,"invalidated")
        XCTAssertEqual(trace?.first?["rect"] as? [CGFloat],[box.minX,box.minY,box.width,box.height])
    }
    func testUnchangedContainerReusesWithoutBoundaryQueries() throws {
        let reads = AXPartialReads(previous: store())
        try reads.prepare(dirty: [CGRect(x:500,y:500,width:10,height:10)])
        let result = reads.read(a,name:"AXValue",argument:nil) {
            XCTFail("Unchanged containers must not perform native validation or reads")
            return (.failure,nil)
        }
        XCTAssertEqual(result.1 as? String,"原文")
        XCTAssertEqual(reads.checkedContainers,1)
        XCTAssertEqual(reads.nativeReads,0)
    }
    func testDirtyContainerIsReadFreshButOtherNativeObjectsCanBeReused() throws {
        let reads=AXPartialReads(previous:store())
        try reads.prepare(dirty:[box])
        var loads=0
        let result=reads.read(a,name:"AXValue",argument:nil) { loads+=1; return (.success,"変更" as CFString) }
        XCTAssertEqual(loads,1); XCTAssertEqual(result.1 as? String,"変更"); XCTAssertEqual(reads.hits,0)
    }
    func testReuseIsRecordedInNextStore() throws {
        let reads=AXPartialReads(previous:store())
        try reads.prepare(dirty:[CGRect(x:500,y:500,width:10,height:10)])
        let result=reads.read(a,name:"AXValue",argument:nil) { XCTFail("Unchanged reads must not call AX"); return (.failure,nil) }
        XCTAssertEqual(result.1 as? String,"原文"); XCTAssertEqual(reads.hits,1)
        XCTAssertEqual(reads.output.value(a,"AXValue") as? String,"原文")
        let other=reads.read(b,name:"AXValue",argument:nil) { (.success,"追加" as CFString) }
        XCTAssertEqual(other.1 as? String,"追加") // Cache miss on an otherwise reusable object.
    }
    func testCacheMissInvalidObjectRequiresFullRetry() throws {
        let reads=AXPartialReads(previous:store())
        try reads.prepare(dirty:[])
        _=reads.read(b,name:"AXValue",argument:nil) { (.invalidUIElement,nil) }
        XCTAssertEqual(reads.hits,0); XCTAssertTrue(reads.requiresFullRetry)
    }
    func testVisibilityIsAlwaysFreshAndFailedValuesAreNotCached() throws {
        let store=store()
        store.reads[.init(element:.init(value:a),name:"AXUIElementsForSearchPredicate",argument:nil)]=[a] as CFArray
        let reads=AXPartialReads(previous:store)
        try reads.prepare(dirty:[])
        var loaded=false
        _=reads.read(a,name:"AXUIElementsForSearchPredicate",argument:nil) { loaded=true; return (.success,[] as CFArray) }
        XCTAssertTrue(loaded)
        _=reads.read(b,name:"AXValue",argument:nil) { (.noValue,nil) }
        XCTAssertNil(reads.output.value(b,"AXValue"))
    }
    func testNativeArgumentAndElementIdentityArePartOfTheKey() throws {
        let reads=AXPartialReads(previous:store())
        try reads.prepare(dirty:[])
        let result=reads.read(a,name:"AXValue",argument:"other" as CFString) { (.success,"別" as CFString) }
        XCTAssertEqual(result.1 as? String,"別"); XCTAssertEqual(reads.hits,0)
    }
    func testDocumentSwitchDropsAllReusableElements() throws {
        let store=store()
        store.reads[.init(element:.init(value:b),name:"AXURL",argument:nil)]="before" as CFString
        let reads=AXPartialReads(previous:store)
        try reads.prepare(dirty:[])
        // Document roots themselves are never cached boundaries.
        reads.reusable.remove(.init(value:b))
        _=reads.read(b,name:"AXURL",argument:nil) { (.success,"after" as CFString) }
        XCTAssertTrue(reads.reusable.isEmpty)
    }
    func testNewTreeIDsAndExtendedLineFootprintsAreDerivedFromCurrentRows() throws {
        let store=store()
        store.reads[.init(element:.init(value:a),name:"AXChildren",argument:nil)]=[b] as CFArray
        let rows:[[String:Any]]=[
            ["id":0,"role":"AXGroup","domClasses":["notion-text-block"],"frame":rect(box)],
            ["id":1,"parent":0,"role":"AXStaticText","frame":rect(box)]]
        let extended=CGRect(x:10,y:20,width:200,height:30)
        store.finish(rows:rows,elements:[a,b],paragraphs:[["node":0,"members":[1],"box":rect(box),"lineRanges":[["box":rect(extended)]]]])
        XCTAssertEqual(store.boundaries.count,1)
        XCTAssertEqual(store.boundaries[0].footprint,extended)
        XCTAssertEqual(store.boundaries[0].elements.count,2)
        let reads=AXPartialReads(previous:store)
        try reads.prepare(dirty:[CGRect(x:180,y:22,width:5,height:5)])
        XCTAssertTrue(reads.reusable.isEmpty)
    }
    func testScrollMovesPositionsAndBoundsButNotTextSizeOrRanges() throws {
        let store=store()
        store.boundaries[0].movesWithBody=true
        func value<T>(_ type:AXValueType,_ raw:T) -> AXValue { var v=raw;return AXValueCreate(type,&v)! }
        let object=AXPartialReadStore.Object(value:a)
        let entries:[(String,CFTypeRef)] = [("AXPosition",value(.cgPoint,box.origin)),
            ("AXBoundsForTextMarkerRange",value(.cgRect,box)),("AXSize",value(.cgSize,box.size)),
            ("AXValue", "原文" as CFString)]
        for (name,v) in entries { store.reads[.init(element:object,name:name,argument:nil)]=v }
        let body=CGRect(x:0,y:0,width:400,height:400)
        let reads=AXPartialReads(previous:store,scroll:.init(deltaY:50,body:body))
        try reads.prepare(dirty:[CGRect(x:0,y:0,width:400,height:10)])
        func cached(_ name:String) -> CFTypeRef {
            reads.read(a,name:name,argument:nil) { XCTFail("Unexpected native read");return (.failure,nil) }.1!
        }
        var point=CGPoint.zero, rect=CGRect.zero, size=CGSize.zero
        XCTAssertTrue(AXValueGetValue(cached("AXPosition") as! AXValue,.cgPoint,&point))
        XCTAssertTrue(AXValueGetValue(cached("AXBoundsForTextMarkerRange") as! AXValue,.cgRect,&rect))
        XCTAssertTrue(AXValueGetValue(cached("AXSize") as! AXValue,.cgSize,&size))
        XCTAssertEqual(point,box.origin.applying(.init(translationX:0,y:50)))
        XCTAssertEqual(rect,box.offsetBy(dx:0,dy:50));XCTAssertEqual(size,box.size)
        XCTAssertEqual(cached("AXValue") as? String,"原文")
        XCTAssertEqual(reads.movedContainers,1)
        // Promotion stores already-moved values, so a following movement applies once.
        reads.output.boundaries=[.init(element:a,role:"AXTextArea",frame:rect,children:[b],footprint:rect,
            elements:store.boundaries[0].elements,movesWithBody:true)]
        let next=AXPartialReads(previous:reads.output,scroll:.init(deltaY:-10,body:body))
        try next.prepare(dirty:[])
        let second=next.read(a,name:"AXPosition",argument:nil) { XCTFail();return (.failure,nil) }.1!
        AXValueGetValue(second as! AXValue,.cgPoint,&point)
        XCTAssertEqual(point.y,box.minY+40)
    }
    func testScrollRefreshesDirtyBoundaryFixedIslandAndUnknownCoordinates() throws {
        for kind in ["dirty","edge","touching","fixed","unknown"] {
            let store=store();store.boundaries[0].movesWithBody = kind != "fixed"
            if kind == "touching" { store.boundaries[0].footprint=CGRect(x:10,y:370,width:100,height:30) }
            var unknown=box
            if kind == "unknown" {
                store.reads[.init(element:.init(value:a),name:"futureCoordinate",argument:nil)]=AXValueCreate(.cgRect,&unknown)!
            }
            let reads=AXPartialReads(previous:store,scroll:.init(deltaY:kind == "edge" ? -30 : (kind == "touching" ? -10 : 10),body:CGRect(x:0,y:0,width:400,height:400)))
            try reads.prepare(dirty:kind == "dirty" ? [box.offsetBy(dx:0,dy:10)] : [])
            XCTAssertTrue(reads.reusable.isEmpty,kind)
        }
        let store=store()
        let reads=AXPartialReads(previous:store,scroll:.init(deltaY:20,body:CGRect(x:200,y:0,width:200,height:400)))
        try reads.prepare(dirty:[])
        XCTAssertFalse(reads.reusable.isEmpty,"Fixed content outside moving area is unchanged")
        XCTAssertEqual(reads.movedContainers,0)
    }
    func testScrollMovesCoordinateValuesInsideMultipleAttributeResponse() throws {
        let store=store();store.boundaries[0].movesWithBody=true
        var point=box.origin
        let names=["AXRole","AXPosition"] as CFArray
        store.reads[.init(element:.init(value:a),name:"multiple:0",argument:.init(value:names))]=["AXTextArea",AXValueCreate(.cgPoint,&point)!] as CFArray
        let reads=AXPartialReads(previous:store,scroll:.init(deltaY:10,body:CGRect(x:0,y:0,width:400,height:400)))
        try reads.prepare(dirty:[])
        let result=reads.read(a,name:"multiple:0",argument:names) { XCTFail();return (.failure,nil) }.1 as! [Any]
        XCTAssertEqual(result[0] as? String,"AXTextArea")
        AXValueGetValue(result[1] as! AXValue,.cgPoint,&point)
        XCTAssertEqual(point.y,box.minY+10)
    }
    func testClampedDescendantsAreNeverMovedFromCachedPositions() {
        let store=store()
        store.reads[.init(element:.init(value:a),name:"AXChildren",argument:nil)]=[b] as CFArray
        let rows:[[String:Any]]=[
            ["id":0,"role":"AXGroup","domClasses":["notion-selectable","notion-text-block"],"frame":rect(box)],
            ["id":1,"parent":0,"role":"AXGroup","frame":rect(CGRect(x:10,y:400,width:100,height:0))]]
        store.finish(rows:rows,elements:[a,b],paragraphs:[])
        XCTAssertTrue(store.boundaries[0].movesWithBody)
        XCTAssertTrue(store.boundaries[0].elements.contains(.init(value:a)))
        XCTAssertFalse(store.boundaries[0].elements.contains(.init(value:b)))
    }
    func testFixedSurfacesAndStickyHeadersAreNotMovedEvenInsidePixelBody() {
        for excluded in [nil,"notion-sidebar","notion-topbar","notion-peek-renderer","notion-overlay-container","sticky-portal-target","notion-table-view-header-row"] as [String?] {
            let store=store()
            store.reads[.init(element:.init(value:b),name:"AXChildren",argument:nil)]=[] as CFArray
            let classes=["notion-selectable"] + (excluded.map { [$0] } ?? [])
            let rows:[[String:Any]]=[
                ["id":0,"role":"AXGroup","domClasses":classes,"frame":rect(box)],
                ["id":1,"parent":0,"role":"AXGroup","domClasses":["notion-text-block"],"frame":rect(box)]]
            store.finish(rows:rows,elements:[a,b],paragraphs:[])
            XCTAssertEqual(store.boundaries.count,1)
            XCTAssertEqual(store.boundaries[0].movesWithBody,excluded == nil,excluded ?? "body")
        }
    }
    func testWholeDocumentTextAreaIsNeverAReusableBoundary() {
        let store=store()
        let rows:[[String:Any]]=[
            ["id":0,"role":"AXTextArea","frame":rect(box)],
            ["id":1,"parent":0,"role":"AXTextArea","frame":rect(box)]]
        store.finish(rows:rows,elements:[a,b],paragraphs:[["node":0]])
        XCTAssertTrue(store.boundaries.isEmpty)
    }
}
