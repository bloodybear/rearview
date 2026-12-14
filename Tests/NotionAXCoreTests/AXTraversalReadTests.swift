import XCTest
import ApplicationServices
@testable import NotionAXCore

final class AXTraversalReadTests: XCTestCase {
    func testRetriesOnlyFailedGroupTagsBeforeDecidingMathOwnership() throws {
        var transient = AXError.cannotComplete, missing = AXError.noValue, unsupported = AXError.attributeUnsupported
        let retry = try XCTUnwrap(AXValueCreate(.axError, &transient))
        let absent = try XCTUnwrap(AXValueCreate(.axError, &missing))
        let unavailable = try XCTUnwrap(AXValueCreate(.axError, &unsupported))
        var calls: [String] = []
        let inline = AXTraversalIdentity(values: ["AXGroup", [], retry]) { key in
            calls.append(key)
            return "AXDocumentMath" as CFString
        }
        XCTAssertEqual(calls, ["AXSubrole"])
        XCTAssertEqual(inline.subrole, "AXDocumentMath")
        let block = AXTraversalIdentity(values: ["AXGroup", retry, absent]) { key in
            calls.append(key)
            return ["notion-equation-block"] as CFArray
        }
        XCTAssertEqual(calls, ["AXSubrole", "AXDOMClassList"])
        XCTAssertEqual(block.classes, ["notion-equation-block"])
        let plain = AXTraversalIdentity(values: ["AXGroup", unavailable, NSNull()]) { _ in
            XCTFail("Unsupported attributes do not need a second request")
            return nil
        }
        XCTAssertNil(plain.subrole)
        XCTAssertEqual(plain.classes, [])
    }

    func testGroupMetadataPrecedesGeometryAndIsNotAppliedToOtherRoles() {
        let inline = AXTraversalIdentity(values:["AXGroup", [], "AXDocumentMath"]) { _ in
            XCTFail("A complete batch needs no retry"); return nil
        }
        XCTAssertEqual(inline.subrole, "AXDocumentMath")
        let other = AXTraversalIdentity(values:["AXStaticText", ["notion-equation-block"], "AXDocumentMath"]) { _ in nil }
        XCTAssertEqual(other.classes, [])
        XCTAssertNil(other.subrole)
        var names: [String] = []
        let block = AXTraversalIdentity(values:[NSNull()]) { name in
            names.append(name)
            switch name {
            case "AXRole": return "AXGroup" as CFString
            case "AXDOMClassList": return ["notion-equation-block"] as CFArray
            default: return nil
            }
        }
        XCTAssertEqual(block.classes, ["notion-equation-block"])
        XCTAssertNil(block.subrole)
        XCTAssertEqual(names, ["AXRole","AXDOMClassList","AXSubrole"])
    }

    func testOnlyReadsChildrenWhenTheyCannotBePrunedOrNeededAsSeparateCacheKeys() {
        typealias Layout = AXTraversalRead.Layout
        for role in ["AXWebArea","AXCell","AXRow","AXTextArea","AXWindow","AXGroup"] {
            XCTAssertEqual(Layout.select(role:role, classes:["notion-table-view-cell"], visibleFirst:false, diagnostic:false), .geometry)
        }
        for block in AXBranchPruning.reusableBlockClasses {
            XCTAssertEqual(Layout.select(role:"AXGroup", classes:[block], visibleFirst:false, diagnostic:false), .geometry)
        }
        XCTAssertEqual(Layout.select(role:"AXGroup", classes:[], visibleFirst:true, diagnostic:false), .group)
        XCTAssertEqual(Layout.select(role:"AXButton", classes:[], visibleFirst:true, diagnostic:false), .titled)
        XCTAssertEqual(Layout.select(role:"AXButton", classes:[], visibleFirst:true, diagnostic:true), .geometry)
        XCTAssertEqual(Layout.select(role:"AXStaticText", classes:[], visibleFirst:true, diagnostic:false), .geometry)
        XCTAssertEqual(Layout.select(role:"AXStaticText", classes:[], visibleFirst:false, diagnostic:false), .text)
    }

    func testCollapsedParentIsOnlyAPrefetchHint() throws {
        typealias Layout = AXTraversalRead.Layout
        func select(_ role: String, _ classes: [String] = [], visibleFirst: Bool = false,
                    diagnostic: Bool = false) -> Layout {
            Layout.select(role: role, classes: classes, visibleFirst: visibleFirst,
                          diagnostic: diagnostic, parentIsTiny: true)
        }
        XCTAssertEqual(select("AXGroup"), .titled)
        XCTAssertEqual(select("AXStaticText"), .titled)
        XCTAssertEqual(select("AXStaticText", visibleFirst: true), .geometry)
        XCTAssertEqual(select("AXGroup", diagnostic: true), .geometry)
        for block in AXBranchPruning.reusableBlockClasses {
            XCTAssertEqual(select("AXGroup", [block]), .geometry)
        }
        var point = CGPoint(x: 10, y: 30), size = CGSize(width: 120, height: 24)
        let position = try XCTUnwrap(AXValueCreate(.cgPoint, &point))
        let extent = try XCTUnwrap(AXValueCreate(.cgSize, &size))
        let read = AXTraversalRead(layout: select("AXStaticText"),
                                   values: [position, extent, [AXUIElement](), "Visible", NSNull()],
                                   observation: nil) { _ in XCTFail("Unexpected retry"); return nil }
        XCTAssertEqual(read.frame, CGRect(origin: point, size: size))
        XCTAssertEqual(read.value, "Visible")
        XCTAssertNil(read.title)
    }

