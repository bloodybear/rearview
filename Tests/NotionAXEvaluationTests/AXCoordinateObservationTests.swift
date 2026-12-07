import XCTest
import ApplicationServices
@testable import NotionAXCore

final class AXCoordinateObservationTests: XCTestCase {
    func testTrackingAddsNoLoadsAndPreservesNativeTimeThroughCacheAndScrollReuse() {
        let element=AXUIElementCreateApplication(getpid())
        let tracker=AXCoordinateTracking(request:UUID())
        let thread=Thread.current.threadDictionary
        thread[AXCoordinateTracking.key]=tracker
        let cache=AXPartialReads(previous:nil)
        thread[AXPartialReads.threadKey]=cache
        defer {thread.removeObject(forKey:AXCoordinateTracking.key);thread.removeObject(forKey:AXPartialReads.threadKey)}
        var loads=0
        func read(_ cache:AXPartialReads) {
            _ = AXCoordinateTracking.read(element,name:"AXPosition",argument:nil) {
                cache.read(element,name:"AXPosition",argument:nil) {
                    loads+=1
                    var point=CGPoint(x:10,y:20)
                    return (.success,AXValueCreate(.cgPoint,&point))
                }
            }
        }
        read(cache)
        let first=tracker.last
        XCTAssertEqual(loads,1)
        XCTAssertEqual(first?.provenance,"native")
        XCTAssertLessThanOrEqual(first!.startedNanoseconds,first!.midpoint)
        XCTAssertLessThanOrEqual(first!.midpoint,first!.endedNanoseconds)
        for scroll in [false,true] {
            let next=AXPartialReads(previous:cache.output,scroll:scroll ? AXScrollReuse(deltaY:10,body:CGRect(x:0,y:0,width:100,height:100)):nil)
            next.reusable.insert(.init(value:element))
            thread[AXPartialReads.threadKey]=next
            read(next)
            XCTAssertEqual(loads,1)
            XCTAssertEqual(tracker.last?.startedNanoseconds,first?.startedNanoseconds)
            XCTAssertEqual(tracker.last?.request,first?.request)
            // No offset was selected for this synthetic cache entry.
            XCTAssertEqual(tracker.last?.provenance,"cached")
            XCTAssertEqual(tracker.last?.projectedY,0)
        }
    }
    func testUnknownAndMalformedObservationsStayUnknown() {
        XCTAssertNil(AXCoordinateObservation.decode(nil))
        XCTAssertNil(AXCoordinateObservation.decode(["request":"a","startedNanoseconds":3,"endedNanoseconds":1,"provenance":"native"]))
        let native=AXCoordinateObservation(request:"a",startedNanoseconds:4,endedNanoseconds:8,provenance:"native")
        XCTAssertEqual(AXCoordinateObservation.decode(native.json),native)
        XCTAssertEqual(native.midpoint,6)
        let line=AXLine(text:"a",rangeStart:0,rangeLength:1,box:AXBox(x:0,y:0,width:10,height:20),boxObservation:native)
        XCTAssertEqual(line.boxObservation,native)
    }
    func testScrollProjectionAccumulatesWithoutRefreshingObservationTime() throws {
        let element=AXUIElementCreateApplication(getpid()),object=AXPartialReadStore.Object(value:AXUIElementCreateApplication(getpid()))
        let key=AXPartialReadStore.Key(element:object,name:"AXPosition",argument:nil)
        var point=CGPoint(x:10,y:30)
        var store=AXPartialReadStore()
        store.reads[key]=AXValueCreate(.cgPoint,&point)
        store.coordinateObservations[key]=AXCoordinateObservation(request:"old",startedNanoseconds:10,endedNanoseconds:20,provenance:"native")
        let thread=Thread.current.threadDictionary,tracker=AXCoordinateTracking(request:UUID())
        thread[AXCoordinateTracking.key]=tracker
        defer {thread.removeObject(forKey:AXCoordinateTracking.key);thread.removeObject(forKey:AXPartialReads.threadKey)}
        for round in 1...2 {
            let frame=CGRect(x:10,y:30+(round-1)*10,width:30,height:15)
            store.boundaries=[.init(element:element,role:"AXTextArea",frame:frame,children:[],footprint:frame,elements:[object],movesWithBody:true)]
            let cache=AXPartialReads(previous:store,scroll:AXScrollReuse(deltaY:10,body:CGRect(x:0,y:0,width:100,height:100)))
            try cache.prepare(dirty:[CGRect(x:0,y:0,width:100,height:10)])
            thread[AXPartialReads.threadKey]=cache
            let result=AXCoordinateTracking.read(element,name:"AXPosition",argument:nil) {
                cache.read(element,name:"AXPosition",argument:nil) {XCTFail("must reuse without a native query");return (.failure,nil)}
            }
            XCTAssertEqual(result.0,.success)
            XCTAssertEqual(tracker.last?.projectedY,Double(round*10))
            XCTAssertEqual(tracker.last?.startedNanoseconds,10)
            XCTAssertEqual(tracker.last?.request,"old")
            store=cache.output
        }
    }

}
