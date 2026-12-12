import XCTest
import ApplicationServices
@testable import NotionAXCore

final class AXPartialCollectionTests: XCTestCase {
    private let a=AXUIElementCreateApplication(111)
    private let b=AXUIElementCreateApplication(222)
    private let box=CGRect(x:10,y:20,width:100,height:30)
    func testSameCollectionDuplicateMetricsDoNotCacheOrRetainValues() {
        let reads = AXPartialReads(previous:nil)
        var loads = 0
        for _ in 0..<3 {
            _ = reads.read(a,name:"AXRole",argument:nil) { loads += 1; return (.success,"AXGroup" as CFString) }
            _ = reads.read(a,name:"AXPosition",argument:nil) { loads += 1; return (.success,"uncached" as CFString) }
        }
        XCTAssertEqual(loads,6)
        XCTAssertEqual(reads.diagnostics["sameCollectionDuplicateReads"] as? [String:Int], ["AXRole":2])
        XCTAssertEqual(reads.hits,0)
    }

    func testStyleRangeLookupRequiresCurrentReadOfSameElementAndArgument() throws {
        let key = "AXTextMarkerRangeForUIElement"
        let initial = AXPartialReads(previous:nil)
        _ = initial.read(a, name:key, argument:a) { (.success, "old" as CFString) }
        let current = AXPartialReads(previous:initial.output)
        try current.prepare(dirty:[])
        XCTAssertNil(current.output.value(a, key, argument:a))
        _ = current.read(a, name:key, argument:a) { (.cannotComplete, nil) }
        XCTAssertNil(current.output.value(a, key, argument:a))
        _ = current.read(a, name:key, argument:a) { (.success, "new" as CFString) }
        XCTAssertEqual(current.output.value(a, key, argument:a) as? String, "new")
        XCTAssertNil(current.output.value(a, key))
        XCTAssertNil(current.output.value(a, key, argument:b))
        XCTAssertNil(current.output.value(b, key, argument:a))
        XCTAssertEqual(current.nativeReads, 2)
        XCTAssertEqual(current.hits, 0)
    }

