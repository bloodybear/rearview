#if DEBUG && !LST_EXCLUDE_DEBUG_FEATURES
import AppKit
import XCTest
@testable import Rearview

final class RefreshTraceTests: XCTestCase {
    @MainActor func testDefaultRecordingHasNoTimeLimitAndElapsedFreezesAfterStop() async throws {
        XCTAssertFalse(RefreshTrace.Limits().seconds.isFinite)
        let trace = RefreshTrace(), root = folder()
        defer { try? FileManager.default.removeItem(at:root) }
        try trace.start(root:root,settings:[:])
        XCTAssertTrue(trace.isRecording)
        XCTAssertEqual(trace.elapsedTitle,"00:00")
        trace.stop(reason:"debug_disabled")
        let elapsed = trace.elapsed
        await trace.waitUntilFinished()
        XCTAssertEqual(trace.elapsed,elapsed)
        XCTAssertEqual(trace.stopReasonTitle, L10n.text("디버그 기능 꺼짐"))
        XCTAssertTrue(trace.reportIsReady)
        XCTAssertTrue(FileManager.default.fileExists(atPath:root.appendingPathComponent("index.html").path))
    }
    @MainActor func testOutputFolderUsesTemplateAndPreservesExistingRecording() throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let template = "{yyyy-MM-dd_HH-mm-ss}_{counter}"
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let first = try RefreshTrace.createOutputDirectory(in: root, template: template, date: date)
        let second = try RefreshTrace.createOutputDirectory(in: root, template: template, date: date)
        XCTAssertEqual(first.deletingLastPathComponent().path, root.path)
        XCTAssertTrue(first.lastPathComponent.hasSuffix("_1"))
        XCTAssertTrue(second.lastPathComponent.hasSuffix("_2"))
        XCTAssertThrowsError(try RefreshTrace.createOutputDirectory(in: root, template: ".."))
    }

    func testRecoveryIgnoresUnrelatedIncompleteFolders() throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = root.appendingPathComponent("incomplete")
        try Data("recording".utf8).write(to: marker)
        RefreshTraceStore.recoverMarkedDirectory(root, acceptsLegacyMarker: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("index.html").path))
    }

    private func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("RefreshTraceTests-\(UUID())") }
    private func image() -> CGImage {
        let c=CGContext(data:nil,width:64,height:48,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.setFillColor(CGColor(gray:0.5,alpha:1)); c.fill(CGRect(x:0,y:0,width:64,height:48)); return c.makeImage()!
    }
    private func rows(_ root:URL) throws -> [RefreshTraceRow] {
        try Data(contentsOf:root.appendingPathComponent("events.jsonl")).split(separator:10).map { try JSONDecoder().decode(RefreshTraceRow.self,from:Data($0)) }
    }
    private func rgba(_ image:CGImage) -> Data {
        let ctx=CGContext(data:nil,width:image.width,height:image.height,bitsPerComponent:8,bytesPerRow:image.width*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image,in:CGRect(x:0,y:0,width:image.width,height:image.height))
        return Data(bytes:ctx.data!,count:image.width*image.height*4)
    }
    @MainActor func testTaskLifecycleAndWaitRemainLinkedAfterNewCapture() async throws {
        let root=folder(); defer { try? FileManager.default.removeItem(at:root) }
        let trace=RefreshTrace(),session=UUID(),id=UUID(),source=image()
        try trace.start(root:root,settings:[:])
        trace.capture(source,id:1,session:session,generation:1,stream:"a",fields:[:])
        trace.register(id:id,frame:1,session:session,generation:1,task:1,source:source)
        trace.taskStarted(id)
        let wait=trace.beginWait(frame:1,task:id,reason:"refresh_interval")
        trace.capture(source,id:2,session:session,generation:1,stream:"a",fields:[:])
        trace.endWait(wait)
        trace.event("processing.cancelled",id:id)
        trace.taskEnded(id,cancelled:true,superseded:false)
        trace.stop(); await trace.waitUntilFinished()
        let records=try rows(root)
        for r in records.filter({["task.started","task.ended","wait.started","wait.ended"].contains($0.event)}) { XCTAssertEqual(r.capture,"capture-1") }
        XCTAssertEqual(records.first{$0.event == "task.ended"}?.fields["outcome"],"cancelled")
        XCTAssertFalse(records.contains{$0.event == "processing.incomplete"})
    }
    @MainActor func testTaskReturnIsNotAutomaticallySuccess() async throws {
        let root=folder(); defer { try? FileManager.default.removeItem(at:root) }
        let trace=RefreshTrace(),session=UUID(),source=image(),a=UUID(),b=UUID()
        try trace.start(root:root,settings:[:]);trace.capture(source,id:1,session:session,generation:1,stream:"a",fields:[:])
        for id in [a,b] {trace.register(id:id,frame:1,session:session,generation:1,task:1,source:source);trace.taskStarted(id)}
        trace.taskEnded(a,cancelled:false,superseded:false)
        trace.event("processing.phase",id:b,fields:["phase":"completed"])
        trace.taskEnded(b,cancelled:false,superseded:false)
        trace.stop();await trace.waitUntilFinished()
        let outcomes=try rows(root).filter{$0.event == "task.ended"}.compactMap{$0.fields["outcome"]}
        XCTAssertEqual(outcomes,["no_result","completed"])
        let journal=try Data(contentsOf:root.appendingPathComponent("events.jsonl")),manifest=try Data(contentsOf:root.appendingPathComponent("manifest.json"))
        try RefreshTrace.regenerate(root)
        XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("events.jsonl")),journal)
        XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("manifest.json")),manifest)
    }
    @MainActor func testExplicitTaskWaitIsDeferredRatherThanUnknown() async throws {
        let root=folder(); defer { try? FileManager.default.removeItem(at:root) }
        let trace=RefreshTrace(),session=UUID(),id=UUID(),source=image()
        try trace.start(root:root,settings:[:]);trace.capture(source,id:1,session:session,generation:1,stream:"a",fields:[:])
        trace.register(id:id,frame:1,session:session,generation:1,task:1,source:source);trace.taskStarted(id)
        let wait=trace.beginWait(frame:1,task:id,reason:"refresh_interval")
        trace.taskEnded(id,cancelled:false,superseded:false);trace.endWait(wait)
        trace.stop();await trace.waitUntilFinished()
        let records=try rows(root)
        XCTAssertEqual(records.first{$0.event == "task.ended"}?.fields["outcome"],"deferred")
        XCTAssertEqual(records.first{$0.event == "wait.started"}?.task,"task-\(id)")
        XCTAssertEqual(records.first{$0.event == "wait.ended"}?.capture,"capture-1")
    }
    @MainActor func testAllCapturesSurviveWithoutProcessingAndPNGIsExact() async throws {
        let root=folder();defer{try? FileManager.default.removeItem(at:root)}
        let trace=RefreshTrace(),session=UUID(),source=image()
        try trace.start(root:root,settings:["mode":"ocr"])
        for id in 1...4 { trace.capture(source,id:UInt64(id),session:session,generation:1,stream:"a",fields:[:]) }
        trace.stop();await trace.waitUntilFinished()
        let records=try rows(root),captures=records.filter{$0.event=="capture"}
        XCTAssertEqual(captures.count,4)
        XCTAssertEqual(Set(captures.compactMap(\.capture)).count,4)
        for capture in captures {
            let data=try Data(contentsOf:root.appendingPathComponent(capture.fields["image"]!))
            let decoded=CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(data as CFData,nil)!,0,nil)!
            XCTAssertEqual(decoded.width,source.width);XCTAssertEqual(decoded.height,source.height)
            XCTAssertEqual(rgba(decoded),rgba(source))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath:root.appendingPathComponent("index.html").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.appendingPathComponent("incomplete").path))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath:root.path)[.posixPermissions] as? NSNumber)?.intValue,0o700)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath:root.appendingPathComponent("capture-1.png").path)[.posixPermissions] as? NSNumber)?.intValue,0o600)
    }
    @MainActor func testTaskLinkRemainsPinnedAcrossRepeatedFrameNumbers() async throws {
        let root=folder();defer{try? FileManager.default.removeItem(at:root)}
        let trace=RefreshTrace(),source=image(),session=UUID(),a=UUID(),b=UUID()
        try trace.start(root:root,settings:[:])
        trace.capture(source,id:1,session:session,generation:1,stream:"a",fields:[:])
        trace.register(id:a,frame:1,session:session,generation:1,task:1,source:source)
        trace.capture(source,id:1,session:session,generation:2,stream:"b",fields:[:])
        trace.register(id:b,frame:1,session:session,generation:2,task:2,source:source)
        trace.event("result.discarded",id:a,fields:["reason":"old_generation"])
        trace.event("processing.finished",id:a);trace.event("processing.finished",id:b)
        trace.stop();await trace.waitUntilFinished()
        let records=try rows(root)
        XCTAssertEqual(records.first{$0.event=="result.discarded"}?.capture,"capture-1")
        XCTAssertEqual(records.last{$0.event=="processing.finished"}?.capture,"capture-2")
    }
    @MainActor func testStopDrainsOnlyKnownTasksAndRetainsLateDrawing() async throws {
        let root=folder();defer{try? FileManager.default.removeItem(at:root)}
        let trace=RefreshTrace(),source=image(),session=UUID(),id=UUID()
        try trace.start(root:root,settings:[:])
        trace.capture(source,id:1,session:session,generation:1,stream:"a",fields:[:])
        trace.register(id:id,frame:1,session:session,generation:1,task:1,source:source)
        trace.event("ocr.request",id:id)
        trace.stop()
        trace.capture(source,id:2,session:session,generation:1,stream:"a",fields:[:])
        trace.event("processing.finished",id:id)
        trace.event("display.drawn",id:id,fields:["windowVisible":"true"])
        trace.event("display.drawn",id:UUID(),fields:[:])
        await trace.waitUntilFinished()
        let records=try rows(root)
        XCTAssertEqual(records.filter{$0.event=="capture"}.count,1)
        XCTAssertEqual(records.filter{$0.event=="display.drawn"}.count,1)
        XCTAssertFalse(records.contains{$0.event=="processing.incomplete"})
    }
    @MainActor func testHungTaskIsRecordedAsIncompleteWithoutCancellingProductWork() async throws {
        let root=folder();defer{try? FileManager.default.removeItem(at:root)}
        let trace=RefreshTrace(),id=UUID()
        try trace.start(root:root,settings:[:],limits:.init(drainSeconds:0.01))
        trace.register(id:id,frame:1,session:UUID(),generation:1,task:1,source:image())
        trace.event("ocr.request",id:id)
        trace.stop();await trace.waitUntilFinished()
        XCTAssertTrue(try rows(root).contains{$0.event=="processing.incomplete" && $0.task=="task-\(id)"})
    }
    @MainActor func testPendingBudgetStopsWithExplicitOmission() async throws {
        let root=folder();defer{try? FileManager.default.removeItem(at:root)}
        let trace=RefreshTrace()
        try trace.start(root:root,settings:[:],limits:.init(pendingBytes:4096))
        trace.capture(image(),id:1,session:UUID(),generation:1,stream:"a",fields:[:])
        await trace.waitUntilFinished()
        XCTAssertFalse(trace.isRecording)
        XCTAssertTrue(try rows(root).contains{$0.event=="recording.omission" && $0.fields["reason"]=="pending_memory_limit"})
    }
    @MainActor func testDiskBudgetStopsAndKeepsJournalReport() async throws {
        let root=folder();defer{try? FileManager.default.removeItem(at:root)}
        let trace=RefreshTrace()
        try trace.start(root:root,settings:[:],limits:.init(bytes:1024))
        for _ in 0..<10 { trace.event("large",fields:["data":String(repeating:"x",count:2000)]) }
        for _ in 0..<100 where trace.isRecording { try await Task.sleep(for:.milliseconds(10)) }
        if trace.isRecording { trace.stop() }
        await trace.waitUntilFinished()
        XCTAssertNotNil(trace.lastError)
        XCTAssertTrue(try rows(root).contains{$0.event=="recording.omission"})
        XCTAssertTrue(FileManager.default.fileExists(atPath:root.appendingPathComponent("index.html").path))
    }
    @MainActor func testTimerStopsWithoutUserInput() async throws {
        let root=folder();defer{try? FileManager.default.removeItem(at:root)}
        let trace=RefreshTrace()
        try trace.start(root:root,settings:[:],limits:.init(seconds:0.01))
        for _ in 0..<100 where trace.isRecording { try await Task.sleep(for:.milliseconds(10)) }
        await trace.waitUntilFinished()
        XCTAssertTrue(try rows(root).contains{$0.event=="recording.finished" && $0.fields["reason"]=="time_limit"})
    }
    func testCrashRecoveryReadsCompleteJournalRowsAndNeverReprocesses() throws {
        let root=folder();defer{try? FileManager.default.removeItem(at:root)}
        _ = try RefreshTraceStore(root:root,maximumBytes:1024*1024)
        let row=RefreshTraceRow(event:"capture",capture:"capture-1",fields:["frameID":"7","image":"missing.png"])
        let data=try JSONEncoder().encode(row)+Data("\n{truncated".utf8)
        try data.write(to:root.appendingPathComponent("events.jsonl"))
        try RefreshTraceStore.recover(root)
        let manifest=try String(contentsOf:root.appendingPathComponent("manifest.json"),encoding:.utf8)
        XCTAssertTrue(manifest.contains("interrupted"))
        XCTAssertTrue(try String(contentsOf:root.appendingPathComponent("data.js"),encoding:.utf8).contains("missing.png"))
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.appendingPathComponent("incomplete").path))
    }
    @MainActor func testGridObservationIsExactlyTheProductionInput() {
        let detector=ChangeDetector(),source=image();var first:[UInt8]=[],previous:[UInt8]?
        _=detector.analyze(source){current,old in first=current;XCTAssertNil(old)}
        let change=detector.analyze(source){current,old in XCTAssertEqual(current,first);previous=old}
        XCTAssertEqual(previous,first);XCTAssertEqual(first.count,768);XCTAssertEqual(change.changedRatio,0)
    }
    @MainActor func testDocumentTextCannotBecomeHTMLAndSettingsChangesArePreserved() async throws {
        let root=folder();defer{try? FileManager.default.removeItem(at:root)}
        let trace=RefreshTrace(),id=UUID()
        try trace.start(root:root,settings:["mode":"ocr"])
        trace.register(id:id,frame:1,session:UUID(),generation:1,task:1,source:image())
        trace.asset("source.json",id:id,document:.init(["text":"</script><img onerror=alert(1)>"],estimatedBytes:512))
        trace.update(["mode":"ax"]);trace.event("processing.finished",id:id)
        trace.stop();await trace.waitUntilFinished()
        XCTAssertTrue(try rows(root).contains{$0.event=="settings.changed" && $0.fields["mode"]=="ax"})
        XCTAssertFalse(RefreshTraceReport.html.contains("innerHTML"))
        XCTAssertTrue(RefreshTraceReport.html.contains("textContent"))
        XCTAssertTrue(FileManager.default.fileExists(atPath:root.appendingPathComponent("asset-1-data.json").path))
    }
    @MainActor func testOnlyCaptureAndActualCompositeImagesConsumeStorageBudget() async throws {
        let root=folder();defer{try? FileManager.default.removeItem(at:root)}
        let trace=RefreshTrace(),source=image(),id=UUID()
        try trace.start(root:root,settings:[:])
        trace.register(id:id,frame:1,session:UUID(),generation:1,task:1,source:source)
        for name in ["background.png","text.png","debug.png","composite.png"] { trace.asset(name,id:id,image:source) }
        trace.event("processing.finished",id:id);trace.stop();await trace.waitUntilFinished()
        let records=try rows(root)
        XCTAssertEqual(records.filter{$0.event=="asset"}.map{$0.fields["label"]},["composite.png"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil).filter{$0.pathExtension=="png"}.count,2)
    }
    @MainActor func testInactiveRecorderDoesNotCreateFilesOrRetainWork() async throws {
        let trace=RefreshTrace()
        trace.capture(image(),id:1,session:UUID(),generation:1,stream:"a",fields:[:])
        trace.event("unused");trace.stop()
        XCTAssertNil(trace.lastDirectory);XCTAssertFalse(trace.isFinishing)
    }
}
#endif
