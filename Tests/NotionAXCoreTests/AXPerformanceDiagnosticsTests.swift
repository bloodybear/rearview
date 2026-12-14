import XCTest
import ApplicationServices
@testable import NotionAXCore

final class AXPerformanceDiagnosticsTests:XCTestCase {
    func testMetadataReplacementPreservesSnapshotPayload() throws {
        let source = try AXExtractionSnapshot(nodes: [], selected: [], paragraphs: [], metadata: ["status": "failed"])
        let updated = try source.replacingMetadata(["status": "failed", "imageViewerActive": true, "prefetchCandidateCount": 7, "custom": "preserved"])
        XCTAssertEqual(source.nodes, updated.nodes)
        XCTAssertEqual(source.selected, updated.selected)
        XCTAssertEqual(source.paragraphs, updated.paragraphs)
        XCTAssertEqual(source.observations.count, updated.observations.count)
        XCTAssertEqual(source.paragraphUnits.count, updated.paragraphUnits.count)
        XCTAssertTrue(updated.imageViewerActive)
        XCTAssertEqual(updated.prefetchCandidateCount, 7)
        XCTAssertEqual(updated.status, source.status)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: updated.metadata) as? [String: Any])
        XCTAssertEqual(fields["custom"] as? String, "preserved")
    }

    func testMetadataReplacementBenchmark() throws {
        let rows = (0..<1000).map { ["id": $0, "title": "sample"] as [String:Any] }
        let source = try AXExtractionSnapshot(nodes:[],selected:rows,paragraphs:[],metadata:["status":"failed"])
        var old:[Double]=[], updated:[Double]=[]
        for index in 0..<24 {
            for fast in (index % 2 == 0 ? [false,true] : [true,false]) {
                let start = ProcessInfo.processInfo.systemUptime
                let result: AXExtractionSnapshot
                if fast { result = try source.replacingMetadata(["status":"failed"]) }
                else {
                    result = try AXExtractionSnapshot(nodes:[], selected:JSONSerialization.jsonObject(with:source.selected) as! [[String:Any]], paragraphs:[],metadata:["status":"failed"])
                }
                if index >= 4 {
                    let elapsed = ProcessInfo.processInfo.systemUptime-start
                    if fast { updated.append(elapsed) } else { old.append(elapsed) }
                }
                if fast {
                    XCTAssertEqual(result.selected, source.selected)
                } else {
                    // Independently encoded JSON objects need not share key order.
                    XCTAssertEqual(try JSONSerialization.jsonObject(with: result.selected) as? NSArray, rows as NSArray)
                }
            }
        }
        print("metadata benchmark seconds old=\(old.sorted()[10]) replacement=\(updated.sorted()[10])")
    }

    func testAPIAggregatesHistogramErrorsAndSlowBound() {
        let q=AXQueryDiagnostics()
        q.enter("paragraph_lines")
        for i in 0..<30 {
            q.duration("AXBoundsForTextMarkerRange",started:0,result:.cannotComplete,ended:UInt64(i+1)*1_000_000)
            q.record("AXBoundsForTextMarkerRange",.cannotComplete)
        }
        let timing=q.timings["AXBoundsForTextMarkerRange"]!
        XCTAssertEqual(timing.count,30);XCTAssertEqual(timing.histogram.reduce(0,+),30)
        XCTAssertEqual(timing.errors[AXError.cannotComplete.rawValue],30)
        XCTAssertEqual(timing.slow,10);XCTAssertEqual(timing.maximum,0.030,accuracy:0.00001)
        XCTAssertLessThanOrEqual(q.slowest.count,16)
        XCTAssertEqual(q.timingFields["slow.0.stage"],"paragraph_lines")
        XCTAssertEqual(q.counts["AXBoundsForTextMarkerRange:-25204"],30)
    }
    func testUnknownNamesAreBoundedAndNoRawValueIsRecorded() {
        let q=AXQueryDiagnostics()
        q.duration("/private/document/secret",started:0,result:.success,ended:5)
        XCTAssertNotNil(q.timings["other"])
        XCTAssertFalse(q.timingFields.keys.contains { $0.contains("secret") })
    }
    func testProgressCanBeReadWithoutTheCollectionQueue() {
        let p=AXCollectionProgress(),id=UUID()
        p.update(request:id,stage:"tree",started:100)
        XCTAssertEqual(p.snapshot()["requestID"],id.uuidString)
        XCTAssertEqual(p.snapshot()["stage"],"tree")
    }
    func testRequestDiagnosticsSurviveANewerCollectionWithoutAXCalls() async {
        let provider=NativeSessionAXProvider()
        let first=AXExtractionRequest(processID:0,windowID:0,windowFrame:.zero,selectionRegion:.zero)
        let second=AXExtractionRequest(processID:0,windowID:0,windowFrame:.zero,selectionRegion:.zero)
        for request in [first,second] {
            do { _ = try await provider.collect(request);XCTFail("Expected invalid request") }
            catch { XCTAssertEqual(error as? AXExtractionError,.invalidRequest) }
        }
        let earlier=await provider.diagnosticSnapshot(for:first.diagnosticRequestID)
        let latest=await provider.diagnosticSnapshot(for:second.diagnosticRequestID)
        XCTAssertEqual(earlier?.fields["requestID"],first.diagnosticRequestID.uuidString)
        XCTAssertEqual(latest?.fields["requestID"],second.diagnosticRequestID.uuidString)
        XCTAssertNotNil(earlier?.fields["stage.request.seconds"])
        XCTAssertEqual(earlier?.queryResults,[:])
        await provider.endSession()
    }

}