    private func store() -> AXPartialReadStore {
        let store=AXPartialReadStore()
        store.reads[.init(element:.init(value:a),name:"AXValue",argument:nil)]="原文" as CFString
        store.boundaries=[.init(element:a,role:"AXTextArea",frame:box,children:[b],footprint:box,
            elements:[.init(value:a),.init(value:b)])]
        return store
    }
    func testFallbackEvidenceSeparatesQueryFailureFromIncompleteSnapshotWithoutExtraLoads() throws {
        let reads=AXPartialReads(previous:store(),tracing:true)
        try reads.prepare(dirty:[])
        var loads=0
        _=reads.read(b,name:"AXTitle",argument:nil) { loads += 1; return (.cannotComplete,nil) }
        let evidence=reads.fallbackEvidence(status:.complete,elapsedSeconds:0.01)
        XCTAssertEqual(loads,1)
        XCTAssertEqual(evidence["triggers"] as? [String],[])
        XCTAssertEqual(evidence["retryTriggerCount"] as? Int,0)
        let sample=(evidence["nativeFailureSamples"] as? [[String:Any]])?.first
        XCTAssertEqual(sample?["attribute"] as? String,"AXTitle")
        XCTAssertEqual(sample?["errorCode"] as? Int32,AXError.cannotComplete.rawValue)
        XCTAssertEqual(sample?["context"] as? String,"reuse_candidate")
        XCTAssertEqual(sample?["hadCachedValue"] as? Bool,false)
        XCTAssertNil((evidence["collection"] as? [String:Any])?["traceNodes"])
        XCTAssertNil((evidence["collection"] as? [String:Any])?["traceContainers"])
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject:evidence))
    }

    func testIncompleteSnapshotRetainsStopReasonsWithoutTriggeringRetry() throws {
        var reads=AXPartialReads(previous:store())
        _=reads.read(b,name:"AXChildren",argument:nil) { (.invalidUIElement,nil) }
        let metadata=try JSONSerialization.data(withJSONObject:["collectionStopReasons":["query_limit":1],
            "rangeLimitReached":true,"secretText":"must not be copied"])
        let evidence=reads.fallbackEvidence(status:.partial,metadata:metadata,elapsedSeconds:0.02)
        reads=AXPartialReads(previous:nil)
        XCTAssertEqual(evidence["triggers"] as? [String],[])
        XCTAssertEqual(evidence["collectionStopReasons"] as? [String:Int],["query_limit":1])
        XCTAssertNil(evidence["secretText"])
        XCTAssertEqual((evidence["collection"] as? [String:Any])?["nativeReads"] as? Int,1)
        XCTAssertEqual(reads.nativeReads,0)
    }

    func testFallbackEvidenceBoundsSamplesAndDistinguishesFreshErrorsAndThrownFailure() throws {
        let reads=AXPartialReads(previous:store())
        var loads=0
        for _ in 0..<40 {
            _=reads.read(b,name:"AXValue",argument:nil) { loads += 1; return (.attributeUnsupported,nil) }
        }
        let evidence=reads.fallbackEvidence(status:nil,elapsedSeconds:0.03,
            error:NSError(domain:"test",code:7,userInfo:[NSLocalizedDescriptionKey:"private text"]))
        XCTAssertEqual(loads,40)
        XCTAssertEqual(evidence["triggers"] as? [String],["collection_error"])
        XCTAssertEqual((evidence["nativeFailureSamples"] as? [[String:Any]])?.count,24)
        XCTAssertEqual(evidence["omittedNativeFailures"] as? Int,16)
        XCTAssertEqual((evidence["nativeFailureCounts"] as? [String:Int])?.values.reduce(0,+),40)
        XCTAssertEqual((evidence["nativeFailureSamples"] as? [[String:Any]])?.first?["context"] as? String,"fresh_element")
        let json=String(decoding:try JSONSerialization.data(withJSONObject:evidence),as:UTF8.self)
        XCTAssertFalse(json.contains("private text"))
    }

    func testFallbackHistorySurvivesSubsequentAttemptAndFlattensContentFreeFields() throws {
        let reads=AXPartialReads(previous:store())
        _=reads.read(b,name:"AXChildren",argument:nil) { (.invalidUIElement,nil) }
        var fields: [String:String] = [:]
        AXPartialReads.appendFallback(reads.fallbackEvidence(status:.complete,elapsedSeconds:0.01),to:&fields)
        AXPartialReads.appendFallback(AXPartialReads(previous:nil).fallbackEvidence(status:.failed,elapsedSeconds:0.02),to:&fields)
        let saved=try XCTUnwrap(fields["partialFallbackAttempts"]?.data(using:.utf8))
        let attempts=try XCTUnwrap(JSONSerialization.jsonObject(with:saved) as? [[String:Any]])
        XCTAssertEqual(attempts.count,2)
        XCTAssertEqual(fields["partialFallback.1.failure.0.api"],"AXChildren")
        XCTAssertEqual(fields["partialFallback.1.failure.0.errorCode"],String(AXError.invalidUIElement.rawValue))
        XCTAssertEqual(fields["partialFallback.1.native_query_error"],"false")
        XCTAssertEqual(fields["partialFallback.2.incomplete_snapshot"],"true")
        XCTAssertEqual(fields["partialFallback.1.nativeReads"],"1")
        XCTAssertEqual(fields["partialFallbackCount"],"2")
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
    func testDirtyTextFailureDropsOldValueAcrossFramesAndRecovers() throws {
        let baseline = store()
        let missing = AXPartialReads(previous: baseline)
        try missing.prepare(dirty: [box])
        let failed = missing.read(a, name: "AXValue", argument: nil) { (.invalidUIElement, nil) }
        XCTAssertEqual(failed.0, .invalidUIElement)
        XCTAssertNil(failed.1)
        XCTAssertNil(missing.output.value(a, "AXValue"))

        // The AX container can still be visible when its text read fails.
        missing.output.boundaries = baseline.boundaries
        let next = AXPartialReads(previous: missing.output)
        try next.prepare(dirty: [])
        let recovered = next.read(a, name: "AXValue", argument: nil) { (.success, "復旧" as CFString) }
        XCTAssertEqual(recovered.1 as? String, "復旧")
        XCTAssertEqual(next.hits, 0)
        XCTAssertEqual(next.output.value(a, "AXValue") as? String, "復旧")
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
    func testVerticalScrollAllowsHorizontalOverflowAndPreservesOriginalGeometry() throws {
        let body=CGRect(x:100,y:0,width:200,height:400)
        for frame in [CGRect(x:80,y:100,width:120,height:40),CGRect(x:220,y:100,width:120,height:40),CGRect(x:80,y:100,width:260,height:40)] {
            for delta:CGFloat in [-30,30] {
                let saved=store();saved.boundaries[0].footprint=frame;saved.boundaries[0].movesWithBody=true
                var position=frame.origin
                saved.reads[.init(element:.init(value:a),name:"AXPosition",argument:nil)]=AXValueCreate(.cgPoint,&position)!
                let reads=AXPartialReads(previous:saved,scroll:.init(deltaY:delta,body:body),tracing:true)
                try reads.prepare(dirty:[])
                let value=reads.read(a,name:"AXPosition",argument:nil){XCTFail("Must reuse");return (.failure,nil)}.1!
                var moved=CGPoint.zero;XCTAssertTrue(AXValueGetValue(value as! AXValue,.cgPoint,&moved))
                XCTAssertEqual(moved,CGPoint(x:frame.minX,y:frame.minY+delta));XCTAssertEqual(saved.boundaries[0].footprint,frame)
                XCTAssertEqual(reads.movedContainers,1);XCTAssertEqual(reads.nativeReads,0)
                let trace=(reads.diagnostics["traceContainers"] as! [[String:Any]])[0]
                XCTAssertEqual(trace["sourceRect"] as? [CGFloat],[frame.minX,frame.minY,frame.width,frame.height])
                XCTAssertEqual(trace["projectedRect"] as? [CGFloat],[frame.minX,frame.minY+delta,frame.width,frame.height])
                XCTAssertEqual(trace["reason"] as? String,"scroll_reuse")
            }
        }
    }
    func testHorizontalOverflowStillRejectsVerticalEdgesDirtyAndUnobservedMotion() throws {
        let body=CGRect(x:100,y:0,width:200,height:400)
        let cases:[(CGRect,CGFloat,String)]=[
            (.init(x:80,y:0,width:260,height:40),30,"vertical_source_edge"),
            (.init(x:80,y:350,width:260,height:50),-30,"vertical_source_edge"),
            (.init(x:80,y:20,width:260,height:40),-30,"vertical_destination_edge"),
            (.init(x:80,y:340,width:260,height:40),30,"vertical_destination_edge"),
            (.init(x:80,y:100,width:260,height:40),30,"dirty_overlap"),
            (.init(x:400,y:100,width:100,height:40),30,"outside_observed_motion")]
        for (frame,dy,reason) in cases {
            let saved=store();saved.boundaries[0].footprint=frame;saved.boundaries[0].movesWithBody=true
            let reads=AXPartialReads(previous:saved,scroll:.init(deltaY:dy,body:body),tracing:true)
            try reads.prepare(dirty:reason == "dirty_overlap" ? [frame.offsetBy(dx:0,dy:dy)] : [])
            XCTAssertTrue(reads.reusable.isEmpty,reason)
            XCTAssertEqual((reads.diagnostics["traceContainers"] as! [[String:Any]])[0]["reason"] as? String,reason)
        }
    }
    func testNarrowSelectionGeometryRetainsFourteenInteriorCandidates() throws {
        let body=CGRect(x:88.87660217285156,y:139.44432067871094,width:691.0922088623047,height:980.7072906494141)
        let frames:[CGRect]=[(226.0,96.0),(338,79),(417,64),(481,68),(548,41),(588,41),(628,41),(668,41),(708,41),(748,41),(788,41),(828,41),(868,68),(935,65),(999,65),(1063,65)].map{CGRect(x:96,y:$0.0,width:703,height:$0.1)}
        var candidates=0
        for frame in frames {
            let saved=store();saved.boundaries[0].footprint=frame;saved.boundaries[0].movesWithBody=true
            let reads=AXPartialReads(previous:saved,scroll:.init(deltaY:-112.96628322465219,body:body))
            try reads.prepare(dirty:[]);if reads.movedContainers>0 {candidates+=1}
        }
        XCTAssertEqual(candidates,14)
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
    func testScrollProjectsBatchedControlPositionButKeepsChildrenSizeAndText() throws {
        let baseline = store()
        baseline.boundaries[0].movesWithBody = true
        var point = box.origin, size = box.size
        let names = AXTraversalRead.Layout.control.names as CFArray
        let key = AXPartialReadStore.Key(element:.init(value:a),name:"multiple:0",argument:.init(value:names))
        let fields: [Any] = [AXValueCreate(.cgPoint,&point)!, AXValueCreate(.cgSize,&size)!,
                             [b], "value", "control"]
        baseline.reads[key] = fields as CFArray
        let moved = AXPartialReads(previous:baseline,scroll:.init(deltaY:10,body:CGRect(x:0,y:0,width:400,height:400)))
        try moved.prepare(dirty:[])
        let result = moved.read(a,name:key.name,argument:names) { XCTFail("Expected reuse"); return (.failure,nil) }
        let read = AXTraversalRead(layout:.control,values:result.1 as? [Any],observation:nil) { _ in
            XCTFail("Expected a complete control batch"); return nil
        }
        XCTAssertEqual(read.frame,box.offsetBy(dx:0,dy:10))
        XCTAssertTrue(CFEqual(try XCTUnwrap(read.children?.first),b))
        XCTAssertEqual(read.value,"value")
        XCTAssertEqual(read.title,"control")
        let dirty = AXPartialReads(previous:baseline,scroll:moved.scroll)
        try dirty.prepare(dirty:[box.offsetBy(dx:0,dy:10)])
        let fresh = dirty.read(a,name:key.name,argument:names) { (.noValue,nil) }
        XCTAssertEqual(fresh.0,.noValue)
        XCTAssertEqual(dirty.hits,0)
    }
    func testScrollRejectsIncompleteBatchAndDoesNotPromotePreparedValues() throws {
        let baseline = store()
        baseline.boundaries[0].movesWithBody = true
        var point = box.origin
        let position = try XCTUnwrap(AXValueCreate(.cgPoint, &point))
        let names = ["AXPosition", "AXSize"] as CFArray
        let key = AXPartialReadStore.Key(element:.init(value:b), name:"multiple:0", argument:.init(value:names))
        baseline.reads[key] = [position] as CFArray
        let scroll = AXScrollReuse(deltaY:10, body:CGRect(x:0,y:0,width:400,height:400))
        let invalid = AXPartialReads(previous:baseline, scroll:scroll, tracing:true)
        try invalid.prepare(dirty:[])
        XCTAssertTrue(invalid.reusable.isEmpty)
        XCTAssertEqual(invalid.diagnostics["reuseDecisions"] as? [String:Int], ["unknown_coordinate":1])
        let fresh = invalid.read(a, name:"AXValue", argument:nil) { (.success, "updated" as CFString) }
        XCTAssertEqual(fresh.1 as? String, "updated")
        var size = box.size
        baseline.reads[key] = [position, try XCTUnwrap(AXValueCreate(.cgSize, &size))] as CFArray
        let valid = AXPartialReads(previous:baseline, scroll:scroll)
        try valid.prepare(dirty:[])
        XCTAssertEqual(valid.movedContainers, 1)
        XCTAssertTrue(valid.output.reads.isEmpty)
        _ = valid.read(a, name:"AXValue", argument:nil) { XCTFail(); return (.failure, nil) }
        XCTAssertNil(valid.output.reads[key])
        XCTAssertEqual(valid.output.reads.count, 1)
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
