import XCTest
import ApplicationServices
@testable import NotionAXCore

final class AXPerformanceDiagnosticsTests:XCTestCase {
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
