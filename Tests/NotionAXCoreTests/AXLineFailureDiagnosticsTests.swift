import XCTest
import ApplicationServices
@testable import NotionAXCore

final class AXLineFailureDiagnosticsTests: XCTestCase {
    func testReturnedValueClassificationWithoutAXCalls() {
        XCTAssertEqual(AXLineBoundsObservation.decode(error:.cannotComplete,value:nil).reason,"api_error")
        XCTAssertEqual(AXLineBoundsObservation.decode(error:.success,value:nil).reason,"missing_value")
        XCTAssertEqual(AXLineBoundsObservation.decode(error:.success,value:"secret" as CFString).reason,"wrong_type")
        var point=CGPoint.zero
        XCTAssertEqual(AXLineBoundsObservation.decode(error:.success,value:AXValueCreate(.cgPoint,&point)).reason,"conversion_failed")
        for (box,reason) in [(CGRect(x:1,y:2,width:0,height:10),"nonpositive"),(CGRect(x:1,y:2,width:10,height:0),"nonpositive"),(CGRect(x:CGFloat.nan,y:2,width:1,height:10),"nonfinite")] {
            var box=box
            let result=AXLineBoundsObservation.decode(error:.success,value:AXValueCreate(.cgRect,&box))
            XCTAssertEqual(result.reason,reason);XCTAssertFalse(result.valid)
        }
        var box=CGRect(x:1,y:2,width:10,height:10)
        let valid=AXLineBoundsObservation.decode(error:.success,value:AXValueCreate(.cgRect,&box))
        XCTAssertTrue(valid.valid);XCTAssertEqual(valid.box,box)
        for reason in ["cancelled","deadline","query_limit"] {
            XCTAssertEqual(AXLineBoundsObservation.decode(error:nil,value:nil,blocked:reason).reason,reason)
        }
    }
    func testClassificationUsesNoSourceCharactersAndUTF16Lengths() throws {
        let r=AXLineFailureRecorder();r.beginAttempt()
        for (text,kind) in [("","empty"),("\r\n","newlines"),(" \t","whitespace"),(" \n","whitespace_newlines"),("日本語🔬","text")] {
            XCTAssertEqual(AXLineFailureRecorder.textKind(text),kind)
            r.record(reason:"nonpositive",code:0,text:text,start:3,scope:1,context:["path":"single"],box:nil)
        }
        XCTAssertEqual(r.value.samples.last?["rangeLength"],"5")
        let json=String(decoding:try JSONEncoder().encode(r.value),as:UTF8.self)
        XCTAssertFalse(json.contains("日本語"));XCTAssertFalse(json.contains("🔬"))
    }
    func testRequestSampleBoundAttemptsAndIncompleteCoverage() {
        let r=AXLineFailureRecorder();r.beginAttempt()
        let scope=r.beginScope()
        for _ in 0..<40 { r.record(reason:"nonpositive",code:0,text:"\n",start:2,scope:scope,context:["path":"multi","boundsOrder":"forward"],box:nil) }
        r.finish(scope:scope,lines:2,covered:5,discovered:4,pending:2,discoveryComplete:false)
        r.beginAttempt()
        XCTAssertEqual(r.value.total,40);XCTAssertEqual(r.value.samples.count,32);XCTAssertEqual(r.value.omitted,8)
        XCTAssertEqual(r.value.finalAttempt,2)
        XCTAssertEqual(r.value.aggregates["attempt.1.reason.nonpositive"],40)
        XCTAssertNil(r.value.aggregates["attempt.2.reason.nonpositive"])
        XCTAssertEqual(r.value.samples[0]["discoveryComplete"],"false")
        XCTAssertEqual(r.value.samples[0]["coveredUTF16Length"],"5")
    }
    func testParagraphGeometryUsesFinalUnitWithoutOverwritingOwnerOrEarlierAttempt() {
        let r=AXLineFailureRecorder();r.beginAttempt()
        r.record(reason:"nonpositive",code:0,text:"x",start:0,scope:1,context:["paragraphNode":"7","paragraphOwnerWidth":"30"],box:nil)
        r.beginAttempt()
        r.record(reason:"nonpositive",code:0,text:"x",start:0,scope:2,context:["paragraphNode":"7","paragraphOwnerWidth":"30"],box:nil)
        r.resolveParagraphBoxes([["node":7,"box":["x":0.0,"y":0.0,"width":20.0,"height":10.0]]])
        XCTAssertNil(r.value.samples[0]["paragraphWidth"])
        XCTAssertEqual(r.value.samples[1]["paragraphWidth"],"20.0")
        XCTAssertEqual(r.value.samples[1]["paragraphOwnerWidth"],"30")
    }
    func testOldAccessDocumentRemainsDecodable() throws {
        let old=try JSONDecoder().decode(AXCollectionDiagnostics.self,from:Data("{\"fields\":{},\"queryResults\":{}}".utf8))
        XCTAssertNil(old.lineFailures)
    }
    func testNonfiniteCoordinatesAreOmittedAndContextUsesExistingBoxes() throws {
        let metrics=AXQueryDiagnostics()
        Thread.current.threadDictionary["rearview.ax.diagnostics"]=metrics
        defer { Thread.current.threadDictionary.removeObject(forKey:"rearview.ax.diagnostics") }
        metrics.lineFailures.beginAttempt()
        let investigator=RangeInvestigator(deadline:Date().addingTimeInterval(10))
        investigator.lineNodeBoxes=[7:CGRect(x:100,y:100,width:10,height:10)]
        investigator.lineViewport=CGRect(x:0,y:0,width:50,height:50)
        investigator.lineContext=["paragraphNode":"6","captureX":"0","captureY":"0","captureWidth":"200","captureHeight":"200"]
        investigator.lineFailure(.init(box:CGRect(x:CGFloat.nan,y:0,width:0,height:1),reason:"nonfinite",valid:false),code:0,text:"x",start:0,scope:1,context:["sourceNode":"7","path":"single"])
        let sample=try XCTUnwrap(metrics.lineFailures.value.samples.first)
        XCTAssertNil(sample["returnedX"]);XCTAssertNil(sample["returnedIntersectsCapture"])
        XCTAssertEqual(sample["nodeIntersectsCapture"],"true")
        XCTAssertEqual(sample["nodeIntersectsViewport"],"false")
        XCTAssertEqual(investigator.calls,0);XCTAssertTrue(metrics.counts.isEmpty)
    }
}