    func testBatchedReadPreservesCachedTimingCountersAndCancellation() throws {
        let node = AXUIElementCreateApplication(111)
        let previous = AXPartialReadStore()
        var origin = CGPoint(x: 10, y: 20), size = CGSize(width: 80, height: 30)
        let position = try XCTUnwrap(AXValueCreate(.cgPoint, &origin))
        let extent = try XCTUnwrap(AXValueCreate(.cgSize, &size))
        let geometry = AXPartialReadStore.Key(element: .init(value: node), name: "multiple:0",
                                               argument: .init(value: AXTraversalRead.Layout.geometry.names as CFArray))
        let observation = AXCoordinateObservation(request: "previous", startedNanoseconds: 20,
                                                   endedNanoseconds: 50, provenance: "native")
        previous.reads[geometry] = [position, extent] as CFArray
        previous.coordinateObservations[geometry] = observation
        let reads = AXPartialReads(previous: previous)
        reads.reusable.insert(geometry.element)
        let metrics = AXQueryDiagnostics()
        let tracker = AXCoordinateTracking(request: UUID())
        let cancellation = AXCancellation()
        let dictionary = Thread.current.threadDictionary
        let objects: [String: Any] = [AXPartialReads.threadKey: reads, AXCoordinateTracking.key: tracker,
                                      "rearview.ax.diagnostics": metrics, "rearview.ax.cancellation": cancellation]
        let saved = objects.keys.map { ($0, dictionary[$0]) }
        for (key, object) in objects { dictionary[key] = object }
        defer { for (key, value) in saved { dictionary[key] = value } }

        let context = AXMultipleReadContext()
        let read = try AXTraversalRead(node, context: context, layout: .geometry)
        XCTAssertEqual(read.frame, CGRect(origin: origin, size: size))
        XCTAssertEqual(reads.hits, 1)
        XCTAssertEqual(reads.nativeReads, 0)
        XCTAssertFalse(reads.lastReadWasCached)
        XCTAssertTrue(metrics.counts.isEmpty)
        XCTAssertEqual(tracker.last?.request, observation.request)
        XCTAssertEqual(tracker.last?.startedNanoseconds, observation.startedNanoseconds)
        XCTAssertEqual(tracker.last?.provenance, "cached")
        XCTAssertEqual(reads.output.coordinateObservations[geometry], tracker.last)
        cancellation.cancel()
        XCTAssertThrowsError(try AXTraversalRead(node, context: context, layout: .geometry)) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertEqual(reads.hits, 1)
        dictionary[AXPartialReads.threadKey] = AXPartialReads(previous: nil)
        XCTAssertFalse(AXMultipleReadContext().cache === reads)
    }

    func testFailedSizeRetainsPositionTimingAndOtherValues() throws {
        let tracker = AXCoordinateTracking(request: UUID())
        Thread.current.threadDictionary[AXCoordinateTracking.key] = tracker
        defer { Thread.current.threadDictionary.removeObject(forKey: AXCoordinateTracking.key) }
        var point = CGPoint(x:14,y:19), size = CGSize(width:20,height:10)
        let position = try XCTUnwrap(AXValueCreate(.cgPoint,&point))
        let extent = try XCTUnwrap(AXValueCreate(.cgSize,&size))
        let child = AXUIElementCreateApplication(123)
        let observation = AXCoordinateObservation(request:tracker.request,startedNanoseconds:100,
                                                   endedNanoseconds:200,provenance:"native")
        let batch = AXTraversalRead(layout:.titled,values:[position,NSNull(),[child],"value","title"],
                                    observation:observation) { name in
            XCTAssertEqual(name,"AXSize")
            tracker.last = nil
            return extent
        }
        XCTAssertEqual(batch.frame,CGRect(origin:point,size:size))
        XCTAssertEqual(batch.value,"value")
        XCTAssertEqual(batch.title,"title")
        XCTAssertEqual(batch.children?.count,1)
        XCTAssertEqual(tracker.last,observation)
    }

    func testMalformedAndPerFieldErrorsDoNotFabricateTextOrChildren() {
        for values: [Any]? in [nil, ["truncated"], [NSNull(),NSNull(),NSNull(),NSNull(),NSNull()]] {
            var calls:[String] = []
            let batch = AXTraversalRead(layout:.titled,values:values,observation:nil) { name in
                calls.append(name)
                return nil
            }
            XCTAssertEqual(calls, ["AXPosition","AXSize"])
            XCTAssertNil(batch.frame)
            XCTAssertNil(batch.title)
            XCTAssertNil(batch.value)
            XCTAssertNil(batch.children)
        }
    }
}
