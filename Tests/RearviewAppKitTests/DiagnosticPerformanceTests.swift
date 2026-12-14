import XCTest
import AppKit
import ApplicationServices
@testable import Rearview
@testable import NotionAXCore

final class DiagnosticPerformanceTests:XCTestCase {
#if !LST_EXCLUDE_DEBUG_FEATURES
    func testBenchmarkKeepsCaptureTimesAcrossDiagnosticEviction() {
        func record(_ sequence: UInt64, _ name: String) -> DiagnosticEvent {
            .init(sequence: sequence, date: Date(), uptime: Double(sequence), name: name, frame: nil, fields: [:])
        }
        var timeline = OCRBurstTimeline()
        let first = record(1, "capture.received")
        timeline.record(first)
        timeline.record(first)
        for i in 2...5_100 { timeline.record(record(UInt64(i), "processing.status")) }
        let second = record(5_101, "ocr.request")
        let draw = record(5_102, "ocr.preview.drawn")
        timeline.record(second)
        timeline.record(draw)
        let recent = [draw, record(5_103, "processing.status")]
        XCTAssertEqual(timeline.merging(recent).map(\.sequence), [1, 5_101, 5_102, 5_103])
        XCTAssertFalse(timeline.incomplete)
        timeline.record(record(5_104, "display.drawn"))
        XCTAssertTrue(timeline.incomplete)
    }
#endif
    func event(_ frame:UUID? = nil, fields:[String:String] = [:], date:Date = Date()) -> DiagnosticEvent {
        .init(sequence:1,date:date,uptime:1,name:"ax.access",frame:frame,fields:fields)
    }
    @MainActor func testPartialFallbackSurvivesContentExcludedExport() throws {
        let reads=AXPartialReads(previous:nil)
        let element=AXUIElementCreateApplication(111)
        _=reads.read(element,name:"AXChildren",argument:nil) { (.cannotComplete,nil) }
        var fields: [String:String] = [:]
        AXPartialReads.appendFallback(reads.fallbackEvidence(status:.failed,elapsedSeconds:0.01),to:&fields)
        let recorder=DiagnosticRecorder();recorder.begin()
        recorder.event("ax.access",Dictionary(uniqueKeysWithValues:fields.map { ("ax."+$0.key,$0.value) }))
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        _=try DiagnosticBundleWriter.writeFolder(recorder.snapshot(),options:.init(includesContent:false),to:root)
        let decoder=JSONDecoder();decoder.dateDecodingStrategy = .iso8601
        let result=try decoder.decode(DiagnosticPerformance.self,from:Data(contentsOf:root.appendingPathComponent("performance.json")))
        let exported=try XCTUnwrap(result.records.first { $0.name == "ax.access" }?.fields)
        XCTAssertEqual(exported["ax.partialFallback.1.native_query_error"],"false")
        XCTAssertEqual(exported["ax.partialFallback.1.incomplete_snapshot"],"true")
        XCTAssertEqual(exported["ax.partialFallback.1.failure.0.api"],"AXChildren")
        XCTAssertEqual(exported["ax.partialFallback.1.failure.0.errorCode"],String(AXError.cannotComplete.rawValue))
        XCTAssertNil(exported["ax.partialFallbackAttempts"])
    }

    func testPerformanceHistoryRetainsOnlyKnownRefreshFieldsAndDetectorReasons() throws {
        func safe(_ name: String, _ fields: [String:String]) -> [String:String]? {
            DiagnosticPerformanceHistory.sanitized(.init(sequence: 1, date: Date(), uptime: 1,
                                                        name: name, frame: nil, fields: fields))?.fields
        }
        let request = ["frameID":"16", "style":"atomic", "provider":"hybrid", "trigger":"hybrid_confirmation", "mode":"ocr"]
        XCTAssertEqual(safe("refresh.request", request.merging(["title":"PRIVATE", "other":"123"]) { a,_ in a }), request)
        XCTAssertEqual(safe("refresh.request", ["provider":"private", "style":"17", "trigger":"secret"]), [:])
        XCTAssertNil(safe("refresh.private", ["frameID":"42"]))
        XCTAssertEqual(safe("change.analyzed", ["reason":"caret_blink", "detailRegions":"0"]),
                       ["reason":"caret_blink", "detailRegions":"0"])
        let decision = ["reason":"sample_quiet", "sensitivity":"low", "kind":"unchanged", "sampleThreshold":"44"]
        XCTAssertEqual(safe("change.analyzed", decision), decision)
        XCTAssertEqual(safe("change.analyzed", ["reason":"PRIVATE", "kind":"SECRET", "sensitivity":"private"]), [:])
    }

