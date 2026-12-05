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
    func testDirtyContainerIsReadFreshButOtherNativeObjectsCanBeReused() throws {
        let reads=AXPartialReads(previous:store())
        try reads.prepare(dirty:[box]) { _ in XCTFail("Dirty roots must not be validated for reuse"); return true }
        var loads=0
        let result=reads.read(a,name:"AXValue",argument:nil) { loads+=1; return (.success,"変更" as CFString) }
        XCTAssertEqual(loads,1); XCTAssertEqual(result.1 as? String,"変更"); XCTAssertEqual(reads.hits,0)
    }
    func testReuseRequiresLiveBoundaryValidationAndIsRecordedInNextStore() throws {
        let reads=AXPartialReads(previous:store())
        try reads.prepare(dirty:[CGRect(x:500,y:500,width:10,height:10)]) { _ in true }
        let result=reads.read(a,name:"AXValue",argument:nil) { XCTFail("Unchanged reads must not call AX"); return (.failure,nil) }
        XCTAssertEqual(result.1 as? String,"原文"); XCTAssertEqual(reads.hits,1)
        XCTAssertEqual(reads.output.value(a,"AXValue") as? String,"原文")
        let other=reads.read(b,name:"AXValue",argument:nil) { (.success,"追加" as CFString) }
        XCTAssertEqual(other.1 as? String,"追加") // Cache miss on an otherwise reusable object.
    }
    func testInvalidOrMovedBoundaryIsRetriedFresh() throws {
        let reads=AXPartialReads(previous:store())
        try reads.prepare(dirty:[]) { _ in false }
        _=reads.read(a,name:"AXValue",argument:nil) { (.invalidUIElement,nil) }
        XCTAssertEqual(reads.hits,0); XCTAssertTrue(reads.requiresFullRetry)
    }
    func testVisibilityIsAlwaysFreshAndFailedValuesAreNotCached() throws {
        let store=store()
        store.reads[.init(element:.init(value:a),name:"AXUIElementsForSearchPredicate",argument:nil)]=[a] as CFArray
        let reads=AXPartialReads(previous:store)
        try reads.prepare(dirty:[]) { _ in true }
        var loaded=false
        _=reads.read(a,name:"AXUIElementsForSearchPredicate",argument:nil) { loaded=true; return (.success,[] as CFArray) }
        XCTAssertTrue(loaded)
        _=reads.read(b,name:"AXValue",argument:nil) { (.noValue,nil) }
        XCTAssertNil(reads.output.value(b,"AXValue"))
    }
    func testNativeArgumentAndElementIdentityArePartOfTheKey() throws {
        let reads=AXPartialReads(previous:store())
        try reads.prepare(dirty:[]) { _ in true }
        let result=reads.read(a,name:"AXValue",argument:"other" as CFString) { (.success,"別" as CFString) }
        XCTAssertEqual(result.1 as? String,"別"); XCTAssertEqual(reads.hits,0)
    }
    func testDocumentSwitchDropsAllReusableElements() throws {
        let store=store()
        store.reads[.init(element:.init(value:b),name:"AXURL",argument:nil)]="before" as CFString
        let reads=AXPartialReads(previous:store)
        try reads.prepare(dirty:[]) { _ in true }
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
        try reads.prepare(dirty:[CGRect(x:180,y:22,width:5,height:5)]) { _ in XCTFail(); return true }
        XCTAssertTrue(reads.reusable.isEmpty)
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