    func testPerformanceBoundaryExcludesContentAndRetainsNumbers() {
        let value=DiagnosticPerformanceHistory.sanitized(event(fields:["seconds":"0.35","title":"MY_SECRET","url":"https://secret","rawError":"MY_SECRET","ax.stage.tree.seconds":"0.1"]))!
        XCTAssertEqual(value.fields,["seconds":"0.35","ax.stage.tree.seconds":"0.1"])
    }
    func testHistorySurvivesPayloadEvictionAndHasFrameTimeLimits() {
        var history=DiagnosticPerformanceHistory()
        let date=Date()
        for _ in 0..<600 { history.append(event(UUID(),fields:["seconds":"1"],date:date)) }
        let snapshot=history.snapshot(now:date)
        XCTAssertEqual(snapshot.records.count,512);XCTAssertEqual(snapshot.droppedRecords,88)
        XCTAssertTrue(history.snapshot(now:date.addingTimeInterval(301)).records.isEmpty)
    }
    func testHistoryHasIndependentByteLimit() throws {
        var history=DiagnosticPerformanceHistory()
        let fields=Dictionary(uniqueKeysWithValues:(0..<1000).map { ("metric\($0)","1234567890") })
        for _ in 0..<400 { history.append(event(fields:fields)) }
        let snapshot=history.snapshot(now:Date())
        XCTAssertGreaterThan(snapshot.droppedRecords,0)
        XCTAssertLessThan(snapshot.records.count,400)
    }
    @MainActor func testContentExcludedExportContainsPerformanceAndNoPayload() throws {
        let recorder=DiagnosticRecorder(byteLimit:1);recorder.begin()
        let context=CGContext(data:nil,width:2,height:2,bitsPerComponent:8,bytesPerRow:8,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        let id=recorder.startFrame(image:context.makeImage()!,frameID:1,receivedAt:1,generation:1,revision:1,task:1,mode:"ax")!
        recorder.add("private.json",document:.init(["source":"MY_SECRET"],estimatedBytes:20),to:id)
        recorder.event("ax.line_failure",frame:id,["reason":"nonpositive","path":"leaf_fallback","textKind":"newlines","rangeStart":"4","rangeLength":"2","source":"MY_SECRET"])
        recorder.event("ax.line_failures",frame:id,["finalAttempt":"2","total":"1","omitted":"0","attempt.1.reason.nonpositive":"1"])
        recorder.event("ax.finished",frame:id,["seconds":"0.5","status":"partial"])
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let manifest=try DiagnosticBundleWriter.writeFolder(recorder.snapshot(),options:.init(includesContent:false),to:root)
        XCTAssertEqual(manifest.performanceFile,"performance.json")
        XCTAssertTrue(manifest.frames.allSatisfy { $0.files.isEmpty })
        let data=try Data(contentsOf:root.appendingPathComponent("performance.json"))
        XCTAssertFalse(String(decoding:data,as:UTF8.self).contains("MY_SECRET"))
        let decoder=JSONDecoder();decoder.dateDecodingStrategy = .iso8601
        let performance=try decoder.decode(DiagnosticPerformance.self,from:data)
        XCTAssertTrue(performance.records.contains { $0.name=="ax.finished" })
        let failure=try XCTUnwrap(performance.records.first { $0.name=="ax.line_failure" })
        XCTAssertEqual(failure.fields["textKind"],"newlines")
        XCTAssertEqual(failure.fields["path"],"leaf_fallback")
        XCTAssertNil(failure.fields["source"])
        XCTAssertTrue(performance.records.contains { $0.name=="ax.line_failures" })
    }
    @MainActor func testCurrentScreenPerformanceIncludesReferenceButNotUnrelatedFrame() throws {
        let recorder=DiagnosticRecorder();recorder.begin()
        let context=CGContext(data:nil,width:2,height:2,bitsPerComponent:8,bytesPerRow:8,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image=context.makeImage()!
        func start(_ number:UInt64)->UUID { recorder.startFrame(image:image,frameID:number,receivedAt:number,generation:1,revision:1,task:number,mode:"ax")! }
        let a=start(1);recorder.event("ax.finished",frame:a,["seconds":"0.1"])
        recorder.submitted(MirrorFrame(image:image,translatedItems:[],frameID:1),id:a)
        let b=start(2);recorder.recordReference(frameID:1,to:b)
        recorder.submitted(MirrorFrame(image:image,translatedItems:[],frameID:2),id:b)
        let c=start(3);recorder.event("ax.finished",frame:c,["seconds":"0.3"])
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        _=try DiagnosticBundleWriter.writeFolder(recorder.snapshot(),options:.init(includesContent:false,includesRecentLogs:false),to:root)
        let decoder=JSONDecoder();decoder.dateDecodingStrategy = .iso8601
        let data=try Data(contentsOf:root.appendingPathComponent("performance.json"))
        let performance=try decoder.decode(DiagnosticPerformance.self,from:data)
        XCTAssertTrue(performance.records.contains { $0.frame==a })
        XCTAssertTrue(performance.records.contains { $0.frame==b })
        XCTAssertFalse(performance.records.contains { $0.frame==c })
    }

}
