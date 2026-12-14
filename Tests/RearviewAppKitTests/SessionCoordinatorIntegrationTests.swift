#if DEBUG
import AppKit
import XCTest
@testable import Rearview
@testable import NotionAXCore

private actor TestGate {
    private var hasStarted = false
    private var isReleased = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func wait() async {
        hasStarted = true
        startWaiter?.resume()
        startWaiter = nil
        guard !isReleased else { return }
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
        }
    }

    func waitUntilStarted() async {
        guard !hasStarted else { return }
        await withCheckedContinuation { continuation in
            startWaiter = continuation
        }
    }

    func release() {
        isReleased = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private enum TestSessionError: Error {
    case captureStart
    case translation
}

private final class TestCaptureProvider: SessionCaptureProvider, @unchecked Sendable {
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var startedSelection: CGRect?
    private(set) var startedTarget: CaptureTarget?
    private let regionLock = NSLock()
    private var updatedRegions: [CGRect] = []
    var regionUpdates: [CGRect] { regionLock.withLock { updatedRegions } }
    var regionGate: TestGate?
    var startGate: TestGate?
    var stopGate: TestGate?
    var startError: Error?
    let stillImage: CGImage?
    private var onFrame: (@Sendable (CGImage, UInt64, UInt64, Double) -> Void)?

    init(startError: Error? = nil, stillImage: CGImage? = nil) {
        self.startError = startError
        self.stillImage = stillImage
    }

    func start(
        displayID: CGDirectDisplayID, screenFrame: CGRect, backingScale: CGFloat,
        selection: CGRect, target: CaptureTarget, policy: CapturePolicy,
        onFrame: @escaping @Sendable (CGImage, UInt64, UInt64, Double) -> Void
    ) async throws {
        startCount += 1
        if let startGate { await startGate.wait() }
        startedSelection = selection
        startedTarget = target
        if let startError { throw startError }
        self.onFrame = onFrame
    }

    func update(policy: CapturePolicy) async throws {}

    func updateRegion(
        selection: CGRect, screenFrame: CGRect, backingScale: CGFloat,
        displayID: CGDirectDisplayID?
    ) async throws {
        regionLock.withLock { updatedRegions.append(selection) }
        if let regionGate { await regionGate.wait() }
    }

    func updateTarget(displayID: CGDirectDisplayID, target: CaptureTarget) async throws {}

    func stop() async {
        stopCount += 1
        if let stopGate { await stopGate.wait() }
        onFrame = nil
    }

    func captureStill() async throws -> (CGImage, UInt64, UInt64, Double)? {
        stillImage.map { ($0, 100, DispatchTime.now().uptimeNanoseconds, 2) }
    }

    func emit(_ image: CGImage, frameID: UInt64, receivedAt: UInt64 = DispatchTime.now().uptimeNanoseconds,
              scale: Double = 2) {
        onFrame?(image, frameID, receivedAt, scale)
    }
}

@MainActor
private final class TestTargetResolver: SessionTargetResolver {
    var error: Error?
    var gate: TestGate?
    private(set) var calls = 0
    var resolution = CaptureTargetResolution(target: .allContent, candidate: nil)

    func applications(for selection: CGRect, on screen: NSScreen) async throws -> [CaptureApplication] {
        []
    }

    func resolveTarget(for selection: CGRect, on screen: NSScreen) async throws -> CaptureTargetResolution {
        calls += 1
        if let gate { await gate.wait() }
        if let error { throw error }
        return resolution
    }
}

private final class TestOCRProvider: SessionOCRProvider, @unchecked Sendable {
    var byContext: (@Sendable (OCRProvider, CGRect?) async throws -> OCRService.RecognitionBatch)?
    var batchForROI: (@Sendable (CGRect?) throws -> OCRService.RecognitionBatch)?
    var regions: [CGRect?] { contextLock.withLock { recordedRegions } }
    private var recordedRegions: [CGRect?] = []
    let batch: OCRService.RecognitionBatch
    let gate: TestGate?
    let gatedWidth: Int?
    private let contextLock = NSLock()
    private var recordedContexts: [OCRRequestContext] = []
    var contexts: [OCRRequestContext] { contextLock.withLock { recordedContexts } }
    func recognize(image: CGImage, mode: OCRMode, regionOfInterest: CGRect?,
        includeRejectedAlternatives: Bool, settings: OCRSettings?, direction: TranslationDirection,
        includesEnglish: Bool, context: OCRRequestContext) async throws -> OCRService.RecognitionBatch {
        contextLock.withLock { recordedContexts.append(context); recordedRegions.append(regionOfInterest) }
        if let byContext { return try await byContext(context.provider, regionOfInterest) }
        return try await recognize(image: image, mode: mode, regionOfInterest: regionOfInterest,
            includeRejectedAlternatives: includeRejectedAlternatives, settings: settings, direction: direction)
    }

    init(batch: OCRService.RecognitionBatch, gate: TestGate? = nil, gatedWidth: Int? = nil) {
        self.batch = batch
        self.gatedWidth = gatedWidth
        self.gate = gate
    }

    func recognize(
        image: CGImage, mode: OCRMode, regionOfInterest: CGRect?,
        includeRejectedAlternatives: Bool, settings: OCRSettings?,
        direction: TranslationDirection
    ) async throws -> OCRService.RecognitionBatch {
        if let gate, gatedWidth == nil || gatedWidth == image.width { await gate.wait() }
        return try batchForROI?(regionOfInterest) ?? batch
    }
}

private actor TestAXProvider: SessionAXProvider {
    var requestID:UUID?
    var calls = 0
    var lastRequest: AXExtractionRequest?
    var requests: [AXExtractionRequest] = []
    var commits: [UUID] = []
    func commitCollection(requestID:UUID) async { commits.append(requestID) }
    let gate: TestGate?
    let failure: AXExtractionError?
    let snapshot: AXExtractionSnapshot?
    let images: Bool
    let imageCount: Int
    let gatedCall: Int?
    let lineFailures: AXLineFailureDiagnostics?
    init(gate: TestGate? = nil, failure: AXExtractionError? = nil, snapshot: AXExtractionSnapshot? = nil, images: Bool = false, imageCount: Int = 1, gatedCall: Int? = nil, lineFailures: AXLineFailureDiagnostics? = nil) {
        self.gate = gate; self.failure = failure; self.snapshot = snapshot; self.images = images; self.imageCount = imageCount; self.gatedCall = gatedCall; self.lineFailures = lineFailures
    }
    func collect(_ request: AXExtractionRequest) async throws -> AXExtractionSnapshot {
        calls += 1
        requests.append(request)
        lastRequest = request
        requestID=request.diagnosticRequestID
        if let gate, gatedCall == nil || gatedCall == calls { await gate.wait() }
        if let failure { throw failure }
        // Intentionally ignores cancellation to test stale-result rejection.
        if images {
            let r=request.selectionRegion
            let regions: [[String:Any]] = (0..<imageCount).map { n in
                let box: [String:Double] = ["x":r.minX+10,"y":r.minY+10,"width":r.width/Double(n+2),"height":r.height/2]
                return ["node":99+n,"status":"selected","box":box,"displayBoxes":[box]]
            }
            var paragraphs = snapshot.map { (try! JSONSerialization.jsonObject(with:$0.paragraphs) as! [String:Any])["units"] as! [[String:Any]] } ?? []
            for index in paragraphs.indices {
                let box: [String:Double] = ["x":r.minX+10,"y":r.minY+10,"width":100,"height":20]
                paragraphs[index]["box"] = box
                if var lines = paragraphs[index]["lineRanges"] as? [[String:Any]] {
                    for line in lines.indices { lines[line]["box"] = box }
                    paragraphs[index]["lineRanges"] = lines
                }
            }
            return try AXExtractionSnapshot(nodes:[],selected:[],paragraphs:paragraphs,metadata:["status":"complete","selectionRegion":["x":r.minX,"y":r.minY,"width":r.width,"height":r.height],"imageRegions":regions])
        }
        if let snapshot { return snapshot }
        return try AXExtractionSnapshot(nodes:[],selected:[],paragraphs:[],metadata:["status":"partial","reason":"injected_limit"])
    }
    func diagnosticSnapshot() async -> AXCollectionDiagnostics? { .init(fields:["requestID":requestID?.uuidString ?? "unknown","stage":"injected-collection","accessibilityTrusted":"true"],queryResults:["AXChildren:-25204":1],lineFailures:lineFailures) }
    func endSession() async {}
}

private actor PreviewAXProvider: SessionAXProvider {
    private var step = 0
    let after: [Int]
    let dy: Int
    let labels: [Int: String]
    init(dy: Int, after: [Int], labels: [Int: String] = [:]) {
        self.dy = dy
        self.after = after
        self.labels = labels
    }
    func collect(_ request: AXExtractionRequest) async throws -> AXExtractionSnapshot {
        defer { step += 1 }
        return try PreviewTestPage.snapshot(dy: step == 0 ? 0 : dy, selection: request.selectionRegion,
                                            rows: step == 0 ? [0, 1, 2, 3] : after,
                                            labels: step == 0 ? [:] : labels)
    }
    func endSession() async {}
}

private actor ReadAheadAXProvider: SessionAXProvider {
    func collect(_ request: AXExtractionRequest) async throws -> AXExtractionSnapshot {
        remaining = 2
        return try AXExtractionSnapshot(nodes: [], selected: [], paragraphs: [],
                                        metadata: ["status": "complete", "prefetchCandidateCount": remaining])
    }
    private var remaining = 0
    func nextPrefetchSource(requestID: UUID) async throws -> String? {
        guard remaining > 0 else { return nil }
        remaining -= 1
        return ""
    }
    func endSession() async {}
}

private actor RetentionAXProvider: SessionAXProvider {
    var phase=0
    func endSession() async {}
    func collect(_ request:AXExtractionRequest) async throws -> AXExtractionSnapshot {
        phase += 1
        let r=request.selectionRegion
        func rect(_ b:CGRect)->[String:Double] { ["x":b.minX,"y":b.minY,"width":b.width,"height":b.height] }
        let box=rect(CGRect(x:r.minX+10,y:r.minY+10,width:150,height:20))
        let body=phase == 1 || phase == 4
        let panels=(phase == 3 ? [CGRect(x:r.minX+20,y:r.minY,width:20,height:100),CGRect(x:r.minX+70,y:r.minY,width:20,height:100)] : [CGRect(x:r.minX+20,y:r.minY,width:20,height:100)])
        return try AXExtractionSnapshot(nodes:body ? [["id":1,"role":"AXStaticText","value":"日本語","title":"","frame":box]]:[],selected:[],paragraphs:body ? [["node":1,"text":"日本語","box":box,"lineSourceText":"日本語","lineRangeStatus":"complete_unverified","members":[1],"lineRanges":[["text":"日本語","rangeStart":0,"rangeLength":3,"box":box]],"isCodeBlock":false,"protectNonSourceText":false]]:[],metadata:["status":"complete","selectionRegion":rect(r),"documentSurfaces":[["node":0,"url":"https://example.test/page","frame":rect(request.windowFrame),"bodyNodes":body ? [1]:[],"dialogBoxes":body ? []:panels.map(rect)]]])
    }
}

@MainActor
private final class TestTranslationProvider: SessionTranslationProvider {
    var translations: [String: String]
    var gate: TestGate?
    var gatedSources: Set<String>?
    var sourceGates: [String: TestGate] = [:]
    var failingSources: Set<String>
    private(set) var calls: [String] = []
    var options: [TranslationRequestOptions] = []

    init(
        translations: [String: String], gate: TestGate? = nil,
        failingSources: Set<String> = []
    ) {
        self.translations = translations
        self.gate = gate
        self.failingSources = failingSources
    }

    func setDirection(_ direction: TranslationDirection) {}

    func setProtectsNonSourceText(_ enabled: Bool) {}

    func translate(_ source: String, options: TranslationRequestOptions) async throws -> String {
        self.options.append(options)
        return try await translate(source)
    }

    func translate(_ source: String) async throws -> String {
        calls.append(source)
        if let pending = sourceGates[source] { await pending.wait() }
        if let gate, gatedSources == nil || gatedSources!.contains(source) { await gate.wait() }
        if failingSources.contains(source) { throw TestSessionError.translation }
        return translations[source] ?? source
    }
}

@MainActor
private final class TestOutputSink: SessionOutputSink {
    private(set) var frames: [MirrorFrame] = []
    private(set) var statuses: [MirrorProcessingStatus] = []
    private(set) var cancellationCount = 0
    var onDisplay: ((MirrorFrame) -> Void)?

    func display(_ frame: MirrorFrame) {
        frames.append(frame)
        onDisplay?(frame)
    }
    func showProcessingStatus(_ status: MirrorProcessingStatus, frameID: UInt64) {
        statuses.append(status)
    }
    func cancelProcessingStatus() { cancellationCount += 1 }
}

@MainActor
final class SessionCoordinatorIntegrationTests: XCTestCase {
    private var coordinatorsUnderTest: [SessionCoordinator] = []
    private var previousDirection: TranslationDirection = .japaneseToKorean

    override func setUp() async throws {
        try await super.setUp()
        previousDirection = TranslationDirection.load()
        TranslationDirection.japaneseToKorean.save()
    }

    override func tearDown() async throws {
        previousDirection.save()
        for coordinator in coordinatorsUnderTest.reversed() {
            await coordinator.stop()
        }
        for coordinator in coordinatorsUnderTest { coordinator.disposeOutputWindows() }
        coordinatorsUnderTest.removeAll()
        try await super.tearDown()
    }

#if !LST_EXCLUDE_DEBUG_FEATURES
    /// Opt in with a local trace and verified still intervals. Use captured
    /// paragraphs, translations and timing without calling a live service.
    func testRecordedAXStillIntervalsPreservePaint() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["REARVIEW_STILL_TRACE"], let ranges = env["REARVIEW_STILL_RANGES"] else {
            throw XCTSkip("Requires a trace and capture key intervals, e.g. 3-15,22-40")
        }
        let root = URL(fileURLWithPath: path)
        let events = try Data(contentsOf: root.appendingPathComponent("events.jsonl")).split(separator: 10).map {
            try JSONDecoder().decode(RefreshTraceRow.self, from: Data($0))
        }
        let byCapture = Dictionary(grouping: events, by: { $0.capture ?? "" })
        let defaults = UserDefaults.standard
        let keys = [AXPartialPreference.key, AXCoordinateCorrection.enabledKey, RefreshMode.defaultsKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        defaults.set(true, forKey: AXPartialPreference.key)
        defaults.set(false, forKey: AXCoordinateCorrection.enabledKey)
        let (screen, _) = try makeScreenAndSelection()
        let target = CaptureTarget.application(CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier,
            bundleIdentifier: "notion.id", name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame))
        let parts = ranges.split(separator: ",")
        XCTAssertFalse(parts.isEmpty)
        for part in parts {
            let bounds = part.split(separator: "-").compactMap { Int($0) }
            guard bounds.count == 2, bounds[1] > bounds[0] else { return XCTFail("Invalid capture interval") }
            let first = try XCTUnwrap(byCapture["capture-\(bounds[0])"])
            let task = try XCTUnwrap(first.last { $0.event == "asset" && $0.fields["label"] == "ax-translations.json" }?.task)
            func asset(_ name: String) throws -> Data {
                let file = try XCTUnwrap(first.last {
                    $0.task == task && $0.event == "asset" && $0.fields["label"] == name
                }?.fields["file"])
                return try Data(contentsOf: root.appendingPathComponent(file))
            }
            let snapshot = try AXExtractionSnapshot(nodes: asset("ax-nodes.json"), selected: asset("ax-selected.json"),
                paragraphs: asset("ax-paragraphs.json"), metadata: asset("ax-metadata.json"))
            let translations = try XCTUnwrap(JSONSerialization.jsonObject(with: asset("ax-translations.json")) as? [[String:Any]])
            var savedResults: [String:String] = [:]
            for entry in translations where entry["status"] as? String == "translated" {
                if let source = entry["source"] as? String { savedResults[source] = entry["translation"] as? String }
            }
            XCTAssertFalse(savedResults.isEmpty)
            let capture = TestCaptureProvider(), output = TestOutputSink(), ax = TestAXProvider(snapshot: snapshot)
            let broker = TestTranslationProvider(translations: savedResults)
            let coordinator = SessionCoordinator(broker: broker, capture: capture, targetResolver: TestTargetResolver(),
                ocr: TestOCRProvider(batch: makeBatch(lines: [])), ax: ax, outputSink: output, createsOutputWindow: false,
                initialTextExtractionMode: .ax)
            coordinatorsUnderTest.append(coordinator)
            let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot.metadata) as? [String:Any])
            let region = try XCTUnwrap(metadata["selectionRegion"] as? [String:Double])
            let selection = try CGRect(x: XCTUnwrap(region["x"]), y: XCTUnwrap(region["y"]),
                                       width: XCTUnwrap(region["width"]), height: XCTUnwrap(region["height"]))
            try await coordinator.start(screen: screen, selection: selection, mirrorUpdateStyle: .progressive, captureTarget: target)
            coordinator.setRefreshMode(.automatic)
            coordinator.setPaused(false)
            var start = ContinuousClock.now, reference: UInt64 = 0
            var submissions = 0, requests = 0, paint = 0
            for index in bounds[0]...bounds[1] {
                let rows = try XCTUnwrap(byCapture["capture-\(index)"])
                let fields = try XCTUnwrap(rows.first { $0.event == "capture" }?.fields)
                let received = try XCTUnwrap(rows.first { $0.event == "capture.received" }?.fields["receivedAt"].flatMap(UInt64.init))
                let url = try root.appendingPathComponent(XCTUnwrap(fields["image"]))
                let src = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
                let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately:true] as CFDictionary))
                let scale = try XCTUnwrap(fields["scale"].flatMap(Double.init))
                if index == bounds[0] {
                    capture.emit(image, frameID: UInt64(index), scale: scale)
                    try await waitFor { coordinator.latestAXTranslation != nil && coordinator.automaticOCRSettled }
                    paint = output.frames.last?.axPaintCount ?? 0
                    XCTAssertGreaterThan(paint, 0)
                    requests = broker.calls.count
                    submissions = output.frames.count
                    reference = received
                    start = .now
                    continue
                }
                guard received >= reference else { return XCTFail("Capture timing out of order") }
                try await Task.sleep(until: start + .nanoseconds(received - reference), clock: .continuous)
                capture.emit(image, frameID: UInt64(index), scale: scale)
                try await waitFor { coordinator.diagnostics.events.contains {
                    $0.name == "change.analyzed" && $0.fields["frameID"] == String(index)
                } }
            }
            let calls = await ax.calls
            let events = coordinator.diagnostics.events
            let holds = events.filter { $0.name == "change.analyzed" && $0.fields["reason"]?.hasPrefix("caret_") == true }
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(broker.calls.count, requests)
            XCTAssertEqual(output.frames.count, submissions)
            XCTAssertEqual(output.frames.last?.axPaintCount, paint)
            XCTAssertFalse(events.contains { $0.name == "ax.settle.armed" })
            print("Still interval \(part): paint=\(paint), caret decisions=\(holds.count), additional collections=\(calls-1), translations=\(broker.calls.count-requests), submissions=\(output.frames.count-submissions)")
            await coordinator.stop()
        }
    }

    func testNormalSessionStartupDoesNotWaitForTraceFinalization() async throws {
        let trace=RefreshTrace.shared,root=FileManager.default.temporaryDirectory.appendingPathComponent("TraceSession-\(UUID())")
        defer { try? FileManager.default.removeItem(at:root) }
        let (screen,selection)=try makeScreenAndSelection(),id=UUID()
        try trace.start(root:root,settings:[:],limits:.init(drainSeconds:60))
        trace.register(id:id,frame:1,session:UUID(),generation:1,task:1,source:makeImage(gray:255))
        trace.event("ocr.request",id:id);trace.stop()
        let coordinator=makeHeadlessCoordinator(capture:TestCaptureProvider())
        try await coordinator.start(screen:screen,selection:selection)
        XCTAssertTrue(trace.isFinishing,"Normal startup must not wait for the unrelated trace drain")
        trace.event("processing.finished",id:id)
        await trace.waitUntilFinished()
    }
#endif
    func testAXPartialAutomaticRefreshCommitsBaselineAndSettlesWithFullCollection() async throws {
        try await verifyAXPartialSettle(correction: false)
    }

    func testAXYomiRunsForChangesAndManualRefreshButNotInitialOrSettledFrames() async throws {
        try await verifyAXPartialSettle(correction: true)
    }

    func testRepeatedPartialSnapshotsPartialSettle() async throws {
        try await verifyAXPartialSettle(correction: false, status: .partial)
    }

    private func verifyAXPartialSettle(correction: Bool, status: AXCollectionStatus = .complete) async throws {
        let defaults = UserDefaults.standard
        let key = AXCoordinateCorrection.enabledKey
        let saved = defaults.object(forKey: key)
        defer { if let saved { defaults.set(saved, forKey: key) } else { defaults.removeObject(forKey: key) } }
        defaults.set(correction, forKey: key)
        let context=try XCTUnwrap(CGContext(data:nil,width:320,height:240,bitsPerComponent:8,bytesPerRow:320,
            space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray:40.0/255,alpha:1);context.fill(CGRect(x:0,y:0,width:320,height:240))
        context.setFillColor(gray:1,alpha:1);context.fill(CGRect(x:140,y:100,width:32,height:32))
        let changed=try XCTUnwrap(context.makeImage())
        let snapshot=try AXExtractionSnapshot(nodes:[],selected:[],paragraphs:[],metadata:["status":status.rawValue])
        let ax=TestAXProvider(snapshot:snapshot), capture=TestCaptureProvider(stillImage:changed), output=TestOutputSink()
        let ocr=TestOCRProvider(batch:makeBatch(lines:[]))
        let coordinator=SessionCoordinator(broker:TestTranslationProvider(translations:[:]),capture:capture,
            targetResolver:TestTargetResolver(),ocr:ocr,ax:ax,outputSink:output,createsOutputWindow:false,translatesAXParagraphs:false)
        coordinatorsUnderTest.append(coordinator)
        let (screen,selection)=try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(
            CaptureApplication(processID:ProcessInfo.processInfo.processIdentifier,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
        await coordinator.setCapturePolicy(CapturePolicy(targetFPS:30,axRefreshIntervalMilliseconds:250,axPartialIntervalMilliseconds:100,axSettleMilliseconds:400))
        coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
        let first=expectation(description:"baseline committed"), second=expectation(description:"partial committed"), settled=expectation(description:"full settled")
        var seenSecond=false
        coordinator.onAXExtraction = { _,_,id in
            if id == 1 { first.fulfill() }
            if id == 2 || id == 100 {
                if seenSecond { settled.fulfill() } else { seenSecond=true;second.fulfill() }
            }
        }
        capture.emit(makeImage(width:320,height:240,gray:40),frameID:1)
        await fulfillment(of:[first],timeout:2)
        try await Task.sleep(for:.milliseconds(120))
        capture.emit(changed,frameID:2)
        await fulfillment(of:[second],timeout:2)
        await fulfillment(of:[settled],timeout:2)
        let requests=await ax.requests
        if requests.count < 3 {
            for event in coordinator.diagnosticSnapshot().events where event.name.hasPrefix("ax.") || event.name == "change.analyzed" { print(event.name,event.fields) }
            XCTFail("Expected partial and settled requests, got \(requests.count)"); return
        }
        XCTAssertNil(requests[0].partialReference)
        XCTAssertEqual(requests[1].partialReference,requests[0].diagnosticRequestID)
        XCTAssertFalse(requests[1].changedRegions.isEmpty)
        XCTAssertTrue(requests[1].changedRegions.allSatisfy { requests[1].selectionRegion.contains($0) })
        XCTAssertNil(requests[2].partialReference,"Stable refresh must not reuse native reads")
        XCTAssertFalse(requests[0].trackGeometryObservations, "The first capture has no motion reference")
        XCTAssertEqual(requests[1].trackGeometryObservations, correction)
        XCTAssertFalse(requests[2].trackGeometryObservations, "Stable refresh must not request Yomi timing observations")
        let aligned = coordinator.diagnosticSnapshot().events.filter { $0.name == "ax.yomi_alignment" }
        XCTAssertEqual(aligned.compactMap { $0.fields["processingFrameID"] }, correction ? ["2"] : [])
        XCTAssertTrue(ocr.regions.isEmpty)
        let deadline=ContinuousClock.now + .seconds(1)
        while await ax.commits.count < 3, ContinuousClock.now < deadline { try await Task.sleep(for:.milliseconds(10)) }
        let commits=await ax.commits
        XCTAssertEqual(commits.count,3)
        let manual=expectation(description:"manual full")
        coordinator.onAXExtraction = { [weak coordinator] _,_,_ in
            XCTAssertEqual(coordinator?.translateImmediately(), false,
                           "A callback before task cleanup cannot start another manual capture")
            manual.fulfill()
        }
        while !coordinator.automaticOCRSettled, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(coordinator.translateImmediately())
        await fulfillment(of:[manual],timeout:2)
        let last=await ax.lastRequest
        XCTAssertNil(last?.partialReference,"Manual refresh must collect the whole tree")
        XCTAssertEqual(last?.trackGeometryObservations, correction)
        if correction {
            XCTAssertEqual(coordinator.diagnosticSnapshot().events.filter { $0.name == "ax.yomi_alignment" }.count, 2)
        }
    }

    func testAXScrollReuseFollowsCommittedFramesAndSettlesWithFullCollection() async throws {
        try await verifyAXScrollReuse(enabled:true, correction:true)
    }
    func testAXScrollReuseDisabledDoesNotProjectCachedResults() async throws {
        try await verifyAXScrollReuse(enabled:false)
    }
    func testRepeatedPartialSnapshotsScrollReuse() async throws {
        try await verifyAXScrollReuse(enabled: true, status: .partial)
    }

    private func verifyAXScrollReuse(enabled:Bool, correction: Bool = false, status: AXCollectionStatus = .complete) async throws {
        let defaults=UserDefaults.standard
        let keys=[AXPartialPreference.key,AXScrollPreference.key,AXCoordinateCorrection.enabledKey,"axScrollPreviewEnabled"]
        let saved=keys.map { defaults.object(forKey:$0) }
        defer { for (key,value) in zip(keys,saved) { defaults.set(value,forKey:key) } }
        defaults.set(true,forKey:AXPartialPreference.key);defaults.set(enabled,forKey:AXScrollPreference.key)
        defaults.set(correction,forKey:AXCoordinateCorrection.enabledKey);defaults.set(false,forKey:"axScrollPreviewEnabled")
        func image(_ shift:Int) throws -> CGImage {
            let context=try XCTUnwrap(CGContext(data:nil,width:320,height:480,bitsPerComponent:8,bytesPerRow:320,
                space:CGColorSpaceCreateDeviceGray(),bitmapInfo:0))
            context.setFillColor(gray:1,alpha:1);context.fill(CGRect(x:0,y:0,width:320,height:480))
            for index in 0..<37 {
                context.setFillColor(gray:CGFloat(index%5)/10,alpha:1)
                context.fill(CGRect(x:(index*23)%110,y:index*13+(index*index)%11-shift,width:164+index%27,height:4+index%3))
            }
            return try XCTUnwrap(context.makeImage())
        }
        let final=try image(26)
        let ax=TestAXProvider(snapshot:try AXExtractionSnapshot(nodes:[],selected:[],paragraphs:[],metadata:["status":status.rawValue]))
        let capture=TestCaptureProvider(stillImage:final),ocr=TestOCRProvider(batch:makeBatch(lines:[]))
        let coordinator=SessionCoordinator(broker:TestTranslationProvider(translations:[:]),capture:capture,targetResolver:TestTargetResolver(),
            ocr:ocr,ax:ax,outputSink:TestOutputSink(),createsOutputWindow:false,translatesAXParagraphs:false)
        coordinatorsUnderTest.append(coordinator)
        let (screen,selection)=try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(
            CaptureApplication(processID:ProcessInfo.processInfo.processIdentifier,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
        await coordinator.setCapturePolicy(CapturePolicy(axRefreshIntervalMilliseconds:250,axPartialIntervalMilliseconds:0,axSettleMilliseconds:700))
        coordinator.setRefreshMode(.automatic);coordinator.setPaused(false)
        for (id,shift) in [(1,0),(2,13),(3,26)] {
            let delivered=expectation(description:"frame \(id)")
            coordinator.onAXExtraction={ _,_,frameID in if frameID == UInt64(id) { delivered.fulfill() } }
            capture.emit(try image(shift),frameID:UInt64(id))
            await fulfillment(of:[delivered],timeout:2)
            let deadline=ContinuousClock.now + .seconds(1)
            while await ax.commits.count < id,ContinuousClock.now < deadline { try await Task.sleep(for:.milliseconds(5)) }
        }
        let requests=await ax.requests
        XCTAssertEqual(requests.count,3)
        XCTAssertEqual(requests.map(\.trackGeometryObservations), [false, correction, correction])
        XCTAssertNil(requests[0].partialReference)
        for index in 1...2 {
            if enabled {
                XCTAssertEqual(requests[index].partialReference,requests[index-1].diagnosticRequestID)
                XCTAssertNotNil(requests[index].scrollReuse)
            } else {
                // The coarse trigger may classify this as a general change;
                // ordinary partial updates remain allowed, but never shift reads.
                XCTAssertNil(requests[index].scrollReuse)
            }
        }
        let settled=expectation(description:"full settled")
        coordinator.onAXExtraction={ _,_,_ in settled.fulfill() }
        await fulfillment(of:[settled],timeout:3)
        let last=await ax.lastRequest
        XCTAssertNil(last?.partialReference);XCTAssertNil(last?.scrollReuse)
        XCTAssertEqual(last?.trackGeometryObservations, false)
        XCTAssertTrue(ocr.regions.isEmpty)
    }

    func testAXZeroPartialIntervalRunsBeforeFullDeadline() async throws {
        let context=try XCTUnwrap(CGContext(data:nil,width:320,height:240,bitsPerComponent:8,bytesPerRow:320,
            space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray:40.0/255,alpha:1);context.fill(CGRect(x:0,y:0,width:320,height:240))
        context.setFillColor(gray:1,alpha:1);context.fill(CGRect(x:140,y:100,width:32,height:32))
        let changed=try XCTUnwrap(context.makeImage())
        let snapshot=try AXExtractionSnapshot(nodes:[],selected:[],paragraphs:[],metadata:["status":"complete"])
        let ax=TestAXProvider(snapshot:snapshot), capture=TestCaptureProvider(stillImage:changed), output=TestOutputSink()
        let ocr=TestOCRProvider(batch:makeBatch(lines:[]))
        let coordinator=SessionCoordinator(broker:TestTranslationProvider(translations:[:]),capture:capture,
            targetResolver:TestTargetResolver(),ocr:ocr,ax:ax,outputSink:output,createsOutputWindow:false,translatesAXParagraphs:false)
        coordinatorsUnderTest.append(coordinator)
        let (screen,selection)=try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(
            CaptureApplication(processID:ProcessInfo.processInfo.processIdentifier,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
        await coordinator.setCapturePolicy(CapturePolicy(targetFPS:30,axRefreshIntervalMilliseconds:250,axPartialIntervalMilliseconds:0,axSettleMilliseconds:400))
        coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
        let first=expectation(description:"baseline committed"), second=expectation(description:"partial committed"), settled=expectation(description:"full settled")
        var seenSecond=false
        coordinator.onAXExtraction = { _,_,id in
            if id == 1 { first.fulfill() }
            if id == 2 || id == 100 {
                if seenSecond { settled.fulfill() } else { seenSecond=true;second.fulfill() }
            }
        }
        capture.emit(makeImage(width:320,height:240,gray:40),frameID:1)
        await fulfillment(of:[first],timeout:2)
        try await Task.sleep(for:.milliseconds(20))
        capture.emit(changed,frameID:2)
        await fulfillment(of:[second],timeout:2)
        await fulfillment(of:[settled],timeout:2)
        let requests=await ax.requests
        if requests.count < 3 {
            for event in coordinator.diagnosticSnapshot().events where event.name.hasPrefix("ax.") || event.name == "change.analyzed" { print(event.name,event.fields) }
            XCTFail("Expected partial and settled requests, got \(requests.count)"); return
        }
        XCTAssertNil(requests[0].partialReference)
        XCTAssertEqual(requests[1].partialReference,requests[0].diagnosticRequestID)
        XCTAssertFalse(requests[1].changedRegions.isEmpty)
        XCTAssertTrue(requests[1].changedRegions.allSatisfy { requests[1].selectionRegion.contains($0) })
        XCTAssertNil(requests[2].partialReference,"Stable refresh must not reuse native reads")
        XCTAssertTrue(ocr.regions.isEmpty)
        let deadline=ContinuousClock.now + .seconds(1)
        while await ax.commits.count < 3, ContinuousClock.now < deadline { try await Task.sleep(for:.milliseconds(10)) }
        let commits=await ax.commits
        XCTAssertEqual(commits.count,3)
        let manual=expectation(description:"manual full")
        coordinator.onAXExtraction = { _,_,_ in manual.fulfill() }
        coordinator.translateImmediately()
        await fulfillment(of:[manual],timeout:2)
        let last=await ax.lastRequest
        XCTAssertNil(last?.partialReference,"Manual refresh must collect the whole tree")
    }

    func testAXPublishesPartialSnapshotWithoutOCRorTranslation() async throws {
        let capture = TestCaptureProvider(), output = TestOutputSink(), ax = TestAXProvider()
        let ocrGate = TestGate()
        let translator = TestTranslationProvider(translations:[:])
        let coordinator = SessionCoordinator(broker:translator,capture:capture,targetResolver:TestTargetResolver(),
            ocr:TestOCRProvider(batch:makeBatch(lines:[]),gate:ocrGate),ax:ax,outputSink:output,createsOutputWindow:false,translatesAXParagraphs:false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(
            CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
        coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
        coordinator.onFailure = { failure in XCTFail("Partial collection must not toast: \(failure)") }
        let done = expectation(description:"AX result")
        coordinator.onAXExtraction = { _, _, _ in done.fulfill() }
        capture.emit(makeImage(gray:40),frameID:1)
        await fulfillment(of:[done],timeout:2)
        let calls = await ax.calls
        XCTAssertEqual(calls,1)
        XCTAssertNotNil(coordinator.latestAXSnapshot)
        XCTAssertEqual(coordinator.latestAXFrame?.frameID,1)
        XCTAssertEqual(output.frames.last?.translatedItems.count,0)
        XCTAssertTrue(translator.calls.isEmpty)
        XCTAssertTrue(output.statuses.contains(.axCompleted(translationFailures:0,imageFailures:0,extractionIncomplete:true)))
        let diagnostic=coordinator.diagnosticSnapshot()
        XCTAssertTrue(diagnostic.frames.contains { $0.summary["status"]=="partial" && $0.documents["ax-paragraphs.json"] != nil })
    }

    func testDuplicateAXParagraphFailsSafelyAndExportsEvidence() async throws {
        let original = try translatedAXFixture(complete:true)
        let raw = try JSONSerialization.jsonObject(with:original.paragraphs) as! [String:Any]
        let unit = (raw["units"] as! [[String:Any]])[0]
        let snapshot = try AXExtractionSnapshot(nodes:[],selected:[],paragraphs:[unit,unit],metadata:["status":"complete"])
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let translator = TestTranslationProvider(translations:[:])
        let coordinator = SessionCoordinator(broker:translator,capture:capture,targetResolver:TestTargetResolver(),
            ocr:TestOCRProvider(batch:makeBatch(lines:[])),ax:TestAXProvider(snapshot:snapshot),
            outputSink:output,createsOutputWindow:false)
        coordinatorsUnderTest.append(coordinator)
        let (screen,selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(
            CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
        coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
        let done = expectation(description:"safe failure")
        coordinator.onAXExtraction = { _,_,_ in XCTFail("Invalid snapshot must not be published") }
        coordinator.onAXExtractionError = { error in
            XCTAssertTrue(error is AXSnapshotIdentityFailure)
            done.fulfill()
        }
        capture.emit(makeImage(gray:40),frameID:1)
        await fulfillment(of:[done],timeout:2)
        XCTAssertTrue(translator.calls.isEmpty)
        XCTAssertTrue(output.frames.isEmpty)
        XCTAssertTrue(output.statuses.contains { $0.isFailure })
        XCTAssertNil(coordinator.latestAXSnapshot)
        let diagnostic = coordinator.diagnosticSnapshot()
        let failed = try XCTUnwrap(diagnostic.frames.first { $0.id == diagnostic.failed })
        let document = try XCTUnwrap(failed.documents["ax-identity-conflict.json"])
        let evidence = try JSONDecoder().decode(AXSnapshotIdentityFailure.self,from:document.encode())
        XCTAssertEqual(evidence.collisions.first?.id,10)
        XCTAssertEqual(evidence.collisions.first?.indices,[0,1])
        XCTAssertNotNil(failed.documents["ax-paragraphs.json"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        _ = try DiagnosticBundleWriter.writeFolder(diagnostic,options:.init(includesContent:false),to:root)
        let manifest = try String(contentsOf:root.appendingPathComponent("manifest.json"),encoding:.utf8)
        XCTAssertTrue(manifest.contains("identityCollisionCount"))
        let contentRoot = root.appendingPathComponent("with-content")
        _ = try DiagnosticBundleWriter.writeFolder(diagnostic,options:.init(includesContent:true),to:contentRoot)
        let exported = contentRoot.appendingPathComponent(failed.id.uuidString).appendingPathComponent("ax-identity-conflict.json")
        XCTAssertEqual(try JSONDecoder().decode(AXSnapshotIdentityFailure.self,from:Data(contentsOf:exported)).collisions.first?.indices,[0,1])
    }

    func testLineFailureEvidenceSurvivesSessionContentExcludedExport() async throws {
        let capture=TestCaptureProvider()
        var failures=AXLineFailureDiagnostics()
        failures.finalAttempt=2;failures.total=1
        failures.aggregates=["attempt.1.reason.nonpositive":1]
        failures.samples=[["attempt":"1","scope":"1","reason":"nonpositive","path":"single",
            "textKind":"newlines","rangeStart":"2","rangeLength":"1","discoveryComplete":"false"]]
        let ax=TestAXProvider(lineFailures:failures)
        let coordinator=SessionCoordinator(broker:TestTranslationProvider(translations:[:]),capture:capture,
            targetResolver:TestTargetResolver(),ocr:TestOCRProvider(batch:makeBatch(lines:[])),ax:ax,
            outputSink:TestOutputSink(),createsOutputWindow:false,translatesAXParagraphs:false)
        coordinatorsUnderTest.append(coordinator)
        let (screen,selection)=try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(
            CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
        coordinator.setRefreshMode(.automatic);coordinator.setPaused(false)
        let done=expectation(description:"diagnosed frame")
        coordinator.onAXExtraction={ _,_,_ in done.fulfill() }
        capture.emit(makeImage(gray:40),frameID:1)
        await fulfillment(of:[done],timeout:2)
        let snapshot=coordinator.diagnosticSnapshot()
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        _=try DiagnosticBundleWriter.writeFolder(snapshot,options:.init(includesContent:false),to:root)
        let decoder=JSONDecoder();decoder.dateDecodingStrategy = .iso8601
        let performance=try decoder.decode(DiagnosticPerformance.self,from:Data(contentsOf:root.appendingPathComponent("performance.json")))
        let sample=try XCTUnwrap(performance.records.first { $0.name=="ax.line_failure" })
        XCTAssertEqual(sample.fields["textKind"],"newlines")
        XCTAssertEqual(sample.fields["attempt"],"1")
        let summary=try XCTUnwrap(performance.records.first { $0.name=="ax.line_failures" })
        XCTAssertEqual(summary.fields["finalAttempt"],"2")
        XCTAssertEqual(summary.fields["requestID"],sample.fields["requestID"])
    }

    private func translatedAXFixture(complete: Bool = false) throws -> AXExtractionSnapshot {
        try AXExtractionSnapshot(nodes:[],selected:[],paragraphs:[
            ["node":10,"text":"日本語 English 👩‍💻","box":["x":0,"y":0,"width":100,"height":20],
             "lineSourceText":"日本語 English 👩‍💻","lineRangeStatus":"complete_unverified","members":[11],"lineRanges":[],"isCodeBlock":false,"protectNonSourceText":false]],
            metadata: complete ? ["status": "complete"] : ["status": "partial", "reason": "injected_line_failure"])
    }

    func testAXTranslationRetainsPartialExtractionAndOriginalFrame() async throws {
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let broker = TestTranslationProvider(translations:["日本語 English 👩‍💻":"번역 결과"])
        let coordinator = SessionCoordinator(broker:broker,capture:capture,targetResolver:TestTargetResolver(),
            ocr:TestOCRProvider(batch:makeBatch(lines:[]),gate:TestGate()),
            ax:TestAXProvider(snapshot:try translatedAXFixture()),outputSink:output,createsOutputWindow:false,
            initialTranslationDirection:.japaneseToKorean)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(
            CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
        coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
        let done = expectation(description:"AX translated")
        coordinator.onAXTranslation = { value in
            XCTAssertEqual(value.frame.frameID,1)
            XCTAssertEqual(value.frame.snapshot.status,.partial)
            XCTAssertEqual(value.entries.first?.translation,"번역 결과")
            XCTAssertEqual(value.entries.first?.node,10)
            done.fulfill()
        }
        capture.emit(makeImage(gray:40),frameID:1)
        await fulfillment(of:[done],timeout:2)
        XCTAssertEqual(output.frames.last?.translatedItems.count,0)
        XCTAssertEqual(coordinator.latestAXTranslation?.frame.frameID,1)
        XCTAssertNotNil(output.frames.last?.axArtwork)
        XCTAssertEqual(coordinator.latestAXRenderedFrame?.frameID,1)
        XCTAssertTrue(output.statuses.contains(.axCompleted(translationFailures:0,imageFailures:0,extractionIncomplete:true)))
    }

    func testReadAheadShowsCandidateProgressAndHidesWhenFinished() async throws {
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]), capture: capture,
            targetResolver: TestTargetResolver(), ocr: TestOCRProvider(batch: makeBatch(lines: [])),
            ax: ReadAheadAXProvider(), outputSink: output, createsOutputWindow: false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen: screen, selection: selection, captureTarget: .application(
            CaptureApplication(processID: 123, bundleIdentifier: "notion.id", name: "Notion",
                               anchorWindowID: 42, anchorWindowFrame: screen.frame)))
        coordinator.setRefreshMode(.automatic)
        coordinator.setPaused(false)
        let previousCancellations = output.cancellationCount
        capture.emit(makeImage(gray: 40), frameID: 1)
        for _ in 0..<200 where output.cancellationCount == previousCancellations {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(Array(output.statuses.suffix(3)), [
            .prefetching(completed: 0, total: 2), .prefetching(completed: 1, total: 2),
            .prefetching(completed: 2, total: 2)
        ])
        XCTAssertGreaterThan(output.cancellationCount, previousCancellations)
    }

    func testLateAXTranslationIsDiscardedAfterInvalidation() async throws {
        for invalidation in ["stop","mode","direction","pause","target","region"] {
            let gate = TestGate(), capture = TestCaptureProvider(), output = TestOutputSink()
            let staleAX=TestAXProvider(snapshot:try translatedAXFixture())
            let coordinator = SessionCoordinator(broker:TestTranslationProvider(translations:[:],gate:gate),capture:capture,
                targetResolver:TestTargetResolver(),ocr:TestOCRProvider(batch:makeBatch(lines:[])),
                ax:staleAX,outputSink:output,createsOutputWindow:false,
                initialTranslationDirection:.japaneseToKorean)
            coordinatorsUnderTest.append(coordinator)
            let (screen, selection) = try makeScreenAndSelection()
            await coordinator.setTextExtractionMode(.ax)
            try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(
                CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
            coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
            var published = false
            coordinator.onAXTranslation = { value in
                if value.entries.first?.sourceLanguage == "ja" { published = true }
            }
            capture.emit(makeImage(gray:40),frameID:1)
            await gate.waitUntilStarted()
            let staleRequest=await staleAX.lastRequest?.diagnosticRequestID
            switch invalidation {
            case "stop": await coordinator.stop()
            case "mode": await coordinator.setTextExtractionMode(.ocr)
            case "direction": coordinator.setTranslationDirection(.koreanToJapanese)
            case "pause": coordinator.setPaused(true)
            case "target": await coordinator.setApplicationCapture(nil)
            case "region": await coordinator.applySelection(selection.insetBy(dx:2,dy:2),screen:screen,reevaluateTarget:false)
            default: XCTFail("Unknown invalidation")
            }
            await gate.release()
            for _ in 0..<30 { await Task.yield() }
            let committed=await staleAX.commits
            if let staleRequest { XCTAssertFalse(committed.contains(staleRequest),invalidation) }
            XCTAssertFalse(published,invalidation)
            if invalidation == "direction" {
                XCTAssertNotEqual(coordinator.latestAXTranslation?.entries.first?.sourceLanguage,"ja")
            } else { XCTAssertNil(coordinator.latestAXTranslation,invalidation) }
        }
    }

    func testNewestPendingFrameRunsAfterAXTranslation() async throws {
        let gate = TestGate(), capture = TestCaptureProvider(), output = TestOutputSink()
        let coordinator = SessionCoordinator(broker:TestTranslationProvider(translations:[:],gate:gate),capture:capture,
            targetResolver:TestTargetResolver(),ocr:TestOCRProvider(batch:makeBatch(lines:[]),gate:TestGate()),
            ax:TestAXProvider(snapshot:try translatedAXFixture()),outputSink:output,createsOutputWindow:false,
            initialTranslationDirection:.japaneseToKorean)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(
            CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
        await coordinator.setCapturePolicy(CapturePolicy(targetFPS: 30, axRefreshIntervalMilliseconds: 100))
        coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
        let first = expectation(description:"first translated"), latest = expectation(description:"newest translated")
        coordinator.onAXTranslation = { value in
            if value.frame.frameID == 10 { first.fulfill() }
            if value.frame.frameID == 12 { latest.fulfill() }
        }
        let initial = makeImage(width:32,height:24,gray:40)
        let changed = makeImage(width:32,height:24,gray:40,changedPixel:(0,0,255))
        capture.emit(initial,frameID:10)
        await gate.waitUntilStarted()
        capture.emit(changed,frameID:11)
        capture.emit(changed,frameID:12)
        await gate.release()
        await fulfillment(of:[first],timeout:2)
        await fulfillment(of:[latest],timeout:2)
        XCTAssertEqual(coordinator.latestAXTranslation?.frame.frameID,12)
    }

    func testLateAXResultAfterModeChangeIsDiscarded() async throws {
        let gate = TestGate()
        let delayedAX = TestAXProvider(gate:gate)
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let coordinator = SessionCoordinator(broker:TestTranslationProvider(translations:[:]),capture:capture,
            targetResolver:TestTargetResolver(),ocr:TestOCRProvider(batch:makeBatch(lines:[])),ax:delayedAX,outputSink:output,createsOutputWindow:false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(
            CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
        coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
        capture.emit(makeImage(gray:40),frameID:1)
        await gate.waitUntilStarted()
        await coordinator.setTextExtractionMode(.ocr)
        await gate.release()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertNil(coordinator.latestAXSnapshot)
        XCTAssertTrue(output.frames.allSatisfy { $0.axArtwork == nil && $0.translatedItems.isEmpty })
    }

    func testAXSettlesWithStillCaptureAfterStreamStopsDeliveringFrames() async throws {
        let initial = makeImage(width: 32, height: 24, gray: 40)
        let changed = makeImage(width: 32, height: 24, gray: 40, changedPixel: (0, 0, 255))
        let capture = TestCaptureProvider(stillImage: changed)
        let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]), capture: capture,
            targetResolver: TestTargetResolver(), ocr: TestOCRProvider(batch: makeBatch(lines: [])),
            ax: TestAXProvider(snapshot: try translatedAXFixture()), outputSink: TestOutputSink(), createsOutputWindow: false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen: screen, selection: selection, captureTarget: .application(
            CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier, bundleIdentifier: "notion.id", name: "Notion",
                               anchorWindowID: 42, anchorWindowFrame: screen.frame)))
        await coordinator.setCapturePolicy(CapturePolicy(targetFPS: 30, axRefreshIntervalMilliseconds: 100,
                                                         axSettleMilliseconds: 300))
        coordinator.setRefreshMode(.automatic)
        coordinator.setPaused(false)
        let first = expectation(description: "initial result")
        let settled = expectation(description: "settled still result")
        var movedAt: ContinuousClock.Instant?
        coordinator.onAXTranslation = { value in
            if value.frame.frameID == 10 { first.fulfill() }
            if value.frame.frameID == 100 {
                if let movedAt { XCTAssertGreaterThanOrEqual(movedAt.duration(to: .now), .milliseconds(300)) }
                settled.fulfill()
            }
        }
        capture.emit(initial, frameID: 10)
        await fulfillment(of: [first], timeout: 2)
        movedAt = .now
        capture.emit(changed, frameID: 11)
        await fulfillment(of: [settled], timeout: 2)
        XCTAssertEqual(coordinator.latestAXTranslation?.frame.frameID, 100)
    }

    func testAtomicAXWaitsForStableGeometryOnlyWhenTranslationsCouldNotBeDrawn() async throws {
        typealias Page = PreviewTestPage
        let defaults = UserDefaults.standard
        let keys = [AXCoordinateCorrection.enabledKey, AXPartialPreference.key, RefreshMode.defaultsKey]
        let old = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, old) { defaults.set(value, forKey: key) } }
        defaults.set(false, forKey: AXCoordinateCorrection.enabledKey)
        defaults.set(false, forKey: AXPartialPreference.key)
        let (screen, selection) = try makeScreenAndSelection()
        for (hasTargets, canCaptureStill) in [(true, true), (false, true), (true, false)] {
            let changed = Page.image(edit: 1)
            let capture = TestCaptureProvider(stillImage: canCaptureStill ? changed : nil)
            let output = TestOutputSink()
            // Mid-scroll AX has already moved these translated rows out of the capture.
            // A genuinely empty selection must still replace the previous result.
            let ax = PreviewAXProvider(dy: 500, after: hasTargets ? [1,2] : [])
            let broker = TestTranslationProvider(translations: Dictionary(uniqueKeysWithValues: zip(Page.sources, Page.translated)))
            let coordinator = SessionCoordinator(broker: broker, capture: capture, targetResolver: TestTargetResolver(),
                ocr: TestOCRProvider(batch: makeBatch(lines: [])), ax: ax, outputSink: output, createsOutputWindow: false,
                initialTextExtractionMode: .ax)
            coordinatorsUnderTest.append(coordinator)
            try await coordinator.start(screen: screen, selection: selection, mirrorUpdateStyle: .atomic,
                captureTarget: .application(CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier,
                    bundleIdentifier: "notion.id", name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame)))
            await coordinator.setCapturePolicy(CapturePolicy(targetFPS: 4, axRefreshIntervalMilliseconds: 100, axSettleMilliseconds: 400))
            coordinator.setRefreshMode(.automatic)
            coordinator.setPaused(false)
            capture.emit(Page.image(), frameID: 1, scale: 2)
            try await waitFor { coordinator.latestAXTranslation?.frame.frameID == 1 }
            XCTAssertGreaterThan(output.frames.last?.axPaintCount ?? 0, 0)
            capture.emit(changed, frameID: 2, scale: 2)
            try await waitFor { coordinator.latestAXTranslation?.frame.frameID == 2 }
            XCTAssertEqual(coordinator.latestAXTranslation?.entries.contains { $0.status == "translated" }, hasTargets)
            XCTAssertEqual(output.frames.last?.frameID, hasTargets ? 1 : 2)
            if canCaptureStill {
                try await waitFor { coordinator.latestAXTranslation?.frame.frameID == 100 }
                XCTAssertEqual(output.frames.map(\.frameID), hasTargets ? [1,100] : [1,2,100])
            } else {
                try await waitFor { output.frames.last?.frameID == 2 }
                XCTAssertTrue(coordinator.diagnostics.events.contains { $0.name == "ax.settle.capture_failed" })
                XCTAssertEqual(output.frames.map(\.frameID), [1,2])
            }
            XCTAssertEqual(output.frames.last?.axPaintCount, 0)
            await coordinator.stop()
        }
    }

    func testAXSettlePrefersRecentConfirmedStreamAndDoesNotPreviewAnUnverifiedStill() async throws {
        typealias Page = PreviewTestPage
        let defaults = UserDefaults.standard
        let keys = [AXCoordinateCorrection.enabledKey, AXPartialPreference.key, RefreshMode.defaultsKey]
        let old = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, old) { defaults.set(value, forKey: key) } }
        defaults.set(false, forKey: AXCoordinateCorrection.enabledKey)
        defaults.set(false, forKey: AXPartialPreference.key)
        let (screen, selection) = try makeScreenAndSelection()
        for continuous in [true, false] {
            let capture = TestCaptureProvider(stillImage: makeImage(width: 320, height: 200, gray: 120))
            let gate = TestGate(), output = TestOutputSink()
            let ax = TestAXProvider(gate: gate, snapshot: try Page.snapshot(selection: selection), gatedCall: 3)
            let broker = TestTranslationProvider(translations: Dictionary(uniqueKeysWithValues: zip(Page.sources, Page.translated)))
            let coordinator = SessionCoordinator(broker: broker, capture: capture, targetResolver: TestTargetResolver(),
                ocr: TestOCRProvider(batch: makeBatch(lines: [])), ax: ax, outputSink: output, createsOutputWindow: false,
                initialTextExtractionMode: .ax)
            coordinatorsUnderTest.append(coordinator)
            try await coordinator.start(screen: screen, selection: selection, mirrorUpdateStyle: .progressive,
                captureTarget: .application(CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier,
                    bundleIdentifier: "notion.id", name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame)))
            await coordinator.setCapturePolicy(CapturePolicy(targetFPS: 4, axRefreshIntervalMilliseconds: 100, axSettleMilliseconds: 400))
            coordinator.setRefreshMode(.automatic)
            coordinator.setPaused(false)
            capture.emit(Page.image(), frameID: 1, scale: 2)
            try await waitFor { coordinator.latestAXTranslation?.frame.frameID == 1 }
            let changed = Page.image(edit: 1)
            capture.emit(changed, frameID: 2, scale: 2)
            try await waitFor { coordinator.latestAXTranslation?.frame.frameID == 2 }
            if continuous {
                try await Task.sleep(for: .milliseconds(125))
                capture.emit(changed, frameID: 3, scale: 2)
            }
            XCTAssertGreaterThan(output.frames.last?.axPaintCount ?? 0, 0)
            let before = output.frames.count
            try await waitFor { coordinator.diagnostics.events.contains { $0.name == "ax.settle.started" } }
            let event = coordinator.diagnostics.events.last { $0.name == "ax.settle.started" }
            XCTAssertEqual(event?.fields["input"], continuous ? "stream" : "still")
            try await Task.sleep(for: .milliseconds(110))
            XCTAssertEqual(output.frames.count, before, "A settle request cannot submit a source-only preview")
            XCTAssertGreaterThan(output.frames.last?.axPaintCount ?? 0, 0)
            await gate.release()
            let expected: UInt64 = continuous ? 3 : 100
            try await waitFor { coordinator.latestAXTranslation?.frame.frameID == expected }
            XCTAssertTrue(output.frames.dropFirst(before).allSatisfy { $0.axPaintCount > 0 })
            await coordinator.stop()
        }
    }

    func testAXSettlesUsingNewestStreamFrameWithoutDuplicateCollection() async throws {
        // A one-pixel edit now qualifies for a fast partial collection. Isolate
        // the full-only scheduler whose cooldown overlaps the settle deadline.
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: AXPartialPreference.key)
        defaults.set(false, forKey: AXPartialPreference.key)
        defer { defaults.set(saved, forKey: AXPartialPreference.key) }
        let initial = makeImage(width: 32, height: 24, gray: 40)
        let changed = makeImage(width: 32, height: 24, gray: 40, changedPixel: (0, 0, 255))
        let capture = TestCaptureProvider(stillImage: changed)
        let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]), capture: capture,
            targetResolver: TestTargetResolver(), ocr: TestOCRProvider(batch: makeBatch(lines: [])),
            ax: TestAXProvider(snapshot: try translatedAXFixture()), outputSink: TestOutputSink(), createsOutputWindow: false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen: screen, selection: selection, captureTarget: .application(
            CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier, bundleIdentifier: "notion.id", name: "Notion",
                               anchorWindowID: 42, anchorWindowFrame: screen.frame)))
        await coordinator.setCapturePolicy(CapturePolicy(targetFPS: 30, axRefreshIntervalMilliseconds: 400))
        coordinator.setRefreshMode(.automatic)
        coordinator.setPaused(false)
        let first = expectation(description: "initial result")
        let settled = expectation(description: "settled stream result")
        var results: [UInt64] = []
        coordinator.onAXTranslation = { value in
            results.append(value.frame.frameID)
            if value.frame.frameID == 10 { first.fulfill() }
            if value.frame.frameID == 12 { settled.fulfill() }
        }
        capture.emit(initial, frameID: 10)
        await fulfillment(of: [first], timeout: 2)
        capture.emit(changed, frameID: 11)
        try await Task.sleep(for: .milliseconds(350))
        capture.emit(changed, frameID: 12)
        await fulfillment(of: [settled], timeout: 2)
        XCTAssertEqual(results, [10, 12])
    }

    func testAXSettlesAgainWhenMotionResumesDuringCollection() async throws {
        let initial = makeImage(width: 32, height: 24, gray: 40)
        let moved = makeImage(width: 32, height: 24, gray: 40, changedPixel: (0, 0, 255))
        let movedAgain = makeImage(width: 32, height: 24, gray: 40, changedPixel: (6, 6, 255))
        let gate = TestGate()
        let capture = TestCaptureProvider(stillImage: moved)
        let ax = TestAXProvider(gate: gate, snapshot: try translatedAXFixture(), gatedCall: 2)
        let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]), capture: capture,
            targetResolver: TestTargetResolver(), ocr: TestOCRProvider(batch: makeBatch(lines: [])),
            ax: ax, outputSink: TestOutputSink(), createsOutputWindow: false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen: screen, selection: selection, captureTarget: .application(
            CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier, bundleIdentifier: "notion.id",
                               name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame)))
        await coordinator.setCapturePolicy(CapturePolicy(targetFPS: 30, axRefreshIntervalMilliseconds: 100, axSettleMilliseconds: 300))
        coordinator.setRefreshMode(.automatic)
        coordinator.setPaused(false)
        let first = expectation(description: "initial result")
        let settled = expectation(description: "result after motion resumes")
        coordinator.onAXTranslation = { value in
            if value.frame.frameID == 10 { first.fulfill() }
            if value.frame.frameID == 102 { settled.fulfill() }
        }
        capture.emit(initial, frameID: 10)
        await fulfillment(of: [first], timeout: 2)
        capture.emit(moved, frameID: 11)
        await gate.waitUntilStarted()
        capture.emit(movedAgain, frameID: 101)
        try await Task.sleep(for: .milliseconds(200))
        capture.emit(movedAgain, frameID: 102)
        await gate.release()
        await fulfillment(of: [settled], timeout: 2)
        XCTAssertEqual(coordinator.latestAXTranslation?.frame.frameID, 102)
    }

    func testCoordinateCorrectionToggleDiscardsInFlightResultAndRunsPendingFrame() async throws {
        let defaults = UserDefaults.standard
        let key = AXCoordinateCorrection.enabledKey
        let saved = defaults.object(forKey: key)
        defer { defaults.set(saved, forKey: key) }
        defaults.set(true, forKey: key)
        let gate = TestGate()
        let ax = TestAXProvider(gate: gate, snapshot: try translatedAXFixture(), gatedCall: 2)
        let capture = TestCaptureProvider()
        let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]), capture: capture,
            targetResolver: TestTargetResolver(), ocr: TestOCRProvider(batch: makeBatch(lines: [])),
            ax: ax, outputSink: TestOutputSink(), createsOutputWindow: false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen: screen, selection: selection, captureTarget: .application(
            CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier, bundleIdentifier: "notion.id",
                               name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame)))
        await coordinator.setCapturePolicy(CapturePolicy(axRefreshIntervalMilliseconds: 100, axSettleMilliseconds: 2000))
        coordinator.setRefreshMode(.automatic)
        coordinator.setPaused(false)
        capture.emit(makeImage(width: 32, height: 24, gray: 210), frameID: 9)
        try await waitFor { coordinator.latestAXTranslation?.frame.frameID == 9 && coordinator.automaticOCRSettled }
        var presented: [UInt64] = []
        let updated = expectation(description: "new preference pending result")
        coordinator.onAXTranslation = { value in
            presented.append(value.frame.frameID)
            if value.frame.frameID == 11 { updated.fulfill() }
        }
        capture.emit(makeImage(width: 32, height: 24, gray: 40), frameID: 10)
        await gate.waitUntilStarted()
        defaults.set(false, forKey: key)
        coordinator.coordinateCorrectionChanged()
        capture.emit(makeImage(width: 32, height: 24, gray: 100), frameID: 11)
        await gate.release()
        await fulfillment(of: [updated], timeout: 3)
        XCTAssertEqual(presented, [11])
        let requests = await ax.requests
        XCTAssertEqual(requests.map(\.trackGeometryObservations), [false, true, false])
    }

    func testNewestPendingFrameRunsAfterInFlightAXFinishes() async throws {
        let defaults = UserDefaults.standard
        let key = AXCoordinateCorrection.enabledKey
        let saved = defaults.object(forKey: key)
        defer { defaults.set(saved, forKey: key) }
        defaults.set(true, forKey: key)
        let gate = TestGate(), ax = TestAXProvider(gate:gate)
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let coordinator = SessionCoordinator(broker:TestTranslationProvider(translations:[:]),capture:capture,
            targetResolver:TestTargetResolver(),ocr:TestOCRProvider(batch:makeBatch(lines:[])),ax:ax,outputSink:output,createsOutputWindow:false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(
            CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
        await coordinator.setCapturePolicy(CapturePolicy(targetFPS: 30, axRefreshIntervalMilliseconds: 100,
                                                         axSettleMilliseconds: 2000))
        coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
        let first = expectation(description:"first AX"), latest = expectation(description:"newest AX")
        coordinator.onAXExtraction = { _, _, id in
            if id == 10 { first.fulfill() }
        }
        coordinator.onAXTranslation = { value in
            if value.frame.frameID == 12 { latest.fulfill() }
        }
        let firstImage = makeImage(width:32,height:24,gray:40)
        let newestImage = makeImage(width:32,height:24,gray:40,changedPixel:(0,0,255))
        capture.emit(firstImage,frameID:10)
        await gate.waitUntilStarted()
        capture.emit(newestImage,frameID:11)
        try await waitFor { coordinator.diagnostics.events.contains {
            $0.name == "change.analyzed" && $0.fields["frameID"] == "11"
        } }
        capture.emit(newestImage,frameID:12)
        try await waitFor { coordinator.diagnostics.events.contains {
            $0.name == "capture.skipped" && $0.fields["frameID"] == "12" && $0.fields["reason"] == "unchanged"
        } }
        await gate.release()
        await fulfillment(of:[first],timeout:2)
        await fulfillment(of:[latest],timeout:2)
        XCTAssertEqual(output.frames.last?.frameID,12)
        let requests = await ax.requests
        XCTAssertEqual(requests.map(\.trackGeometryObservations), [false, true],
                       "A matching capture must inherit the pending change's correction policy")
    }

    func testStoppedSessionDiscardsLateAX() async throws {
        let gate = TestGate(), ax = TestAXProvider(gate:gate)
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let coordinator = SessionCoordinator(broker:TestTranslationProvider(translations:[:]),capture:capture,
            targetResolver:TestTargetResolver(),ocr:TestOCRProvider(batch:makeBatch(lines:[])),ax:ax,outputSink:output,createsOutputWindow:false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(
            CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
        coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
        capture.emit(makeImage(gray:40),frameID:1)
        await gate.waitUntilStarted()
        await coordinator.stop()
        await gate.release()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertNil(coordinator.latestAXSnapshot)
        XCTAssertTrue(output.frames.allSatisfy { $0.axArtwork == nil && $0.translatedItems.isEmpty })
    }

    func testImageOCRDoesNotBlockAXProgressAndLateImageIsDiscarded() async throws {
        for invalidate in ["stop","mode","target","region"] {
            let gate=TestGate(),capture=TestCaptureProvider(),output=TestOutputSink()
            let coordinator=SessionCoordinator(broker:TestTranslationProvider(translations:["日本語":"한국어"]),capture:capture,
                targetResolver:TestTargetResolver(),ocr:TestOCRProvider(batch:makeBatch(lines:[makeLine(sourceText:"設定")]),gate:gate),
                ax:TestAXProvider(snapshot:try renderableAXFixture(),images:true),outputSink:output,createsOutputWindow:false)
            coordinatorsUnderTest.append(coordinator)
            let (screen,selection)=try makeScreenAndSelection()
            await coordinator.setTextExtractionMode(.ax)
            try await coordinator.start(screen:screen,selection:selection,mirrorUpdateStyle:.progressive,captureTarget:.application(
                CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
            coordinator.setRefreshMode(.automatic);coordinator.setPaused(false)
            let visible=expectation(description:"AX displayed while OCR waits")
            var displayed=false
            output.onDisplay = { frame in
                if !displayed,frame.axArtwork != nil,frame.imageOCRLayers.isEmpty {
                    displayed=true;visible.fulfill()
                }
            }
            let paragraph=expectation(description:"AX finished while OCR waits")
            coordinator.onAXTranslationProgress = { value in
                if !value.entries.isEmpty { paragraph.fulfill() }
            }
            capture.emit(makeImage(width:320,height:200,gray:40),frameID:41)
            await gate.waitUntilStarted()
            await fulfillment(of:[paragraph,visible],timeout:2)
            coordinator.onAXTranslationProgress=nil
            switch invalidate {
            case "stop": await coordinator.stop()
            case "mode": await coordinator.setTextExtractionMode(.ocr)
            case "target": await coordinator.setApplicationCapture(nil)
            default: await coordinator.applySelection(selection.insetBy(dx:2,dy:2),screen:screen,reevaluateTarget:false)
            }
            await gate.release()
            for _ in 0..<30 { await Task.yield() }
            XCTAssertFalse(output.frames.contains { !$0.imageOCRLayers.isEmpty },invalidate)
        }
    }

    func testPopupBodyReuseAcrossSessionFramesWithoutRetranslationOrSourceFlash() async throws {
        for style in [MirrorUpdateStyle.atomic,.progressive] {
            let capture=TestCaptureProvider(),output=TestOutputSink(),broker=TestTranslationProvider(translations:["日本語":"한국어"])
            let coordinator=SessionCoordinator(broker:broker,capture:capture,targetResolver:TestTargetResolver(),
                ocr:TestOCRProvider(batch:makeBatch(lines:[])),ax:RetentionAXProvider(),outputSink:output,createsOutputWindow:false)
            coordinatorsUnderTest.append(coordinator)
            let (screen,selection)=try makeScreenAndSelection()
            await coordinator.setTextExtractionMode(.ax)
            try await coordinator.start(screen:screen,selection:selection,mirrorUpdateStyle:style,captureTarget:.application(
                CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
            coordinator.setRefreshMode(.manual)
            for phase in 1...4 {
                let done=expectation(description:"retention phase \(phase)")
                coordinator.onAXTranslation = { value in
                    XCTAssertEqual(value.retainedBody != nil,phase == 2 || phase == 3)
                    done.fulfill()
                }
                capture.emit(makeImage(width:320,height:200,gray:40),frameID:UInt64(100+phase))
                for _ in 0..<5 { await Task.yield() }
                let before=output.frames.count
                coordinator.translateImmediately()
                await fulfillment(of:[done],timeout:3)
                XCTAssertFalse(coordinator.latestAXRenderedFrame?.axArtwork?.items.isEmpty ?? true)
                if phase == 2 || phase == 3 {
                    XCTAssertEqual(broker.calls.count,1)
                    if style == .atomic { XCTAssertEqual(output.frames.count - before, 1) }
                    XCTAssertTrue(output.frames.dropFirst(before).allSatisfy { $0.axArtwork != nil },"Reused body must not flash the source")
                }
            }
            XCTAssertEqual(broker.calls.count,2)
            await coordinator.stop()
        }
    }

    private func renderableAXFixture() throws -> AXExtractionSnapshot {
        let box: [String:Double] = ["x":0,"y":0,"width":100,"height":20]
        return try AXExtractionSnapshot(nodes:[],selected:[],paragraphs:[
            ["node":10,"text":"日本語","box":box,"lineSourceText":"日本語",
             "lineRangeStatus":"complete_unverified","members":[],
             "lineRanges":[["text":"日本語","rangeStart":0,"rangeLength":3,"box":box]],
             "isCodeBlock":false,"protectNonSourceText":false]],metadata:["status":"complete"])
    }
    func testAXAndFastImagePublishBeforeSlowImageOnlyInProgressiveStyle() async throws {
        for style in [MirrorUpdateStyle.atomic,.progressive] {
            let gate=TestGate(),capture=TestCaptureProvider(),output=TestOutputSink()
            let coordinator=SessionCoordinator(broker:TestTranslationProvider(translations:["設定":"설정","日本語":"한국어"]),capture:capture,
                targetResolver:TestTargetResolver(),ocr:TestOCRProvider(batch:makeBatch(lines:[makeLine(sourceText:"設定")]),gate:gate,gatedWidth:160),
                ax:TestAXProvider(snapshot:try renderableAXFixture(),images:true,imageCount:2),outputSink:output,createsOutputWindow:false)
            coordinatorsUnderTest.append(coordinator)
            let (screen,selection)=try makeScreenAndSelection()
            await coordinator.setTextExtractionMode(.ax)
            try await coordinator.start(screen:screen,selection:selection,mirrorUpdateStyle:style,captureTarget:.application(
                CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
            coordinator.setRefreshMode(.automatic);coordinator.setPaused(false)
            let first=XCTestExpectation(description:"fast image and AX visible"),last=expectation(description:"both images complete")
            let progress=expectation(description:"paragraph and one image processed")
            coordinator.onAXTranslationProgress = { value in
                if value.imageOCR.layers.count == 1, !value.entries.isEmpty { progress.fulfill() }
            }
            var observed=false
            output.onDisplay = { frame in
                if !observed,frame.imageOCRLayers.count == 1,frame.axArtwork?.items.isEmpty == false {
                    observed=true; first.fulfill()
                }
            }
            coordinator.onAXTranslation = { value in
                XCTAssertEqual(value.imageOCR.layers.count,2);XCTAssertFalse(value.entries.isEmpty);last.fulfill()
            }
            capture.emit(makeImage(width:320,height:200,gray:40),frameID:61)
            await gate.waitUntilStarted()
            await fulfillment(of:[progress],timeout:2)
            if style == .progressive { await fulfillment(of:[first],timeout:2) }
            else { XCTAssertTrue(output.frames.isEmpty) }
            await gate.release()
            await fulfillment(of:[last],timeout:2)
            XCTAssertEqual(output.frames.last?.imageOCRLayers.count,2)
            XCTAssertFalse(output.frames.last?.axArtwork?.items.isEmpty ?? true)
            if style == .atomic { XCTAssertEqual(output.frames.count,1) }
            await coordinator.stop()
        }
    }
    func testAtomicRetainsAXBatchBoundaryWhileProgressivePublishesParagraph() async throws {
        for style in [MirrorUpdateStyle.atomic,.progressive] {
            let gate=TestGate(),capture=TestCaptureProvider(),output=TestOutputSink()
            let broker=TestTranslationProvider(translations:[:],gate:gate);broker.gatedSources=["変更"]
            let original=try renderableAXFixture()
            var rows=(try JSONSerialization.jsonObject(with:original.paragraphs) as! [String:Any])["units"] as! [[String:Any]]
            var second=rows[0];second["node"]=20;second["text"]="変更";second["lineSourceText"]="変更"
            let box=second["box"]!
            second["lineRanges"]=[["text":"変更","rangeStart":0,"rangeLength":2,"box":box]]
            rows.append(second)
            let snapshot=try AXExtractionSnapshot(nodes:[],selected:[],paragraphs:rows,metadata:["status":"complete"])
            let coordinator=SessionCoordinator(broker:broker,capture:capture,targetResolver:TestTargetResolver(),
                ocr:TestOCRProvider(batch:makeBatch(lines:[])),ax:TestAXProvider(snapshot:snapshot,images:true),
                outputSink:output,createsOutputWindow:false)
            coordinatorsUnderTest.append(coordinator)
            let (screen,selection)=try makeScreenAndSelection()
            await coordinator.setTextExtractionMode(.ax)
            try await coordinator.start(screen:screen,selection:selection,mirrorUpdateStyle:style,captureTarget:.application(
                CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
            coordinator.setRefreshMode(.automatic);coordinator.setPaused(false)
            let partial=expectation(description:"partial work completed"),finished=expectation(description:"all paragraphs finished")
            var observed=false,presented: [Int]=[]
            coordinator.onAXTranslationProgress = { value in
                if !observed,value.entries.count == 1,!value.imageOCR.layers.isEmpty { observed=true;partial.fulfill() }
            }
            coordinator.onAXPresentation = { presented.append($0.entries.count) }
            coordinator.onAXTranslation = { value in XCTAssertEqual(value.entries.count,2);finished.fulfill() }
            capture.emit(makeImage(width:320,height:200,gray:40),frameID:63)
            await gate.waitUntilStarted()
            await fulfillment(of:[partial],timeout:2)
            XCTAssertEqual(presented.contains(1),style == .progressive)
            if style == .atomic {
                XCTAssertTrue(output.frames.isEmpty, "Atomic AX must not flash the source while translation is pending")
            } else {
                XCTAssertFalse(output.frames.isEmpty)
                XCTAssertTrue(output.frames.allSatisfy { $0.axPaintCount > 0 },
                              "Progressive AX must wait for visible paint, including when an image finishes without text")
            }
            await gate.release()
            await fulfillment(of:[finished],timeout:2)
            XCTAssertEqual(presented.last,2)
            XCTAssertEqual(presented.filter { $0 == 2 }.count,1,"The completed composition must be displayed once")
            if style == .atomic {
                XCTAssertFalse(output.frames.isEmpty)
                XCTAssertTrue(output.frames.allSatisfy { $0.axArtwork != nil })
            }
        }
    }

    func testAXProgressiveContinuesDrawingWhileTranslatingThenSettlesOnLatestCapture() async throws {
        try await verifyPreview(insteadOfScroll: false)
    }

    func testAXEditsKeepTheOldLabelAcrossOtherParagraphCompletions() async throws {
        typealias Page = PreviewTestPage
        let defaults = UserDefaults.standard
        let keys = [AXPartialPreference.key, AXCoordinateCorrection.enabledKey, RefreshMode.defaultsKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        defaults.set(true, forKey: AXPartialPreference.key)
        defaults.set(false, forKey: AXCoordinateCorrection.enabledKey)
        let gate = TestGate(), capture = TestCaptureProvider(), output = TestOutputSink()
        let broker = TestTranslationProvider(translations: Dictionary(uniqueKeysWithValues: zip(Page.sources, Page.translated)))
        broker.translations["保存"] = "저장"
        broker.sourceGates["保存"] = gate
        let ax = PreviewAXProvider(dy: 0, after: [0, 1, 2, 3], labels: [1: "保存"])
        let coordinator = SessionCoordinator(broker: broker, capture: capture, targetResolver: TestTargetResolver(),
            ocr: TestOCRProvider(batch: makeBatch(lines: [])), ax: ax, outputSink: output,
            createsOutputWindow: false, initialTextExtractionMode: .ax)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        let view = NativeTranslationMirrorView(frame: Page.bounds)
        view.setRenderingActive(true)
        var pendingDraws = 0
        output.onDisplay = { frame in
            view.frameSnapshot = frame
            _ = view.presentedImageForTesting()
            guard frame.frameID == 2, !view.clipboardText().contains("저장") else { return }
            pendingDraws += 1
            XCTAssertEqual(view.heldLinesForTesting.map(\.line.source), [Page.sources[1]])
        }
        try await coordinator.start(screen: screen, selection: selection, mirrorUpdateStyle: .progressive,
            captureTarget: .application(CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier,
                bundleIdentifier: "notion.id", name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame)))
        coordinator.setRefreshMode(.automatic)
        coordinator.setPaused(false)
        capture.emit(Page.image(), frameID: 1, scale: 1)
        try await waitFor { coordinator.automaticOCRSettled && view.clipboardText().contains(Page.translated[1]) }
        capture.emit(Page.image(edit: 1), frameID: 2, scale: 1)
        do {
            try await waitFor { broker.calls.contains("保存") && pendingDraws > 0 && output.frames.last?.axPaintCount == 3 }
            _ = view.presentedImageForTesting()
            XCTAssertTrue(try XCTUnwrap(view.heldLinesForTesting.first).changed)
            XCTAssertFalse(view.clipboardText().contains(Page.translated[1]))
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()
        try await waitFor { coordinator.automaticOCRSettled && view.clipboardText().contains("저장") }
        XCTAssertTrue(view.heldLinesForTesting.isEmpty)
        XCTAssertEqual(broker.calls.filter { $0 == "保存" }.count, 1)
    }

    func testAXProgressiveScaleChangeForcesRecollectionEvenForIdenticalPixels() async throws {
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let broker = TestTranslationProvider(translations: ["日本語": "번역"])
        let coordinator = SessionCoordinator(broker: broker, capture: capture, targetResolver: TestTargetResolver(),
            ocr: TestOCRProvider(batch: makeBatch(lines: [])), ax: TestAXProvider(snapshot: try renderableAXFixture()),
            outputSink: output, createsOutputWindow: false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen: screen, selection: selection, mirrorUpdateStyle: .progressive,
            captureTarget: .application(CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier, bundleIdentifier: "notion.id",
                name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame)))
        coordinator.setRefreshMode(.automatic)
        coordinator.setPaused(false)
        let source = PreviewTestPage.image()
        capture.emit(source, frameID: 1)
        try await waitFor { coordinator.latestAXTranslation?.frame.frameID == 1 }
        capture.emit(source, frameID: 2, scale: 1)
        try await waitFor { coordinator.latestAXTranslation?.frame.frameID == 2 }
        XCTAssertTrue(output.frames.filter { $0.frameID == 2 }.allSatisfy { ($0.axPreview?.carried ?? 0) == 0 })
        XCTAssertNil(output.frames.last?.axPreview)
    }

    func testAXProgressiveReleasesOldWorkOnSparsePageReplacement() async throws {
        try await verifyPreview(insteadOfScroll: true)
    }

    private func verifyPreview(insteadOfScroll replace: Bool) async throws {
        typealias Page = PreviewTestPage
        let defaults = UserDefaults.standard
        let keys = [AXPartialPreference.key, AXScrollPreference.key, AXCoordinateCorrection.enabledKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        defaults.set(true, forKey: AXPartialPreference.key)
        defaults.set(true, forKey: AXScrollPreference.key)
        defaults.set(false, forKey: AXCoordinateCorrection.enabledKey)
        let gate = TestGate(), capture = TestCaptureProvider(), output = TestOutputSink()
        let broker = TestTranslationProvider(translations: Dictionary(uniqueKeysWithValues: zip(Page.sources, Page.translated)),
                                             gate: gate)
        broker.gatedSources = ["変更"]
        let coordinator = SessionCoordinator(broker: broker, capture: capture, targetResolver: TestTargetResolver(),
            ocr: TestOCRProvider(batch: makeBatch(lines: [])), ax: PreviewAXProvider(dy: 24, after: replace ? [] : [0, 1, 2, 3]),
            outputSink: output, createsOutputWindow: false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen: screen, selection: selection, mirrorUpdateStyle: .progressive,
            captureTarget: .application(CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier, bundleIdentifier: "notion.id",
                name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame)))
        await coordinator.setCapturePolicy(CapturePolicy(targetFPS: 30, axRefreshIntervalMilliseconds: 250,
                                                         axPartialIntervalMilliseconds: 50, axSettleMilliseconds: 400))
        coordinator.setRefreshMode(.automatic)
        coordinator.setPaused(false)
        var completed: [UInt64] = []
        coordinator.onAXTranslation = { completed.append($0.frame.frameID) }
        capture.emit(Page.image(), frameID: 1)
        try await waitFor { broker.calls.contains("変更") && output.frames.last?.axPaintCount == 3 }
        XCTAssertTrue(completed.isEmpty, "All ready paragraphs should be painted without waiting for the blocked one")
        XCTAssertTrue(output.frames.allSatisfy { $0.axPaintCount > 0 })
        if replace {
            let blank = Page.image(hide: [0, 1, 2, 3])
            capture.emit(blank, frameID: 2)
            // This white-to-white transition does not trip the 45% scene threshold.
            try await waitFor { completed.contains(2) }
            XCTAssertEqual(output.frames.last?.frameID, 2)
            XCTAssertTrue(output.frames.last?.image === blank)
            XCTAssertTrue(output.frames.last?.translatedItems.isEmpty == true)
            await gate.release()
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertFalse(completed.contains(1))
            XCTAssertTrue(output.frames.drop(while: { $0.frameID == 1 }).allSatisfy { $0.axPaintCount == 0 })
        } else {
            let newest = Page.image(dy: 24)
            capture.emit(Page.image(dy: 12), frameID: 2)
            try await waitFor { output.frames.last?.frameID == 2 }
            XCTAssertEqual(output.frames.last?.axPreview?.moved, 2)
            capture.emit(newest, frameID: 3)
            capture.emit(Page.image(), frameID: 1)
            try await waitFor { output.frames.last?.frameID == 3 }
            XCTAssertTrue(completed.isEmpty)
            XCTAssertTrue(output.frames.last?.image === newest)
            XCTAssertEqual(output.frames.last?.axPreview?.moved, 2)
            XCTAssertEqual(coordinator.latestAXRenderedFrame?.frameID, 1)
            await gate.release()
            try await waitFor { completed.contains(3) }
            XCTAssertEqual(output.frames.map(\.frameID), output.frames.map(\.frameID).sorted())
            XCTAssertTrue(output.frames.filter { $0.frameID == 3 }.allSatisfy { $0.image === newest && $0.axPaintCount >= 3 })
            XCTAssertTrue(output.frames.contains { $0.frameID == 3 && $0.axPreview?.moved == 3 },
                          "The old job's late translation belongs on the latest capture")
            XCTAssertEqual(output.frames.last?.axPaintCount, 4)
            XCTAssertNil(output.frames.last?.axPreview)
            XCTAssertEqual(coordinator.latestAXTranslation?.frame.frameID, 3)
            coordinator.setPaused(true)
            capture.emit(Page.image(), frameID: 4)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(output.frames.last?.frameID, 3)
        }
    }

    func testAXSlowParagraphKeepsFastImageVisibleOnlyInProgressiveStyle() async throws {
        for style in [MirrorUpdateStyle.atomic, .progressive] {
            let gate = TestGate(), capture = TestCaptureProvider(), output = TestOutputSink()
            let broker = TestTranslationProvider(translations: ["設定":"설정", "日本語":"한국어"])
            broker.sourceGates["日本語"] = gate
            let coordinator = SessionCoordinator(broker: broker, capture: capture,
                targetResolver: TestTargetResolver(), ocr: TestOCRProvider(batch: makeBatch(lines:[makeLine(sourceText:"設定")])),
                ax: TestAXProvider(snapshot: try renderableAXFixture(), images:true), outputSink:output, createsOutputWindow:false)
            coordinatorsUnderTest.append(coordinator)
            let (screen,selection) = try makeScreenAndSelection()
            await coordinator.setTextExtractionMode(.ax)
            try await coordinator.start(screen:screen, selection:selection, mirrorUpdateStyle:style, captureTarget:.application(
                CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
            coordinator.setRefreshMode(.automatic)
            coordinator.setPaused(false)
            let image = expectation(description:"image complete before AX"), finished = expectation(description:"AX finished")
            coordinator.onAXTranslationProgress = { value in
                if !value.imageOCR.layers.isEmpty, value.entries.isEmpty { image.fulfill() }
            }
            coordinator.onAXTranslation = { _ in finished.fulfill() }
            capture.emit(makeImage(width:320,height:200,gray:40),frameID:62)
            await gate.waitUntilStarted()
            await fulfillment(of:[image],timeout:2)
            if style == .progressive {
                try await waitFor { output.frames.last?.imageOCRLayers.count == 1 }
                XCTAssertTrue(output.frames.last?.axArtwork?.items.isEmpty == true)
            } else { XCTAssertTrue(output.frames.isEmpty) }
            await gate.release()
            await fulfillment(of:[finished],timeout:2)
            XCTAssertEqual(output.frames.last?.imageOCRLayers.count,1)
            XCTAssertFalse(output.frames.last?.axArtwork?.items.isEmpty ?? true)
            if style == .atomic { XCTAssertEqual(output.frames.count,1) }
            await coordinator.stop()
        }
    }

    func testImageOCRPublishesAlongsideAXAndNewestPendingFrameRuns() async throws {
        let gate=TestGate(),capture=TestCaptureProvider(),output=TestOutputSink()
        let coordinator=SessionCoordinator(broker:TestTranslationProvider(translations:["設定":"설정"]),capture:capture,
            targetResolver:TestTargetResolver(),ocr:TestOCRProvider(batch:makeBatch(lines:[makeLine(sourceText:"設定")]),gate:gate),
            ax:TestAXProvider(images:true),outputSink:output,createsOutputWindow:false)
        coordinatorsUnderTest.append(coordinator)
        let (screen,selection)=try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        // Keep the injected target alive while the real target-liveness timer runs.
        try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(
            CaptureApplication(processID:ProcessInfo.processInfo.processIdentifier,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
        // Exercise the pending-frame latch independently of the separate settle refresh.
        await coordinator.setCapturePolicy(CapturePolicy(
            targetFPS: 30, axRefreshIntervalMilliseconds: 100, axSettleMilliseconds: 2_000))
        coordinator.setRefreshMode(.automatic);coordinator.setPaused(false)
        let first=expectation(description:"image result"),latest=expectation(description:"new image result")
        coordinator.onAXTranslation = { value in
            XCTAssertEqual(value.imageOCR.layers.first?.items.first?.translatedText,"설정")
            if value.frame.frameID == 50 { first.fulfill() }
            if value.frame.frameID == 52 { latest.fulfill() }
        }
        capture.emit(makeImage(width:32,height:24,gray:40),frameID:50)
        await gate.waitUntilStarted()
        capture.emit(makeImage(width:32,height:24,gray:40,changedPixel:(0,0,255)),frameID:51)
        // Wait for actual receipt, not just emit(): capture delivery hops to MainActor.
        // Keep OCR blocked until both pending frames arrive so 51 cannot finish
        // before the identical 52 and make 52 an unchanged, correctly skipped frame.
        for id in [UInt64(51), 52] {
            if id == 52 {
                try await Task.sleep(for:.milliseconds(120))
                capture.emit(makeImage(width:32,height:24,gray:40,changedPixel:(0,0,255)),frameID:id)
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !coordinator.diagnostics.events.contains(where: {
                $0.name == "change.analyzed" && $0.fields["frameID"] == String(id)
            }), ContinuousClock.now < deadline {
                try await Task.sleep(for:.milliseconds(1))
            }
            XCTAssertTrue(coordinator.diagnostics.events.contains {
                $0.name == "change.analyzed" && $0.fields["frameID"] == String(id)
            }, "Frame \(id) must be queued while the first OCR is blocked")
        }
        await gate.release()
        await fulfillment(of:[first,latest],timeout:2)
        XCTAssertEqual(output.frames.last?.imageOCRLayers.count,1)
        XCTAssertNotNil(output.frames.last?.axArtwork)
    }

    func testAXRequestedForAllContentStillUsesOCR() async throws {
        let ax = TestAXProvider(), capture = TestCaptureProvider(), output = TestOutputSink()
        let coordinator = SessionCoordinator(broker:TestTranslationProvider(translations:[:]),capture:capture,
            targetResolver:TestTargetResolver(),ocr:TestOCRProvider(batch:makeBatch(lines:[])),ax:ax,outputSink:output,createsOutputWindow:false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen:screen,selection:selection,captureTarget:.allContent)
        coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
        let done = expectation(description:"OCR result")
        output.onDisplay = { _ in done.fulfill() }
        capture.emit(makeImage(gray:40),frameID:1)
        await fulfillment(of:[done],timeout:2)
        let calls = await ax.calls
        XCTAssertEqual(calls,0)
        XCTAssertNil(coordinator.latestAXSnapshot)
    }

    func testAXRequestedForOtherApplicationStillUsesOCR() async throws {
        let ax = TestAXProvider(), capture = TestCaptureProvider(), output = TestOutputSink()
        let coordinator = SessionCoordinator(broker:TestTranslationProvider(translations:[:]),capture:capture,
            targetResolver:TestTargetResolver(),ocr:TestOCRProvider(batch:makeBatch(lines:[])),ax:ax,outputSink:output,createsOutputWindow:false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(CaptureApplication(processID:123,bundleIdentifier:"example.editor",name:"Editor")))
        coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
        let done = expectation(description:"OCR result")
        output.onDisplay = { _ in done.fulfill() }
        capture.emit(makeImage(gray:40),frameID:1)
        await fulfillment(of:[done],timeout:2)
        let calls = await ax.calls
        XCTAssertEqual(calls,0)
        XCTAssertNil(coordinator.latestAXSnapshot)
    }

    func testAXFailuresRemainFailuresWithoutOCRFallback() async throws {
        for error in [AXExtractionError.permissionDenied, .targetTerminated, .windowMappingFailed, .windowChanged] {
            let capture = TestCaptureProvider(), output = TestOutputSink(), ax = TestAXProvider(failure:error)
            let translator = TestTranslationProvider(translations:[:])
            let coordinator = SessionCoordinator(broker:translator,capture:capture,targetResolver:TestTargetResolver(),
                ocr:TestOCRProvider(batch:makeBatch(lines:[]),gate:TestGate()),ax:ax,outputSink:output,createsOutputWindow:false)
            coordinatorsUnderTest.append(coordinator)
            let (screen, selection) = try makeScreenAndSelection()
            await coordinator.setTextExtractionMode(.ax)
            try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(
                CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
            coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
            let failed = expectation(description:"AX failure \(error)")
            coordinator.onAXExtractionError = { actual in XCTAssertEqual(actual as? AXExtractionError,error); failed.fulfill() }
            capture.emit(makeImage(gray:40),frameID:1)
            await fulfillment(of:[failed],timeout:2)
            XCTAssertNil(coordinator.latestAXSnapshot)
            XCTAssertTrue(output.frames.isEmpty, "AX recognition failure must retain the displayed frame, like OCR")
            XCTAssertEqual(output.statuses.last, .failure(.make(error, stage: .ax)))
            XCTAssertTrue(translator.calls.isEmpty)
            let diagnostic=coordinator.diagnosticSnapshot()
            XCTAssertNotNil(diagnostic.failed)
            XCTAssertTrue(diagnostic.frames.contains { $0.documents["ax-access.json"] != nil })
            XCTAssertTrue(diagnostic.frames.contains { $0.documents["error-ax.json"] != nil })
            XCTAssertEqual(diagnostic.state["lastFailureStage"],"ax")
            await coordinator.stop()
        }
    }

    func testPipelineTranslatesSourceLineAndPublishesAtomicFrame() async throws {
        let line = makeLine(sourceText: "設定")
        let ocr = TestOCRProvider(batch: makeBatch(lines: [line]))
        let translator = TestTranslationProvider(translations: ["設定": "설정"])
        let capture = TestCaptureProvider()
        let output = TestOutputSink()
        _ = try await makeCoordinator(
            capture: capture, ocr: ocr, translator: translator, output: output
        )

        let frameDisplayed = expectation(description: "frame 1 is displayed")
        output.onDisplay = { frame in
            if frame.frameID == 1 { frameDisplayed.fulfill() }
        }
        capture.emit(makeImage(gray: 40), frameID: 1)
        await fulfillment(of: [frameDisplayed], timeout: 2)

        XCTAssertEqual(output.frames.last?.frameID, 1)
        XCTAssertEqual(output.frames.last?.translatedItems.count, 1)
        XCTAssertEqual(output.frames.last?.translatedItems.first?.translatedText, "설정")
        XCTAssertTrue(output.frames.last?.translatedItems.first?.isTranslated == true)
        XCTAssertEqual(translator.calls, ["設定"])
        XCTAssertTrue(output.statuses.contains { status in
            if case .completed(failures: 0) = status { return true }
            return false
        })

    }

    func testDiagnosticsPreserveOCRFilteringAndTranslationWithoutExtraCalls() async throws {
        let japanese=makeLine(sourceText:"設定"),english=makeLine(sourceText:"English")
        let capture=TestCaptureProvider(),output=TestOutputSink(),translator=TestTranslationProvider(translations:["設定":"설정"])
        let coordinator=try await makeCoordinator(capture:capture,ocr:TestOCRProvider(batch:makeBatch(lines:[japanese,english])),translator:translator,output:output)
        let done=expectation(description:"display")
        output.onDisplay={ _ in done.fulfill() }
        capture.emit(makeImage(width:100,height:100,gray:40),frameID:88)
        await fulfillment(of:[done],timeout:2)
        let snapshot=coordinator.diagnosticSnapshot()
        let record=try XCTUnwrap(snapshot.frames.first { $0.frameID==88 })
        XCTAssertEqual(record.summary["mode"],"ocr")
        XCTAssertNotNil(record.summary["ocrMode"])
        let document=try XCTUnwrap(record.documents.first { $0.key.hasSuffix("-runtime.json") }?.value)
        let text=String(decoding:try document.encode(),as:UTF8.self)
        XCTAssertTrue(text.contains("設定"));XCTAssertTrue(text.contains("English"))
        XCTAssertEqual(translator.calls,["設定"])
        let before=translator.calls
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent("diagnostic-integration-\(UUID())")
        defer { try? FileManager.default.removeItem(at:folder) }
        _=try await Task.detached { try DiagnosticBundleWriter.writeFolder(snapshot,options:.init(),to:folder) }.value
        XCTAssertEqual(translator.calls,before)
        XCTAssertEqual(snapshot.displayed,record.id)
    }

    func testFailedStartStopsCaptureAndLeavesSessionInactive() async throws {
        let capture = TestCaptureProvider(startError: TestSessionError.captureStart)
        let ocr = TestOCRProvider(batch: makeBatch(lines: []))
        let translator = TestTranslationProvider(translations: [:])
        let output = TestOutputSink()
        let coordinator = SessionCoordinator(
            broker: translator, capture: capture, targetResolver: TestTargetResolver(),
            ocr: ocr, outputSink: output, createsOutputWindow: false
        )
        let (screen, selection) = try makeScreenAndSelection()

        do {
            try await coordinator.start(
                screen: screen, selection: selection, mirrorUpdateStyle: .atomic,
                captureTarget: .allContent
            )
            XCTFail("캡처 시작 실패가 전달되어야 합니다.")
        } catch {
            XCTAssertTrue(error is TestSessionError)
        }

        XCTAssertFalse(coordinator.isSessionActive)
        XCTAssertEqual(capture.startCount, 1)
        // No empty-stream stop is needed; only the failed capture is retired.
        XCTAssertEqual(capture.stopCount, 1)
        XCTAssertTrue(output.frames.isEmpty)
        let diagnostic=coordinator.diagnosticSnapshot()
        XCTAssertTrue(diagnostic.frames.isEmpty)
        XCTAssertEqual(diagnostic.state["lastFailureStage"],"capture")
        XCTAssertNotNil(diagnostic.contentEnvironment["error-capture"])
    }

    func testTranslationFailureKeepsSourceOnlyMirrorItem() async throws {
        let line = makeLine(sourceText: "設定")
        let ocr = TestOCRProvider(batch: makeBatch(lines: [line]))
        let translator = TestTranslationProvider(
            translations: [:], failingSources: ["設定"]
        )
        let capture = TestCaptureProvider()
        let output = TestOutputSink()
        _ = try await makeCoordinator(
            capture: capture, ocr: ocr, translator: translator, output: output
        )

        let frameDisplayed = expectation(description: "failed translation frame is displayed")
        output.onDisplay = { frame in
            if frame.frameID == 5 { frameDisplayed.fulfill() }
        }
        capture.emit(makeImage(gray: 160), frameID: 5)
        await fulfillment(of: [frameDisplayed], timeout: 2)

        XCTAssertEqual(output.frames.last?.translatedItems.first?.translatedText, "設定")
        XCTAssertFalse(output.frames.last?.translatedItems.first?.isTranslated == true)
        XCTAssertTrue(output.statuses.contains { status in
            if case .completed(failures: 1) = status { return true }
            return false
        })
    }

    func testManualModeDefersFrameUntilAutomaticResume() async throws {
        let ocr = TestOCRProvider(batch: makeBatch(lines: [makeLine(sourceText: "設定")]))
        let translator = TestTranslationProvider(translations: ["設定": "설정"])
        let capture = TestCaptureProvider()
        let output = TestOutputSink()
        let coordinator = try await makeCoordinator(
            capture: capture, ocr: ocr, translator: translator, output: output
        )

        coordinator.setRefreshMode(.manual)
        capture.emit(makeImage(gray: 200), frameID: 6)
        await Task.yield()
        XCTAssertTrue(output.frames.isEmpty)
        XCTAssertTrue(translator.calls.isEmpty)

        let frameDisplayed = expectation(description: "deferred frame is displayed")
        output.onDisplay = { frame in
            if frame.frameID == 6 { frameDisplayed.fulfill() }
        }
        coordinator.setRefreshMode(.automatic)
        await fulfillment(of: [frameDisplayed], timeout: 2)

        XCTAssertEqual(output.frames.last?.frameID, 6)
        XCTAssertEqual(translator.calls, ["設定"])
    }

    func testPausedEngineSwitchReprocessesRetainedFrameOnResume() async throws {
        let previous = UserDefaults.standard.object(forKey: OCRProvider.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: OCRProvider.defaultsKey) }
        OCRProvider.vision.save()
        let ocr = TestOCRProvider(batch: makeBatch(lines: [makeLine(sourceText: "設定")]))
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let translator = TestTranslationProvider(translations: ["設定": "설정"])
        let coordinator = try await makeCoordinator(capture: capture, ocr: ocr, translator: translator, output: output)
        coordinator.setPaused(true)
        capture.emit(makeImage(gray:80), frameID:43)
        for _ in 0..<100 {
            if coordinator.diagnosticSnapshot().events.contains(where: { $0.name == "capture.received" && $0.fields["frameID"] == "43" }) { break }
            await Task.yield()
        }
        XCTAssertTrue(coordinator.diagnosticSnapshot().events.contains { $0.name == "capture.received" && $0.fields["frameID"] == "43" })
        OCRProvider.yomi.save()
        coordinator.ocrProviderChanged()
        XCTAssertTrue(ocr.contexts.isEmpty)
        let displayed = expectation(description: "retained paused frame uses new provider on resume")
        output.onDisplay = { _ in displayed.fulfill() }
        coordinator.setPaused(false)
        await fulfillment(of:[displayed],timeout:2)
        XCTAssertEqual(ocr.contexts.last?.provider,.yomi)
        await coordinator.stop()
    }

    func testYomiIgnoresVisionRefinementAndRunsManualOnce() async throws {
        let keys = [OCRProvider.defaultsKey, RefinementOCRPolicy.automaticStrategyKey,
                    RefinementOCRPolicy.manualStrategyKey, RefinementOCRPolicy.alwaysRunKey,
                    RefinementOCRPolicy.confidenceThresholdKey, RefinementOCRPolicy.delayMillisecondsKey]
        let defaults = UserDefaults.standard
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        OCRProvider.yomi.save()
        RefinementOCRPolicy(automaticStrategy: .realtimeThenRefinement,
            manualStrategy: .realtimeThenRefinement, alwaysRun: true, delayMilliseconds: 20).save()
        let ocr = TestOCRProvider(batch: makeBatch(lines: [makeLine(sourceText: "設定")]))
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let coordinator = try await makeCoordinator(capture: capture, ocr: ocr,
            translator: TestTranslationProvider(translations: ["設定": "설정"]), output: output)
        capture.emit(makeImage(gray: 80), frameID: 99)
        try await waitFor { output.frames.count == 1 }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(ocr.contexts.count, 1)
        coordinator.translateImmediately()
        try await waitFor { ocr.contexts.count == 2 }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(ocr.contexts.count, 2)
        XCTAssertTrue(ocr.contexts.allSatisfy { $0.provider == .yomi })
        XCTAssertEqual(RefinementOCRPolicy.load().automaticStrategy, .realtimeThenRefinement)
        await coordinator.stop()
    }

    func testEngineSwitchDiscardsOldResultAndPassesFrameScale() async throws {
        let previous = UserDefaults.standard.object(forKey: OCRProvider.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: OCRProvider.defaultsKey) }
        OCRProvider.vision.save()
        let gate = TestGate()
        let ocr = TestOCRProvider(batch: makeBatch(lines: [makeLine(sourceText: "設定")]), gate: gate)
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let translator = TestTranslationProvider(translations: ["設定": "설정"])
        let coordinator = try await makeCoordinator(capture: capture, ocr: ocr, translator: translator, output: output)
        let displayed = expectation(description: "selected engine result displayed")
        output.onDisplay = { _ in displayed.fulfill() }
        capture.emit(makeImage(gray: 80), frameID: 42)
        await gate.waitUntilStarted()
        XCTAssertEqual(ocr.contexts.first?.provider, .vision)
        XCTAssertEqual(ocr.contexts.first?.captureScale, 2)
        OCRProvider.yomi.save()
        coordinator.ocrProviderChanged()
        await gate.release()
        await fulfillment(of: [displayed], timeout: 3)
        XCTAssertEqual(ocr.contexts.last?.provider, .yomi)
        XCTAssertEqual(output.frames.count, 1)
        XCTAssertEqual(translator.calls, ["設定"])
        await coordinator.stop()
    }

    func testStoppedGenerationDiscardsLateOCRResult() async throws {
        let gate = TestGate()
        let ocr = TestOCRProvider(
            batch: makeBatch(lines: [makeLine(sourceText: "設定")]), gate: gate
        )
        let translator = TestTranslationProvider(translations: ["設定": "설정"])
        let capture = TestCaptureProvider()
        let output = TestOutputSink()
        let coordinator = try await makeCoordinator(
            capture: capture, ocr: ocr, translator: translator, output: output
        )

        capture.emit(makeImage(gray: 80), frameID: 2)
        await gate.waitUntilStarted()
        let stopCountBeforeSessionStop = capture.stopCount
        await coordinator.stop()
        await gate.release()

        XCTAssertFalse(coordinator.isSessionActive)
        XCTAssertEqual(capture.stopCount, stopCountBeforeSessionStop + 1)
        XCTAssertTrue(output.frames.isEmpty)
        XCTAssertTrue(translator.calls.isEmpty)
    }

    func testNewestPendingFrameRunsAfterInFlightOCRFinishes() async throws {
        // The single-pass scheduler has no separate hybrid preview to cancel.
        let previous = UserDefaults.standard.object(forKey: OCRProvider.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: OCRProvider.defaultsKey) }
        OCRProviderChoice.vision.save()
        // Exercise full-refresh scheduling independently of partial-result reuse.
        let defaults = UserDefaults.standard
        let previousPartial = defaults.object(forKey: OCRPartialPreference.key)
        defaults.set(false, forKey: OCRPartialPreference.key)
        defer {
            if let previousPartial { defaults.set(previousPartial, forKey: OCRPartialPreference.key) }
            else { defaults.removeObject(forKey: OCRPartialPreference.key) }
        }
        let gate = TestGate()
        let ocr = TestOCRProvider(
            batch: makeBatch(lines: [makeLine(sourceText: "設定")]), gate: gate
        )
        let translator = TestTranslationProvider(translations: ["設定": "설정"])
        let capture = TestCaptureProvider()
        let output = TestOutputSink()
        let coordinator = try await makeCoordinator(
            capture: capture, ocr: ocr, translator: translator, output: output
        )
        await coordinator.setCapturePolicy(
            CapturePolicy(targetFPS: 30, realtimeOCRIntervalMilliseconds: 100)
        )

        let firstImage = makeImage(width: 32, height: 24, gray: 40)
        let newestImage = makeImage(
            width: 32, height: 24, gray: 40, changedPixel: (0, 0, 255)
        )
        let firstFrameDisplayed = expectation(description: "frame 10 is displayed")
        let newestFrameDisplayed = expectation(description: "frame 12 is displayed")
        var didFulfillFirstFrame = false
        var didFulfillNewestFrame = false
        output.onDisplay = { frame in
            if frame.frameID == 10, !didFulfillFirstFrame {
                didFulfillFirstFrame = true
                firstFrameDisplayed.fulfill()
            }
            if frame.frameID == 12, !didFulfillNewestFrame {
                didFulfillNewestFrame = true
                newestFrameDisplayed.fulfill()
            }
        }
        capture.emit(firstImage, frameID: 10)
        await gate.waitUntilStarted()
        capture.emit(newestImage, frameID: 11)
        await gate.release()

        await fulfillment(of: [firstFrameDisplayed], timeout: 2)

        // Send the replacement inside the cooldown. The wake-up must run
        // without requiring more captures after the deadline.
        capture.emit(newestImage, frameID: 12)
        await fulfillment(of: [newestFrameDisplayed], timeout: 2)
        XCTAssertEqual(output.frames.last?.frameID, 12)
        XCTAssertGreaterThanOrEqual(translator.calls.count, 2)

    }

    func testSpaceSuspensionResumesWithSameApplication() async throws {
        let capture = TestCaptureProvider()
        let (screen, selection) = try makeScreenAndSelection()
        let coordinator = SessionCoordinator(
            broker: TestTranslationProvider(translations: [:]), capture: capture,
            targetResolver: TestTargetResolver(), createsOutputWindow: false
        )
        let target = CaptureTarget.application(.init(
            processID: ProcessInfo.processInfo.processIdentifier, bundleIdentifier: "test.app", name: "Test App"
        ))
        try await coordinator.start(screen: screen, selection: selection, captureTarget: target)
        coordinatorsUnderTest.append(coordinator)

        let stops = capture.stopCount
        coordinator.setOutsideActiveSpace(true)
        for _ in 0..<200 where capture.stopCount == stops { await Task.yield() }
        XCTAssertGreaterThan(capture.stopCount, stops)
        XCTAssertEqual(capture.startCount, 1)

        coordinator.setOutsideActiveSpace(false)
        coordinator.setOutsideActiveSpace(true)
        coordinator.setOutsideActiveSpace(false)
        for _ in 0..<200 where capture.startCount == 1 { await Task.yield() }
        XCTAssertEqual(capture.startCount, 2)
        XCTAssertEqual(capture.startedTarget, target)
        XCTAssertEqual(capture.startedSelection, selection)
    }

    func testOriginalViewStopsCaptureAndResumesAtEditedSelection() async throws {
        let capture = TestCaptureProvider()
        let coordinator = try await makeCoordinator(
            capture: capture, ocr: TestOCRProvider(batch: makeBatch(lines: [])),
            translator: TestTranslationProvider(translations: [:]), output: TestOutputSink()
        )
        let previousMode = TranslationDisplayMode.load()
        defer { previousMode.save() }
        coordinator.setDisplayMode(.overlay)
        let previousStops = capture.stopCount
        coordinator.toggleOverlayOriginalView()
        XCTAssertTrue(coordinator.overlayOriginalView)
        for _ in 0..<200 where capture.stopCount == previousStops { await Task.yield() }
        XCTAssertGreaterThan(capture.stopCount, previousStops)

        let (_, selection) = try makeScreenAndSelection()
        let moved = selection.offsetBy(dx: 5, dy: 5)
        await coordinator.applySelection(moved, reevaluateTarget: false)
        coordinator.translateImmediately()
        XCTAssertEqual(capture.startCount, 1)

        coordinator.setOutsideActiveSpace(true)
        coordinator.toggleOverlayOriginalView()
        for _ in 0..<200 { await Task.yield() }
        XCTAssertFalse(coordinator.overlayOriginalView)
        XCTAssertEqual(capture.startCount, 1)

        coordinator.setOutsideActiveSpace(false)
        for _ in 0..<200 where capture.startCount == 1 { await Task.yield() }
        XCTAssertEqual(capture.startCount, 2)
        XCTAssertEqual(capture.startedSelection, moved)

        coordinator.toggleOverlayOriginalView()
        coordinator.setDisplayMode(.mirror)
        XCTAssertFalse(coordinator.overlayOriginalView)
        for _ in 0..<200 where capture.startCount == 2 { await Task.yield() }
        XCTAssertEqual(capture.startCount, 3)
    }

    func testPausedContentRevisionDiscardsLateTranslationResult() async throws {
        // The single-pass scheduler has no separate hybrid preview to cancel.
        let previous = UserDefaults.standard.object(forKey: OCRProvider.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: OCRProvider.defaultsKey) }
        OCRProviderChoice.vision.save()
        let translationGate = TestGate()
        let ocr = TestOCRProvider(batch: makeBatch(lines: [makeLine(sourceText: "設定")]))
        let translator = TestTranslationProvider(
            translations: ["設定": "설정"], gate: translationGate
        )
        let capture = TestCaptureProvider()
        let output = TestOutputSink()
        let coordinator = try await makeCoordinator(
            capture: capture, ocr: ocr, translator: translator, output: output
        )

        capture.emit(makeImage(gray: 120), frameID: 3)
        await translationGate.waitUntilStarted()
        coordinator.setPaused(true)
        await translationGate.release()

        XCTAssertTrue(coordinator.isPaused)
        XCTAssertTrue(output.frames.isEmpty)
        XCTAssertEqual(output.cancellationCount, 1)
        XCTAssertEqual(translator.calls, ["設定"])

    }

    func testModeSwitchRefreshesOnceWhileManualOrPaused() async throws {
        for manual in [true, false] {
            let capture = TestCaptureProvider(), output = TestOutputSink(), ax = TestAXProvider()
            let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]), capture: capture,
                targetResolver: TestTargetResolver(), ocr: TestOCRProvider(batch: makeBatch(lines: [])),
                ax: ax, outputSink: output, createsOutputWindow: false, translatesAXParagraphs: false)
            coordinatorsUnderTest.append(coordinator)
            let (screen, selection) = try makeScreenAndSelection()
            try await coordinator.start(screen: screen, selection: selection, captureTarget: .application(
                CaptureApplication(processID: 123, bundleIdentifier: "notion.id", name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame)))
            coordinator.setRefreshMode(manual ? .manual : .automatic)
            if !manual { coordinator.setPaused(true) }
            capture.emit(makeImage(gray: 40), frameID: 1)
            for _ in 0..<10 { await Task.yield() }
            let done = expectation(description: "one mode refresh")
            done.assertForOverFulfill = true
            coordinator.onAXExtraction = { _, _, _ in done.fulfill() }
            await coordinator.setTextExtractionMode(.ax)
            await fulfillment(of: [done], timeout: 2)
            XCTAssertEqual(coordinator.currentRefreshMode, manual ? .manual : .automatic)
            XCTAssertEqual(coordinator.isPaused, !manual)
            capture.emit(makeImage(gray: 80), frameID: 2)
            try await Task.sleep(for: .milliseconds(100))
            let calls = await ax.calls
            XCTAssertEqual(calls, 1)
            await coordinator.stop()
        }
    }

    func testAXPermissionFailureIsReportedWithoutOCRFallback() async throws {
        let capture = TestCaptureProvider(), ax = TestAXProvider(failure: .permissionDenied)
        let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]), capture: capture,
            targetResolver: TestTargetResolver(), ocr: TestOCRProvider(batch: makeBatch(lines: [])), ax: ax,
            createsOutputWindow: false, initialTextExtractionMode: .ax)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        try await coordinator.start(screen: screen, selection: selection, captureTarget: .application(
            CaptureApplication(processID: 123, bundleIdentifier: "notion.id", name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame)))
        coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
        let done = expectation(description: "permission notice")
        coordinator.onFailure = { failure in
            XCTAssertEqual(failure.permission, .accessibility)
            done.fulfill()
        }
        capture.emit(makeImage(gray: 40), frameID: 1)
        await fulfillment(of: [done], timeout: 2)
        XCTAssertTrue(coordinator.usesAXExtraction)
    }

    func testModeSwitchBeforeFirstFrameRefreshesWhileManual() async throws {
        let capture = TestCaptureProvider(), output = TestOutputSink(), ax = TestAXProvider()
        let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]), capture: capture,
            targetResolver: TestTargetResolver(), ocr: TestOCRProvider(batch: makeBatch(lines: [])), ax: ax,
            outputSink: output, createsOutputWindow: false, translatesAXParagraphs: false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        try await coordinator.start(screen: screen, selection: selection, captureTarget: .application(
            CaptureApplication(processID: 123, bundleIdentifier: "notion.id", name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame)))
        coordinator.setRefreshMode(.manual)
        await coordinator.setTextExtractionMode(.ax)
        let done = expectation(description: "first frame refresh")
        coordinator.onAXExtraction = { _, _, _ in done.fulfill() }
        capture.emit(makeImage(gray: 40), frameID: 1)
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(coordinator.currentRefreshMode, .manual)
    }

    func testRapidModeSwitchUsesLatestSelection() async throws {
        let capture = TestCaptureProvider(), output = TestOutputSink(), ax = TestAXProvider()
        let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]), capture: capture,
            targetResolver: TestTargetResolver(), ocr: TestOCRProvider(batch: makeBatch(lines: [])), ax: ax,
            outputSink: output, createsOutputWindow: false, translatesAXParagraphs: false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        try await coordinator.start(screen: screen, selection: selection, captureTarget: .application(
            CaptureApplication(processID: 123, bundleIdentifier: "notion.id", name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame)))
        coordinator.setRefreshMode(.manual)
        capture.emit(makeImage(gray: 40), frameID: 1)
        for _ in 0..<10 { await Task.yield() }
        let done = expectation(description: "latest mode refresh")
        coordinator.onAXExtraction = { _, _, _ in done.fulfill() }
        let first = Task { await coordinator.setTextExtractionMode(.ax) }
        await Task.yield()
        let second = Task { await coordinator.setTextExtractionMode(.ocr) }
        await Task.yield()
        let third = Task { await coordinator.setTextExtractionMode(.ax) }
        await first.value; await second.value; await third.value
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(coordinator.textExtractionMode, .ax)
        XCTAssertTrue(coordinator.usesAXExtraction)
    }

    func testEnglishToggleDiscardsLateResultsAndReusesLatestFrame() async throws {
        let key = EnglishTranslationPreference.defaultsKey
        let saved = UserDefaults.standard.object(forKey:key)
        defer { if let saved { UserDefaults.standard.set(saved,forKey:key) } else { UserDefaults.standard.removeObject(forKey:key) } }
        let english = "Please select a window to continue."
        let gate = TestGate(), capture = TestCaptureProvider(), output = TestOutputSink()
        let broker = TestTranslationProvider(translations:["設定":"설정",english:"영어 번역"],gate:gate)
        broker.gatedSources = [english]
        let (screen,selection) = try makeScreenAndSelection()
        let coordinator = SessionCoordinator(broker:broker,capture:capture,targetResolver:TestTargetResolver(),
            ocr:TestOCRProvider(batch:makeBatch(lines:[makeLine(sourceText:"設定"),makeLine(sourceText:english)])),
            outputSink:output,createsOutputWindow:false,initialIncludesEnglish:true)
        coordinatorsUnderTest.append(coordinator)
        try await coordinator.start(screen:screen,selection:selection,mirrorUpdateStyle:.atomic,captureTarget:.allContent)
        coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
        capture.emit(makeImage(gray:60),frameID:1)
        await gate.waitUntilStarted()
        coordinator.setIncludesEnglish(false)
        try await waitFor { output.frames.last?.translatedItems.contains(where: { $0.translatedText == "설정" }) == true }
        let count = output.frames.count
        await gate.release()
        try await Task.sleep(for:.milliseconds(80))
        XCTAssertEqual(output.frames.count,count)
        XCTAssertTrue(output.frames.allSatisfy { !$0.translatedItems.contains(where: { $0.translatedText == "영어 번역" }) })
        XCTAssertTrue(broker.options.contains(where: { $0.sourceLanguage == .english }))
        XCTAssertFalse(coordinator.includesEnglish)
        XCTAssertFalse(EnglishTranslationPreference.load())
    }

    func testEnglishTogglePreservesPauseAndAppliesOnResume() async throws {
        let key = EnglishTranslationPreference.defaultsKey
        let saved = UserDefaults.standard.object(forKey:key)
        defer { if let saved { UserDefaults.standard.set(saved,forKey:key) } else { UserDefaults.standard.removeObject(forKey:key) } }
        let english = "Please select a window to continue."
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let broker = TestTranslationProvider(translations:[english:"영어 번역"])
        let (screen,selection) = try makeScreenAndSelection()
        let coordinator = SessionCoordinator(broker:broker,capture:capture,targetResolver:TestTargetResolver(),
            ocr:TestOCRProvider(batch:makeBatch(lines:[makeLine(sourceText:english)])),
            outputSink:output,createsOutputWindow:false,initialIncludesEnglish:false)
        coordinatorsUnderTest.append(coordinator)
        try await coordinator.start(screen:screen,selection:selection,mirrorUpdateStyle:.atomic,captureTarget:.allContent)
        coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
        capture.emit(makeImage(gray:60),frameID:1)
        try await waitFor { !output.frames.isEmpty }
        XCTAssertTrue(broker.calls.isEmpty)
        coordinator.setPaused(true)
        coordinator.setIncludesEnglish(true)
        let count = output.frames.count
        try await Task.sleep(for:.milliseconds(30))
        XCTAssertTrue(coordinator.isPaused); XCTAssertEqual(output.frames.count,count)
        coordinator.setPaused(false)
        try await waitFor { output.frames.last?.translatedItems.contains(where: { $0.translatedText == "영어 번역" }) == true }
        XCTAssertTrue(broker.options.allSatisfy { $0.sourceLanguage == .english })
    }

    private func withHybridCoordinator(
        ocr: TestOCRProvider, translator: TestTranslationProvider, style: MirrorUpdateStyle = .atomic,
        partial: Bool = true, run: (SessionCoordinator, TestCaptureProvider, TestOutputSink) async throws -> Void
    ) async throws {
        let defaults = UserDefaults.standard
        let keys = OCRProfile.resetKeys + [OCRProvider.defaultsKey, OCRPartialPreference.key, OCRScrollPreference.key,
                    OCRProfile.confirmation.fullKey, OCRProfile.preview.fullKey,
                    OCRProfile.confirmation.partialKey, RefreshMode.defaultsKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        OCRProviderChoice.hybrid.save()
        defaults.set(partial, forKey: OCRPartialPreference.key)
        defaults.set(true, forKey: OCRScrollPreference.key)
        defaults.set(100, forKey: OCRProfile.confirmation.fullKey)
        defaults.set(250, forKey: OCRProfile.preview.fullKey)
        defaults.set(0, forKey: OCRProfile.confirmation.partialKey)
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let coordinator = SessionCoordinator(broker: translator, capture: capture, targetResolver: TestTargetResolver(),
            ocr: ocr, outputSink: output, createsOutputWindow: false, initialTranslationDirection: .japaneseToKorean,
            initialIncludesEnglish: false, initialTextExtractionMode: .ocr)
        coordinatorsUnderTest.append(coordinator)
        try await coordinator.start(screen: screen, selection: selection, mirrorUpdateStyle: style, captureTarget: .allContent)
        coordinator.setRefreshMode(.automatic)
        coordinator.setPaused(false)
        try await run(coordinator, capture, output)
        await coordinator.stop()
    }

    func testAdmissionIsIndependentOfEngineAndPresentation() async throws {
        typealias Page = PreviewTestPage
        let defaults = UserDefaults.standard
        let keys = OCRProfile.resetKeys + [OCRProvider.defaultsKey, AXScrollPreference.key, OCRScrollPreference.key, OCRPartialPreference.key, AXPartialPreference.key,
                    AXCoordinateCorrection.enabledKey, RefreshMode.defaultsKey, RefinementOCRPolicy.automaticStrategyKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        defaults.set(false, forKey: AXCoordinateCorrection.enabledKey)
        defaults.set(OCRExecutionStrategy.realtimeImmediately.rawValue, forKey: RefinementOCRPolicy.automaticStrategyKey)
        let (screen, selection) = try makeScreenAndSelection()
        let target = CaptureTarget.application(CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier,
            bundleIdentifier: "notion.id", name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame))
        let lines = zip(Page.sources, Page.boxes).map { source, box in
            // The fixture, AX paint and Vision all use bottom-left origins.
            RecognizedLine(sourceText: source, normalizedRect: box.applying(.init(
                scaleX: 1 / Page.bounds.width, y: 1 / Page.bounds.height)),
                confidence: 0.98, background: .lightBackground, foreground: .darkText)
        }
        for (partial, scroll) in [(true, true), (true, false), (false, true), (false, false)] {
            defaults.set(scroll, forKey: AXScrollPreference.key)
            defaults.set(partial, forKey: AXPartialPreference.key)
            for choice in [nil, .vision, .yomi, .hybrid] as [OCRProviderChoice?] {
                (choice ?? .vision).save()
                defaults.set(scroll, forKey: OCRScrollPreference.key)
                defaults.set(partial, forKey: OCRPartialPreference.key)
                for style in MirrorUpdateStyle.allCases {
                    let label = "\(choice?.rawValue ?? "AX") \(style) partial=\(partial) scroll=\(scroll)"
                    let capture = TestCaptureProvider(), output = TestOutputSink()
                    let view = NativeTranslationMirrorView(frame: Page.bounds)
                    view.setRenderingActive(true)
                    var retainedDraws = 0
                    output.onDisplay = { frame in
                        XCTAssertEqual(frame.continuity != nil, partial && style == .progressive, label)
                        view.frameSnapshot = frame
                        _ = view.presentedImageForTesting()
                        if frame.frameID == 6, !view.heldLinesForTesting.isEmpty {
                            retainedDraws += 1
                            XCTAssertEqual(view.heldLinesForTesting.map(\.line.source), [Page.sources[1]], label)
                        }
                    }
                    let ocr = TestOCRProvider(batch: makeBatch(lines: lines))
                    let ax = PreviewAXProvider(dy: 0, after: [0,1,2,3])
                    let broker = TestTranslationProvider(translations: Dictionary(uniqueKeysWithValues: zip(Page.sources, Page.translated)))
                    let coordinator = SessionCoordinator(broker: broker, capture: capture,
                        targetResolver: TestTargetResolver(), ocr: ocr, ax: ax, outputSink: output,
                        createsOutputWindow: false, initialTextExtractionMode: choice == nil ? .ax : .ocr)
                    coordinatorsUnderTest.append(coordinator)
                    try await coordinator.start(screen: screen, selection: selection, mirrorUpdateStyle: style,
                                                captureTarget: choice == nil ? target : .allContent)
                    await coordinator.setCapturePolicy(CapturePolicy(targetFPS: 12, realtimeOCRIntervalMilliseconds: 100,
                        axRefreshIntervalMilliseconds: 150, axPartialIntervalMilliseconds: 50, axSettleMilliseconds: 400))
                    coordinator.setRefreshMode(.automatic)
                    coordinator.setPaused(false)
                    capture.emit(Page.image(), frameID: 1, scale: 1)
                    try await waitFor { output.frames.last?.translatedItems.count == 4 && coordinator.automaticOCRSettled }
                    let initial = (output.frames.count, ocr.contexts.count, broker.calls.count)
                    if style == .atomic { XCTAssertEqual(initial.0, 1, label) }
                    for id in 2...5 {
                        capture.emit(Page.image(caret: id.isMultiple(of: 2)), frameID: UInt64(id), scale: 1)
                        try await waitFor {
                            coordinator.diagnosticSnapshot().events.contains {
                                $0.name == "change.analyzed" && $0.fields["frameID"] == String(id)
                            }
                        }
                    }
                    try await Task.sleep(for: .milliseconds(50))
                    XCTAssertEqual(output.frames.count, initial.0, label)
                    XCTAssertEqual(ocr.contexts.count, initial.1, label)
                    XCTAssertEqual(broker.calls.count, initial.2, label)
                    XCTAssertFalse(coordinator.diagnosticSnapshot().events.contains { $0.name == "ax.settle.armed" }, label)
                    capture.emit(Page.image(edit: 1), frameID: 6, scale: 1)
                    try await waitFor { output.frames.last?.frameID == 6 && coordinator.automaticOCRSettled }
                    let showedIntermediate = output.frames.contains {
                        $0.frameID == 6 && $0.translatedItems.filter(\.isTranslated).count < 4
                    }
                    XCTAssertEqual(retainedDraws > 0, partial && style == .progressive && showedIntermediate, label)
                    XCTAssertTrue(view.heldLinesForTesting.isEmpty, label)
                    let decisions = coordinator.diagnosticSnapshot().events.filter { $0.name == "change.analyzed" }
                    XCTAssertEqual(decisions.compactMap { $0.fields["kind"] },
                        ["initial","unchanged","unchanged","unchanged","unchanged","localOrScroll"], label)
                    if style == .atomic { XCTAssertEqual(output.frames.count, 2, label) }
                    if choice == nil { XCTAssertTrue(ocr.contexts.isEmpty, label) }
                    XCTAssertEqual(AXScrollPreference.enabled(), partial && scroll, label)
                    XCTAssertEqual(OCRScrollPreference.enabled(), partial && scroll, label)
                    if !partial || !scroll {
                        XCTAssertFalse(coordinator.diagnostics.events.contains {
                            $0.name == "ax.scroll.comparison" || $0.name == "ocr.scroll.comparison"
                        }, label)
                    }
                    if !partial {
                        XCTAssertTrue(ocr.regions.allSatisfy { $0 == nil }, label)
                        XCTAssertFalse(coordinator.diagnosticSnapshot().events.contains {
                            $0.name == "ax.partial.comparison"
                        }, label)
                    }
                    await coordinator.stop()
                }
            }
        }
    }

    func testRaisingSensitivityRechecksTheLastIgnoredEditWithoutAnotherCapture() async throws {
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let ocr = TestOCRProvider(batch: makeBatch(lines: [makeLine(sourceText: "設定")]))
        let coordinator = try await makeCoordinator(capture: capture, ocr: ocr,
            translator: TestTranslationProvider(translations: ["設定": "설정"]), output: output)
        await coordinator.setCapturePolicy(CapturePolicy(sensitivity: .normal))
        capture.emit(OCRPreviewFixture.capture(1).image, frameID: 1, scale: 1)
        try await waitFor { output.frames.last?.frameID == 1 && coordinator.automaticOCRSettled }
        capture.emit(OCRPreviewFixture.capture(2, edited: 2, tiny: true).image, frameID: 2, scale: 1)
        try await waitFor {
            coordinator.diagnosticSnapshot().events.contains {
                $0.name == "change.analyzed" && $0.fields["frameID"] == "2" && $0.fields["kind"] == "unchanged"
            }
        }
        XCTAssertEqual(output.frames.last?.frameID, 1)
        await coordinator.setCapturePolicy(CapturePolicy(sensitivity: .high))
        try await waitFor { output.frames.last?.frameID == 2 && coordinator.automaticOCRSettled }
        let draws = output.frames.count
        await coordinator.setCapturePolicy(CapturePolicy(sensitivity: .normal))
        XCTAssertEqual(output.frames.count, draws)
    }

    func testPermanentStrokeIsProcessedWithoutAnotherCapture() async throws {
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let ocr = TestOCRProvider(batch: makeBatch(lines: [makeLine(sourceText: "設定")]))
        let coordinator = try await makeCoordinator(capture: capture, ocr: ocr,
            translator: TestTranslationProvider(translations: ["設定": "설정"]), output: output)
        capture.emit(PreviewTestPage.image(), frameID: 1, scale: 1)
        try await waitFor { output.frames.last?.frameID == 1 && coordinator.automaticOCRSettled }
        capture.emit(PreviewTestPage.image(caret: true), frameID: 2, scale: 1)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(output.frames.last?.frameID, 1)
        try await waitFor { output.frames.last?.frameID == 2 && coordinator.automaticOCRSettled }
    }

    func testHybridStyleChangeDropsOldPreviewAndRespectsPause() async throws {
        let ocr = TestOCRProvider(batch: makeBatch(lines: OCRPreviewFixture.lines()))
        let translator = TestTranslationProvider(translations: [:])
        try await withHybridCoordinator(ocr: ocr, translator: translator, style: .progressive) { coordinator, capture, output in
            capture.emit(OCRPreviewFixture.capture(1).image, frameID: 1)
            try await waitFor { coordinator.automaticOCRSettled && output.frames.last?.translatedItems.count == 3 }
            coordinator.setPaused(true)
            let count = output.frames.count
            await coordinator.setMirrorUpdateStyle(.atomic)
            try await Task.sleep(for: .milliseconds(160))
            XCTAssertEqual(output.frames.count, count)
            coordinator.setPaused(false)
            try await waitFor { coordinator.automaticOCRSettled && output.frames.count > count }
            XCTAssertEqual(output.frames.count, count + 1)
            capture.emit(OCRPreviewFixture.capture(2, edited: 1).image, frameID: 2)
            try await waitFor { coordinator.automaticOCRSettled && output.frames.last?.frameID == 2 }
            XCTAssertEqual(output.frames.count, count + 2)
            await coordinator.setMirrorUpdateStyle(.progressive)
            try await waitFor { coordinator.automaticOCRSettled && output.frames.count > count + 2 }
        }
    }

    func testHybridAtomicWaitsForVisionWithoutRequestingProvisionalTranslations() async throws {
        let gate = TestGate()
        let batch = makeBatch(lines: OCRPreviewFixture.lines())
        let ocr = TestOCRProvider(batch: batch)
        ocr.byContext = { provider, _ in
            if provider == .vision { await gate.wait() }
            return batch
        }
        let translator = TestTranslationProvider(translations: ["日本語0": "처음", "日本語1": "중간", "日本語2": "끝"])
        try await withHybridCoordinator(ocr: ocr, translator: translator, style: .atomic) { coordinator, capture, output in
            capture.emit(OCRPreviewFixture.capture(1).image, frameID: 1)
            try await waitFor { ocr.contexts.contains { $0.provider == .yomi } }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(output.frames.isEmpty)
            XCTAssertTrue(translator.calls.isEmpty)
            await gate.release()
            try await waitFor { !output.frames.isEmpty && coordinator.automaticOCRSettled }
            XCTAssertEqual(output.frames.count, 1)
            XCTAssertEqual(output.frames.last?.translatedItems.count, 3)
            XCTAssertEqual(translator.calls.count, 3)
        }
    }

    func testAtomicHybridReturnRestoresOneConfirmedFrameWithoutARequestOrPreview() async throws {
        let ocr = TestOCRProvider(batch: makeBatch(lines: OCRPreviewFixture.lines()))
        let broker = TestTranslationProvider(translations: ["日本語0": "처음", "日本語1": "중간", "日本語2": "끝"])
        try await withHybridCoordinator(ocr: ocr, translator: broker, style: .atomic) { coordinator, capture, output in
            let original = OCRPreviewFixture.capture(1).image
            capture.emit(original, frameID: 1)
            try await waitFor { output.frames.last?.frameID == 1 && coordinator.automaticOCRSettled }
            capture.emit(OCRPreviewFixture.capture(2, edited: 2).image, frameID: 2)
            try await waitFor { output.frames.last?.frameID == 2 && coordinator.automaticOCRSettled }
            let count = ocr.contexts.count
            capture.emit(original, frameID: 3)
            try await waitFor { output.frames.last?.frameID == 3 && coordinator.automaticOCRSettled }
            XCTAssertEqual(output.frames.map(\.frameID), [1, 2, 3])
            XCTAssertEqual(ocr.contexts.count, count)
            XCTAssertFalse(output.frames.last?.isTransientOCR ?? true)
            XCTAssertNotNil(output.frames.last?.diagnosticContext)
            let events = coordinator.diagnosticSnapshot().events
            XCTAssertTrue(events.contains { $0.name == "ocr.restored" && $0.fields["referenceFrameID"] == "1" })
            XCTAssertFalse(events.contains { $0.name == "ocr.preview.submitted" })
        }
    }

    func testHybridRechecksEditedPixelsWhenDownsamplingMissesTheChange() async throws {
        let initial = OCRPreviewFixture.capture(1)
        let edited = OCRPreviewFixture.capture(2, edited: 2, tiny: true)
        let a = try XCTUnwrap(FrameComparisonImage.make(initial.image, frameID: 1, divisor: 16))
        let b = try XCTUnwrap(FrameComparisonImage.make(edited.image, frameID: 2, divisor: 16))
        XCTAssertEqual(b.regions(comparedTo: a), [])
        let ocr = TestOCRProvider(batch: makeBatch(lines: OCRPreviewFixture.lines()))
        try await withHybridCoordinator(ocr: ocr, translator: TestTranslationProvider(translations: [:]), style: .progressive) { coordinator, capture, output in
            await coordinator.setCapturePolicy(CapturePolicy(sensitivity: .high, realtimeOCRIntervalMilliseconds: 100))
            capture.emit(initial.image, frameID: 1)
            try await waitFor { output.frames.last?.translatedItems.count == 3 && coordinator.automaticOCRSettled }
            let start = output.frames.count
            capture.emit(edited.image, frameID: 2)
            try await waitFor { output.frames.last?.frameID == 2 && coordinator.automaticOCRSettled }
            XCTAssertEqual(output.frames[start].translatedItems.count, 2)
            XCTAssertEqual(ocr.contexts.filter { $0.provider == .vision }.count, 2)
            XCTAssertEqual(output.frames.last?.translatedItems.count, 3)
        }
    }

    func testHybridRetriesTransientVisionFailureOnceOnAStaticScreen() async throws {
        actor Attempts {
            var count = 0
            func first() -> Bool { count += 1; return count == 1 }
        }
        let attempts = Attempts()
        let batch = makeBatch(lines: OCRPreviewFixture.lines())
        let ocr = TestOCRProvider(batch: batch)
        ocr.byContext = { provider, _ in
            if provider == .vision, await attempts.first() { throw TestSessionError.translation }
            return batch
        }
        try await withHybridCoordinator(ocr: ocr, translator: TestTranslationProvider(translations: [:])) { coordinator, capture, output in
            capture.emit(OCRPreviewFixture.capture(1).image, frameID: 1)
            try await waitFor { coordinator.diagnosticSnapshot().events.contains { $0.name == "ocr.hybrid.retry" } }
            capture.emit(OCRPreviewFixture.capture(2).image, frameID: 2)
            try await waitFor { coordinator.automaticOCRSettled && output.frames.last?.translatedItems.count == 3 }
            XCTAssertEqual(ocr.contexts.filter { $0.provider == .vision }.count, 2)
            XCTAssertTrue(output.frames.last!.translatedItems.allSatisfy { $0.ocrProvider != .yomi })
        }
    }

    func testHybridExplicitRefreshSupersedesThePendingIdleTimer() async throws {
        let ocr = TestOCRProvider(batch: makeBatch(lines: OCRPreviewFixture.lines()))
        try await withHybridCoordinator(ocr: ocr, translator: TestTranslationProvider(translations: [:]), style: .progressive) { coordinator, capture, output in
            capture.emit(OCRPreviewFixture.capture(1).image, frameID: 1)
            try await waitFor { coordinator.automaticOCRSettled && output.frames.last?.translatedItems.count == 3 }
            capture.emit(OCRPreviewFixture.capture(2, shift: 30).image, frameID: 2)
            try await waitFor { output.frames.last?.frameID == 2 }
            coordinator.translateImmediately()
            try await waitFor { coordinator.automaticOCRSettled }
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(ocr.contexts.filter { $0.provider == .vision }.count, 2)
            XCTAssertTrue(coordinator.automaticOCRSettled)
        }
    }

    func testHybridUsesStrongYomiForWeakVisionOnlyOnTheSameCapture() async throws {
        let gate = TestGate()
        let early = OCRPreviewFixture.lines()
        var stable = OCRPreviewFixture.lines()
        stable[1] = RecognizedLine(sourceText: "日本語の別候補", normalizedRect: stable[1].normalizedRect,
            confidence: 0.5, background: .lightBackground, foreground: .darkText)
        let v = makeBatch(lines: stable), y = makeBatch(lines: early)
        let ocr = TestOCRProvider(batch: v)
        ocr.byContext = { provider, _ in
            if provider == .vision { await gate.wait(); return v }
            return y
        }
        let translator = TestTranslationProvider(translations: ["日本語0": "머리", "日本語1": "첫줄", "日本語2": "끝줄"])
        try await withHybridCoordinator(ocr: ocr, translator: translator, style: .progressive) { coordinator, capture, output in
            capture.emit(OCRPreviewFixture.capture(1).image, frameID: 1)
            try await waitFor { output.frames.last?.translatedItems.count == 3 }
            await gate.release()
            try await waitFor { coordinator.automaticOCRSettled }
            let items = try XCTUnwrap(output.frames.last?.translatedItems)
            XCTAssertEqual(items.map(\.id), [stable[0].id, early[1].id, stable[2].id])
            XCTAssertEqual(items.map(\.ocrProvider), [nil, .yomi, nil])
            XCTAssertFalse(translator.calls.contains("日本語の別候補"))
            XCTAssertTrue(coordinator.diagnosticSnapshot().events.contains {
                $0.name == "ocr.hybrid.reconciled" && $0.fields["replaced"] == "1"
            })
        }
    }

    func testHybridDiscardsBlockedRecognitionOnDocumentChange() async throws {
        let gate = TestGate()
        let stale = makeBatch(lines: OCRPreviewFixture.lines())
        let fresh = makeBatch(lines: [makeLine(sourceText: "新しい文書")])
        actor Responses {
            var requests = 0
            func next() -> Int { requests += 1; return requests }
        }
        let responses = Responses()
        let ocr = TestOCRProvider(batch: fresh)
        ocr.byContext = { provider, _ in
            if provider == .yomi { throw TestSessionError.translation }
            if await responses.next() == 1 { await gate.wait(); return stale }
            return fresh
        }
        let translator = TestTranslationProvider(translations: ["新しい文書": "새 문서"])
        try await withHybridCoordinator(ocr: ocr, translator: translator) { coordinator, capture, output in
            capture.emit(OCRPreviewFixture.capture(1).image, frameID: 1)
            try await waitFor { ocr.contexts.contains { $0.provider == .vision } }
            capture.emit(makeImage(width: 400, height: 300, gray: 15), frameID: 2)
            try await waitFor { output.frames.last?.translatedItems.first?.translatedText == "새 문서" }
            let drawn = output.frames.count
            await gate.release()
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(output.frames.count, drawn)
            XCTAssertEqual(translator.calls, ["新しい文書"])
            XCTAssertTrue(coordinator.automaticOCRSettled)
        }
    }

    func testHybridSettlesOnlyTheLastEditDuringTyping() async throws {
        let ocr = TestOCRProvider(batch: makeBatch(lines: OCRPreviewFixture.lines()))
        try await withHybridCoordinator(ocr: ocr, translator: TestTranslationProvider(translations: [:])) { coordinator, capture, output in
            capture.emit(OCRPreviewFixture.capture(1).image, frameID: 1)
            try await waitFor { output.frames.last?.translatedItems.count == 3 && coordinator.automaticOCRSettled }
            let before = ocr.contexts.count
            for id in 2...8 {
                capture.emit(OCRPreviewFixture.capture(UInt64(id), edited: id.isMultiple(of: 2) ? 2 : nil).image,
                             frameID: UInt64(id))
                try await Task.sleep(for: .milliseconds(50))
            }
            try await waitFor { output.frames.last?.frameID == 8 && coordinator.automaticOCRSettled }
            XCTAssertEqual(ocr.contexts.count, before + 1)
            XCTAssertEqual(ocr.contexts.last?.provider, .vision)
        }
    }

    func testHybridPublishesCompletedRowsWhileTheLastPreviewTranslationIsBlocked() async throws {
        let vision = TestGate(), middle = TestGate(), last = TestGate()
        let batch = makeBatch(lines: OCRPreviewFixture.lines())
        let ocr = TestOCRProvider(batch: batch)
        ocr.byContext = { provider, _ in
            if provider == .vision { await vision.wait() }
            return batch
        }
        let translator = TestTranslationProvider(translations: ["日本語0": "처음", "日本語1": "중간", "日本語2": "끝"])
        translator.sourceGates = ["日本語1": middle, "日本語2": last]
        try await withHybridCoordinator(ocr: ocr, translator: translator, style: .progressive) { coordinator, capture, output in
            capture.emit(OCRPreviewFixture.capture(1).image, frameID: 1)
            try await waitFor { output.frames.last?.translatedItems.map(\.translatedText) == ["처음"] }
            try await Task.sleep(for: .milliseconds(95))
            await middle.release()
            try await waitFor { output.frames.last?.translatedItems.map(\.translatedText) == ["처음", "중간"] }
            XCTAssertTrue(output.frames.last!.translatedItems.allSatisfy { $0.ocrProvider == .yomi })
            XCTAssertFalse(coordinator.automaticOCRSettled)
            await last.release()
            try await waitFor { output.frames.last?.translatedItems.count == 3 }
            await vision.release()
            try await waitFor { coordinator.automaticOCRSettled }
            XCTAssertEqual(output.frames.last?.translatedItems.map(\.translatedText), ["처음", "중간", "끝"])
        }
    }

    func testHybridEditsKeepTheOldLabelUntilVisionTranslationCompletes() async throws {
        typealias Fixture = OCRPreviewFixture
        let initial = Fixture.lines()
        let ocr = TestOCRProvider(batch: makeBatch(lines: initial))
        let gate = TestGate()
        let broker = TestTranslationProvider(translations: [
            "日本語0": "머리", "日本語1": "제출", "日本語2": "끝", "取り消す": "취소"
        ])
        broker.sourceGates["取り消す"] = gate
        try await withHybridCoordinator(ocr: ocr, translator: broker, style: .progressive) { coordinator, capture, output in
            let view = NativeTranslationMirrorView(frame: CGRect(origin: .zero, size: Fixture.size))
            view.setRenderingActive(true)
            var exposed = 0, held = 0
            output.onDisplay = { frame in
                view.frameSnapshot = frame
                _ = view.presentedImageForTesting()
                guard frame.frameID == 2 else { return }
                if view.heldLinesForTesting.contains(where: { $0.line.source == initial[1].sourceText }) {
                    held += 1
                } else if !frame.translatedItems.contains(where: { $0.isTranslated && $0.translatedText == "취소" }) {
                    exposed += 1
                }
            }
            capture.emit(Fixture.capture(1).image, frameID: 1)
            try await waitFor { coordinator.automaticOCRSettled && output.frames.last?.translatedItems.count == 3 }
            let changed = RecognizedLine(sourceText: "取り消す", normalizedRect: initial[1].normalizedRect,
                confidence: 1, background: .lightBackground, foreground: .darkText)
            let partial = makeBatch(lines: [changed])
            let full = makeBatch(lines: [initial[0], changed, initial[2]])
            ocr.byContext = { _, roi in roi == nil ? full : partial }
            capture.emit(Fixture.capture(2, edited: 1).image, frameID: 2)
            do {
                try await waitFor { broker.calls.contains("取り消す") }
                // Force an unrelated AppKit redraw while the translator is blocked.
                _ = view.presentedImageForTesting()
                XCTAssertTrue(view.heldLinesForTesting.contains { $0.changed })
                XCTAssertFalse(view.clipboardText().contains("取り消す"))
                XCTAssertFalse(view.clipboardText().contains("제출"))
            } catch {
                await gate.release()
                throw error
            }
            await gate.release()
            try await waitFor { coordinator.automaticOCRSettled && view.clipboardText().contains("취소") }
            XCTAssertGreaterThan(held, 0)
            XCTAssertEqual(exposed, 0)
            XCTAssertTrue(view.heldLinesForTesting.isEmpty)
            XCTAssertEqual(broker.calls.filter { $0 == "取り消す" }.count, 1)
        }
    }

    func testHybridYomiPreviewThenVisionKeepsValidRowsAndSkipsYomiForSmallEdit() async throws {
        let gate = TestGate()
        let vision = makeBatch(lines: OCRPreviewFixture.lines())
        let yomi = makeBatch(lines: OCRPreviewFixture.lines())
        let ocr = TestOCRProvider(batch: vision)
        ocr.byContext = { provider, _ in
            if provider == .vision { await gate.wait(); return vision }
            return yomi
        }
        let translator = TestTranslationProvider(translations: ["日本語0": "머리", "日本語1": "첫줄", "日本語2": "끝줄"])
        try await withHybridCoordinator(ocr: ocr, translator: translator, style: .progressive) { coordinator, capture, output in
            capture.emit(OCRPreviewFixture.capture(1).image, frameID: 1)
            try await waitFor { output.frames.last?.translatedItems.count == 3 }
            XCTAssertTrue(output.frames.last!.translatedItems.allSatisfy { $0.ocrProvider == .yomi })
            XCTAssertFalse(coordinator.automaticOCRSettled)
            await gate.release()
            try await waitFor { coordinator.automaticOCRSettled }
            XCTAssertEqual(output.frames.last?.translatedItems.map(\.id), vision.lines.map(\.id))
            XCTAssertFalse(output.frames.drop(while: { $0.translatedItems.isEmpty }).contains(where: { $0.translatedItems.isEmpty }))
            let before = output.frames.count
            capture.emit(OCRPreviewFixture.capture(2, edited: 2).image, frameID: 2)
            try await waitFor { output.frames.count > before && coordinator.automaticOCRSettled }
            XCTAssertEqual(output.frames[before].translatedItems.map(\.id), Array(vision.lines.prefix(2).map(\.id)))
            XCTAssertEqual(ocr.contexts.filter { $0.provider == .yomi }.count, 1)
            XCTAssertEqual(ocr.contexts.filter { $0.provider == .vision }.count, 2)
            XCTAssertEqual(OCRProviderChoice.load(), .hybrid)
        }
    }

    func testHybridLateYomiCannotOverwriteVisionOrSurviveProviderSwitch() async throws {
        let gate = TestGate()
        let vision = makeBatch(lines: OCRPreviewFixture.lines())
        let yomi = makeBatch(lines: OCRPreviewFixture.lines())
        let ocr = TestOCRProvider(batch: vision)
        ocr.byContext = { provider, _ in
            if provider == .yomi { await gate.wait(); return yomi }
            return vision
        }
        let translator = TestTranslationProvider(translations: ["日本語0": "머리", "日本語1": "첫줄", "日本語2": "끝줄"])
        try await withHybridCoordinator(ocr: ocr, translator: translator, style: .progressive) { coordinator, capture, output in
            capture.emit(OCRPreviewFixture.capture(1).image, frameID: 1)
            try await waitFor { output.frames.last?.translatedItems.map(\.id) == vision.lines.map(\.id) }
            XCTAssertTrue(ocr.contexts.contains { $0.provider == .yomi })
            OCRProvider.vision.save()
            coordinator.ocrProviderChanged()
            await gate.release()
            try await waitFor { coordinator.automaticOCRSettled }
            XCTAssertFalse(output.frames.contains { $0.translatedItems.contains { $0.ocrProvider == .yomi } })
            XCTAssertEqual(output.frames.last?.translatedItems.map(\.id), vision.lines.map(\.id))
        }
    }

    func testHybridScrollProjectsBeforeIdleAndIdenticalInputsDoNotDelayVision() async throws {
        let ocr = TestOCRProvider(batch: makeBatch(lines: OCRPreviewFixture.lines()))
        let translator = TestTranslationProvider(translations: [:])
        try await withHybridCoordinator(ocr: ocr, translator: translator, style: .progressive) { coordinator, capture, output in
            capture.emit(OCRPreviewFixture.capture(1).image, frameID: 1)
            try await waitFor { output.frames.last?.translatedItems.count == 3 && coordinator.automaticOCRSettled }
            let start = ContinuousClock.now
            let shifted = OCRPreviewFixture.capture(2, shift: -36)
            capture.emit(shifted.image, frameID: 2)
            try await waitFor { output.frames.last?.frameID == 2 }
            XCTAssertEqual(output.frames.last?.translatedItems.count, 3)
            XCTAssertEqual(ocr.contexts.filter { $0.provider == .vision }.count, 1)
            for i in 3...9 {
                try await Task.sleep(for: .milliseconds(70))
                capture.emit(shifted.image, frameID: UInt64(i))
            }
            try await waitFor { coordinator.automaticOCRSettled }
            XCTAssertLessThan(start.duration(to: .now), .milliseconds(750))
            XCTAssertEqual(ocr.contexts.filter { $0.provider == .vision }.count, 2)
            XCTAssertLessThanOrEqual(ocr.contexts.filter { $0.provider == .yomi }.count, 1)
        }
    }

    func testHybridManualRefreshOnlyUsesVisionAndYomiFailureIsNonFatal() async throws {
        let vision = makeBatch(lines: OCRPreviewFixture.lines())
        let ocr = TestOCRProvider(batch: vision)
        ocr.byContext = { provider, _ in
            if provider == .yomi { throw TestSessionError.translation }
            return vision
        }
        try await withHybridCoordinator(ocr: ocr, translator: TestTranslationProvider(translations: [:]),
                                        partial: false) { coordinator, capture, output in
            let d = UserDefaults.standard
            d.set(0.24, forKey: OCRProfile.confirmation.confidenceKey)
            d.set(0.68, forKey: OCRProfile.preview.confidenceKey)
            d.set(OCRRecognitionLanguageChoice.koreanFirst.rawValue, forKey: OCRProfile.confirmation.languageKey)
            capture.emit(OCRPreviewFixture.capture(1).image, frameID: 1)
            try await waitFor { output.frames.last?.translatedItems.count == 3 && coordinator.automaticOCRSettled }
            XCTAssertEqual(ocr.contexts.filter { $0.provider == .yomi }.count, 1)
            coordinator.setRefreshMode(.manual)
            capture.emit(OCRPreviewFixture.capture(2, edited: 1).image, frameID: 2)
            try await Task.sleep(for: .milliseconds(50))
            coordinator.translateImmediately()
            try await waitFor { output.frames.last?.frameID == 2 && coordinator.automaticOCRSettled }
            XCTAssertEqual(ocr.contexts.filter { $0.provider == .vision }.count, 2)
            XCTAssertEqual(ocr.contexts.filter { $0.provider == .yomi }.count, 1)
            for context in ocr.contexts {
                XCTAssertEqual(context.choice, .hybrid)
                XCTAssertEqual(context.minimumConfidence, context.provider == .vision ? 0.24 : 0.68)
                if context.provider == .vision { XCTAssertEqual(context.recognitionLanguageChoice, .koreanFirst) }
            }
        }
    }

    func testOCRProgressiveMovesWhileTranslationIsBlockedAndCannotRepaintAfterPause() async throws {
        let defaults = UserDefaults.standard
        let keys = OCRProfile.resetKeys + [OCRProvider.defaultsKey, OCRPartialPreference.key, OCRScrollPreference.key,
                    RefinementOCRPolicy.automaticStrategyKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        OCRProvider.vision.save()
        defaults.set(true, forKey: OCRPartialPreference.key)
        defaults.set(true, forKey: OCRScrollPreference.key)
        defaults.set(OCRExecutionStrategy.realtimeImmediately.rawValue, forKey: RefinementOCRPolicy.automaticStrategyKey)
        let capture = TestCaptureProvider(), output = TestOutputSink(), gate = TestGate()
        let translator = TestTranslationProvider(translations: ["日本語0": "상단", "日本語1": "첫줄", "日本語2": "둘째줄"], gate: gate)
        translator.gatedSources = ["日本語0"]
        let ocr = TestOCRProvider(batch: makeBatch(lines: OCRPreviewFixture.lines()))
        let (screen, selection) = try makeScreenAndSelection()
        let coordinator = SessionCoordinator(broker: translator, capture: capture, targetResolver: TestTargetResolver(),
            ocr: ocr, outputSink: output, createsOutputWindow: false, initialTranslationDirection: .japaneseToKorean,
            initialTextExtractionMode: .ocr)
        coordinatorsUnderTest.append(coordinator)
        try await coordinator.start(screen: screen, selection: selection, mirrorUpdateStyle: .progressive, captureTarget: .allContent)
        coordinator.setRefreshMode(.automatic)
        coordinator.setPaused(false)
        capture.emit(OCRPreviewFixture.capture(1).image, frameID: 1)
        try await waitFor { output.frames.last?.translatedItems.filter(\.isTranslated).count == 2 }
        capture.emit(OCRPreviewFixture.capture(2, shift: 31).image, frameID: 2)
        try await waitFor { output.frames.last?.frameID == 2 }
        let shifted = try XCTUnwrap(output.frames.last)
        XCTAssertEqual(shifted.translatedItems.map(\.translatedText), ["첫줄", "둘째줄"])
        XCTAssertEqual(ocr.contexts.count, 1)
        XCTAssertEqual(shifted.translatedItems.first?.normalizedRect.minY ?? 0, 191.0 / 300, accuracy: 1e-6)
        coordinator.setPaused(true)
        let count = output.frames.count
        await gate.release()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(output.frames.count, count)
        await coordinator.stop()
    }

    func testScrollOCRReusesVisionRecognitionForBothDisplayStyles() async throws {
        try await verifyScrollRecognition(provider: .vision)
    }

    func testScrollOCRReusesYomiRecognitionForBothDisplayStyles() async throws {
        let library = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/librearview_yomi.dylib")
        guard FileManager.default.fileExists(atPath: library.path) else {
            throw XCTSkip("Build the local Yomi bridge with scripts/build_yomi.sh before this engine integration test")
        }
        try await verifyScrollRecognition(provider: .yomi)
    }

    private func verifyScrollRecognition(provider selectedProvider: OCRProvider) async throws {
        let defaults = UserDefaults.standard
        let profile = OCRProfile.standalone(selectedProvider)
        let keys = [OCRProvider.defaultsKey, RefinementOCRPolicy.automaticStrategyKey,
                    profile.partialEnabledKey, profile.scrollEnabledKey, profile.fullKey, profile.partialKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        } }
        defaults.set(true, forKey: profile.partialEnabledKey)
        defaults.set(true, forKey: profile.scrollEnabledKey)
        defaults.set(OCRExecutionStrategy.realtimeImmediately.rawValue, forKey: RefinementOCRPolicy.automaticStrategyKey)
        for provider in [selectedProvider] {
            provider.save()
            defaults.set(100, forKey: OCRProviderSettings.intervalKey(for: provider))
            defaults.set(0, forKey: OCRProviderSettings.partialIntervalKey(for: provider))
            for style in [MirrorUpdateStyle.atomic, .progressive] {
                let capture = TestCaptureProvider(), output = TestOutputSink()
                let translator = TestTranslationProvider(translations: [:])
                let (screen, selection) = try makeScreenAndSelection()
                let coordinator = SessionCoordinator(broker: translator, capture: capture,
                    targetResolver: TestTargetResolver(), ocr: OCRService(yomi: YomiOCR(libraryURL:
                        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                            .deletingLastPathComponent().appendingPathComponent(".build/debug/librearview_yomi.dylib"))), outputSink: output,
                    createsOutputWindow: false, initialTranslationDirection: .japaneseToKorean,
                    initialTextExtractionMode: .ocr)
                coordinatorsUnderTest.append(coordinator)
                try await coordinator.start(screen: screen, selection: selection, mirrorUpdateStyle: style, captureTarget: .allContent)
                coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
                capture.emit(OCRScrollFixture.image(offset: 240), frameID: 1)
                try await waitFor { output.frames.last?.frameID == 1 && coordinator.automaticOCRSettled }
                let initial = try XCTUnwrap(output.frames.last)
                let firstIDs = Set(initial.translatedItems.map(\.id))
                let initialCalls = translator.calls.count
                capture.emit(OCRScrollFixture.image(offset: 197), frameID: 2)
                try await waitFor { output.frames.last?.frameID == 2 && coordinator.automaticOCRSettled }
                let second = try XCTUnwrap(output.frames.last)
                XCTAssertEqual(initial.ocrProvider, selectedProvider)
                XCTAssertEqual(second.ocrProvider, selectedProvider)
                let reused = second.translatedItems.filter { firstIDs.contains($0.id) }
                XCTAssertGreaterThan(reused.count, 20, "\(provider) \(style)")
                XCTAssertLessThan(translator.calls.count - initialCalls, initialCalls)
                XCTAssertTrue(coordinator.diagnosticSnapshot().events.contains { $0.name == "ocr.partial.prepared" })
                XCTAssertTrue(coordinator.diagnosticSnapshot().events.contains {
                    $0.name == "ocr.scroll.comparison" && $0.fields["deltaY"] == "43"
                })
                // Reuse must preserve fixed sidebar geometry as well as moving
                // body geometry; the corresponding IDs identify each class.
                let oldRects = Dictionary(uniqueKeysWithValues: initial.translatedItems.map { ($0.id,$0.normalizedRect) })
                XCTAssertTrue(reused.contains { $0.normalizedRect == oldRects[$0.id] })
                XCTAssertTrue(reused.contains { item in
                    guard let old = oldRects[item.id] else { return false }
                    return abs(item.normalizedRect.minY - old.minY + 43.0/1600) < 0.001
                })
                let comparisons = coordinator.diagnosticSnapshot().events.filter { $0.name == "ocr.scroll.comparison" }.count
                capture.emit(OCRScrollFixture.image(offset: 197), frameID: 3)
                try await Task.sleep(for: .milliseconds(120))
                XCTAssertEqual(coordinator.diagnosticSnapshot().events.filter { $0.name == "ocr.scroll.comparison" }.count, comparisons)
                await coordinator.stop()
            }
        }
    }

    func testPartialOCRReplacesOnlyIntersectingLinesForBothProviders() async throws {
        let defaults = UserDefaults.standard
        let keys = OCRProfile.resetKeys + [OCRProvider.defaultsKey, RefinementOCRPolicy.automaticStrategyKey,
                    "realtimeOCRIntervalMilliseconds", "ocr.yomi.minimumIntervalMilliseconds"]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) } } }
        defaults.set(OCRExecutionStrategy.realtimeImmediately.rawValue, forKey: RefinementOCRPolicy.automaticStrategyKey)
        defaults.set(100, forKey: "realtimeOCRIntervalMilliseconds")
        defaults.set(100, forKey: "ocr.yomi.minimumIntervalMilliseconds")
        for provider in OCRProvider.allCases {
            provider.save()
            defaults.set(true, forKey: OCRProfile.standalone(provider).partialEnabledKey)
            for style in [MirrorUpdateStyle.atomic, .progressive] {
                let first = RecognizedLine(sourceText: "価格一", normalizedRect: CGRect(x: 0.1, y: 0.7, width: 0.2, height: 0.05), confidence: 1, background: .lightBackground, foreground: .darkText)
                let unchanged = RecognizedLine(sourceText: "在庫", normalizedRect: CGRect(x: 0.6, y: 0.2, width: 0.2, height: 0.05), confidence: 1, background: .lightBackground, foreground: .darkText)
                let replacement = RecognizedLine(sourceText: "価格二", normalizedRect: first.normalizedRect, confidence: 1, background: .lightBackground, foreground: .darkText)
                let extra = (0..<8).map { row in
                    RecognizedLine(sourceText: "設定を保存して次のページへ進みます", normalizedRect: CGRect(x: 0.6, y: 0.32 + Double(row) * 0.07, width: 0.3, height: 0.025), confidence: 1, background: .lightBackground, foreground: .darkText)
                }
                let initial = makeBatch(lines: [first, unchanged] + extra)
                let changed = makeBatch(lines: [replacement])
                let ocr = TestOCRProvider(batch: initial)
                ocr.batchForROI = { roi in roi == nil ? initial : changed }
                let capture = TestCaptureProvider(), output = TestOutputSink()
                let translator = TestTranslationProvider(translations: ["価格一":"가격1", "価格二":"가격2", "在庫":"재고"])
                let (screen, selection) = try makeScreenAndSelection()
                let coordinator = SessionCoordinator(broker: translator, capture: capture, targetResolver: TestTargetResolver(), ocr: ocr, outputSink: output, createsOutputWindow: false)
                coordinatorsUnderTest.append(coordinator)
                try await coordinator.start(screen: screen, selection: selection, mirrorUpdateStyle: style, captureTarget: .allContent)
                coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
                func pixels(_ patch: UInt8? = nil, background: UInt8 = 40) -> CGImage {
                    var values = [UInt8](repeating: background, count: 1000 * 1000)
                    if let patch { for y in 260..<290 { for x in 120..<280 { values[y*1000+x] = patch } } }
                    return CGImage(width: 1000, height: 1000, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: 1000,
                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                        provider: CGDataProvider(data: Data(values) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
                }
                let image = pixels()
                capture.emit(image, frameID: 1)
                try await waitFor { coordinator.automaticOCRSettled && output.frames.last?.translatedItems.count == 10 }
                try await Task.sleep(for: .milliseconds(130))
                capture.emit(pixels(180), frameID: 2)
                try await waitFor { coordinator.automaticOCRSettled && output.frames.last?.translatedItems.contains { $0.translatedText == "가격2" } == true }
                XCTAssertEqual(output.frames.last?.translatedItems.count, 10)
                XCTAssertEqual(output.frames.last?.ocrProvider, provider)
                XCTAssertTrue(output.frames.last?.translatedItems.contains { $0.id == unchanged.id } == true)
                XCTAssertEqual(translator.calls.filter { $0 == "在庫" }.count, 1)
                XCTAssertEqual(ocr.regions.count, 2)
                XCTAssertNotNil(ocr.regions.last!)
                let empty = makeBatch(lines: [])
                let deleted = makeBatch(lines: initial.lines.filter { $0.id != first.id })
                ocr.batchForROI = { roi in roi == nil ? deleted : empty }
                try await Task.sleep(for: .milliseconds(130))
                capture.emit(pixels(220), frameID: 3)
                try await waitFor { coordinator.automaticOCRSettled && output.frames.last?.frameID == 3 && output.frames.last?.translatedItems.count == 9 }
                XCTAssertEqual(output.frames.last?.translatedItems.first?.id, unchanged.id)
                XCTAssertNil(ocr.regions.last!, "Empty replacement must be verified by full OCR")
                // An ROI failure must not commit a half-replacement; full fallback restores a coherent result.
                ocr.batchForROI = { roi in if roi != nil { throw TestSessionError.captureStart }; return initial }
                try await Task.sleep(for: .milliseconds(130))
                capture.emit(pixels(255), frameID: 4)
                try await waitFor { coordinator.automaticOCRSettled && output.frames.last?.frameID == 4 && output.frames.last?.translatedItems.count == 10 }
                XCTAssertNil(ocr.regions.last!)
                // A scene-wide pixel change must use full recognition.
                try await Task.sleep(for: .milliseconds(130))
                capture.emit(pixels(background: 120), frameID: 5)
                try await waitFor { coordinator.automaticOCRSettled && output.frames.last?.frameID == 5 && output.frames.last?.translatedItems.count == 10 }
                XCTAssertNil(ocr.regions.last!)
                // Identical pixels must not create an OCR storm.
                let before = ocr.regions.count
                capture.emit(pixels(background: 120), frameID: 6)
                try await Task.sleep(for: .milliseconds(150))
                XCTAssertEqual(ocr.regions.count, before)
                // A new narrow pixel change wakes OCR after idle; the configured ROI failure still falls back.
                // The projected frame can arrive while the failed ROI is still in flight.
                capture.emit(pixels(220, background: 120), frameID: 7)
                try await waitFor { coordinator.automaticOCRSettled && output.frames.last?.frameID == 7 }
                XCTAssertEqual(ocr.regions.count, before + 2)
                if ocr.regions.count > before { XCTAssertNotNil(ocr.regions[before]) }
                XCTAssertNil(ocr.regions.last!)
                XCTAssertEqual(output.frames.last?.translatedItems.count, 10)
                await coordinator.stop()
            }
        }
    }

    func testVisionUnsupportedPartialProfilesUseFullInterval() async throws {
        let defaults = UserDefaults.standard
        let profileKeys = [OCRMode.realtime, .refinement].flatMap { mode in
            ["engine","level","minimumTextHeight","revision","languageCorrection","autoLanguage","imageScale"].map { "ocr.\(mode.rawValue)." + $0 }
        }
        let partialKey = OCRProfile(.vision).partialEnabledKey
        let keys = profileKeys + [OCRProvider.defaultsKey, partialKey,
            OCRProviderSettings.intervalKey(for:.vision), OCRProviderSettings.visionPartialIntervalKey,
            RefinementOCRPolicy.automaticStrategyKey, RefinementOCRPolicy.manualStrategyKey,
            RefinementOCRPolicy.alwaysRunKey, RefinementOCRPolicy.confidenceThresholdKey,
            RefinementOCRPolicy.delayMillisecondsKey]
        let saved = keys.map { defaults.object(forKey:$0) }
        defer { for (key,value) in zip(keys,saved) {
            if let value {defaults.set(value,forKey:key)} else {defaults.removeObject(forKey:key)}
        } }
        OCRProvider.vision.save()
        defaults.set(true, forKey: partialKey)
        defaults.set(500,forKey:OCRProviderSettings.intervalKey(for:.vision))
        defaults.set(0,forKey:OCRProviderSettings.visionPartialIntervalKey)
        let line = makeLine(sourceText:"設定項目の説明文")
        for strategy in [OCRExecutionStrategy.realtimeImmediately, .refinementImmediately] {
            RefinementOCRPolicy(automaticStrategy:strategy).save()
            OCRSettings.defaultProfile(for:.refinement).save(mode:.refinement)
            OCRSettings(usesLanguageCorrection:!OCRSettings.defaultUsesLanguageCorrection).save(mode:.realtime)
            let capture = TestCaptureProvider(), output = TestOutputSink()
            let ocr = TestOCRProvider(batch:makeBatch(lines:[line]))
            let coordinator = try await makeCoordinator(capture:capture,ocr:ocr,
                translator:TestTranslationProvider(translations:["設定項目の説明文":"설정 설명"]),output:output)
            let first = makeImage(width:1000,height:1000,gray:40)
            capture.emit(first,frameID:1)
            try await waitFor {output.frames.count == 1 && coordinator.automaticOCRSettled}
            var pixels = [UInt8](repeating:40,count:1000*1000)
            for y in 260..<290 {for x in 120..<280 {pixels[y*1000+x]=180}}
            let changed = CGImage(width:1000,height:1000,bitsPerComponent:8,bitsPerPixel:8,bytesPerRow:1000,
                space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.none.rawValue),
                provider:CGDataProvider(data:Data(pixels) as CFData)!,decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
            capture.emit(changed,frameID:2)
            try await waitFor {coordinator.diagnosticSnapshot().events.contains {
                $0.name == "ocr.interval.wait" && $0.fields["kind"] == "full"
            }}
            try await waitFor {output.frames.last?.frameID == 2 && coordinator.automaticOCRSettled}
            XCTAssertEqual(ocr.regions.count,2)
            XCTAssertTrue(ocr.regions.allSatisfy {$0 == nil})
            let mode = strategy == .refinementImmediately ? "refinement":"realtime"
            XCTAssertTrue(coordinator.diagnosticSnapshot().events.contains {
                $0.name == "ocr.finished" && $0.fields["ocrMode"] == mode
            })
            await coordinator.stop()
        }
    }

    func testVisionIdleRefinementBypassesAutomaticFullInterval() async throws {
        let defaults = UserDefaults.standard
        let keys = OCRProfile.resetKeys + [OCRProvider.defaultsKey, OCRPartialPreference.key,
            OCRProviderSettings.intervalKey(for: .vision), OCRProviderSettings.visionPartialIntervalKey,
            RefinementOCRPolicy.automaticStrategyKey, RefinementOCRPolicy.manualStrategyKey,
            RefinementOCRPolicy.alwaysRunKey, RefinementOCRPolicy.confidenceThresholdKey,
            RefinementOCRPolicy.delayMillisecondsKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key,value) in zip(keys,saved) {
            if let value { defaults.set(value,forKey:key) } else { defaults.removeObject(forKey:key) }
        } }
        OCRProvider.vision.save()
        defaults.set(true,forKey:OCRPartialPreference.key)
        defaults.set(2000,forKey:OCRProviderSettings.intervalKey(for: .vision))
        defaults.set(2000,forKey:OCRProviderSettings.visionPartialIntervalKey)
        RefinementOCRPolicy(automaticStrategy:.realtimeThenRefinement,
            alwaysRun:true,delayMilliseconds:50).save()
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let ocr = TestOCRProvider(batch:makeBatch(lines:[makeLine(sourceText:"設定")]))
        let coordinator = try await makeCoordinator(capture:capture,ocr:ocr,
            translator:TestTranslationProvider(translations:["設定":"설정"]),output:output)
        let image = makeImage(width:1000,height:1000,gray:80)
        capture.emit(image,frameID:1)
        try await waitFor { output.frames.count == 1 && coordinator.automaticOCRSettled }
        try await Task.sleep(for:.milliseconds(80))
        let started = ContinuousClock.now
        capture.emit(image,frameID:2)
        try await waitFor { coordinator.diagnosticSnapshot().events.contains {
            $0.name == "ocr.finished" && $0.fields["ocrMode"] == "refinement"
        } }
        XCTAssertLessThan(started.duration(to:.now),.milliseconds(1000))
        XCTAssertNil(ocr.regions.last!)
        XCTAssertEqual(ocr.regions.count, 2, "Run realtime OCR followed by one idle refinement")
        capture.emit(image, frameID: 3)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(ocr.regions.count, 2, "Unchanged frames must not repeat idle refinement")
        await coordinator.stop()
    }

    func testYomiSeparateIntervalsWakeLatestFrameAndThrottleFailedPartial() async throws {
        try await verifySeparateIntervals(provider: .yomi)
    }
    func testVisionSeparateIntervalsWakeLatestFrameAndThrottleFailedPartial() async throws {
        try await verifySeparateIntervals(provider: .vision)
    }
    private func verifySeparateIntervals(provider: OCRProvider) async throws {
        let defaults = UserDefaults.standard
        let keys = OCRProfile.resetKeys + [OCRPartialPreference.key, OCRProvider.defaultsKey, OCRProviderSettings.partialIntervalKey(for: provider),
                    OCRProviderSettings.intervalKey(for: .vision), OCRProviderSettings.intervalKey(for: .yomi), RefinementOCRPolicy.automaticStrategyKey]
        let saved = keys.map { defaults.object(forKey:$0) }
        defer { for (key,value) in zip(keys,saved) { if let value {defaults.set(value,forKey:key)} else {defaults.removeObject(forKey:key)} } }
        provider.save()
        defaults.set(true,forKey:OCRPartialPreference.key)
        defaults.set(100,forKey:OCRProviderSettings.partialIntervalKey(for: provider))
        defaults.set(500,forKey:OCRProviderSettings.intervalKey(for: provider))
        let first = RecognizedLine(sourceText:"価格一",normalizedRect:CGRect(x:0.1,y:0.7,width:0.2,height:0.05),confidence:1,background:.lightBackground,foreground:.darkText)
        let next = RecognizedLine(sourceText:"価格二",normalizedRect:first.normalizedRect,confidence:1,background:.lightBackground,foreground:.darkText)
        let extra = (0..<8).map { row in RecognizedLine(sourceText:"設定項目の説明文",normalizedRect:CGRect(x:0.6,y:0.2+Double(row)*0.07,width:0.3,height:0.025),confidence:1,background:.lightBackground,foreground:.darkText) }
        let initial = makeBatch(lines:[first]+extra), changed = makeBatch(lines:[next])
        let ocr = TestOCRProvider(batch:initial)
        ocr.batchForROI = { roi in roi == nil ? initial : changed }
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let coordinator = try await makeCoordinator(capture:capture,ocr:ocr,translator:TestTranslationProvider(translations:["価格一":"가격1","価格二":"가격2"]),output:output)
        func image(_ value:UInt8, background:UInt8 = 40) -> CGImage {
            var values = [UInt8](repeating:background,count:1000*1000)
            for y in 260..<290 {for x in 120..<280 {values[y*1000+x]=value}}
            return CGImage(width:1000,height:1000,bitsPerComponent:8,bitsPerPixel:8,bytesPerRow:1000,
                space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.none.rawValue),provider:CGDataProvider(data:Data(values) as CFData)!,decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
        }
        capture.emit(image(40),frameID:1)
        try await waitFor {output.frames.last?.translatedItems.count == 9}
        capture.emit(image(180),frameID:2)
        try await waitFor {coordinator.diagnosticSnapshot().events.contains {$0.name == "ocr.interval.wait" && $0.fields["kind"] == "partial"}}
        capture.emit(image(200),frameID:3)
        // No more captures: the timer must wake, consume the latest pixels and use ROI.
        try await waitFor {output.frames.last?.frameID == 3}
        XCTAssertFalse(output.frames.contains {$0.frameID == 2})
        XCTAssertEqual(ocr.regions.count,2)
        XCTAssertNotNil(ocr.regions.last!)
        ocr.batchForROI = { roi in if roi != nil {throw TestSessionError.captureStart};return initial }
        capture.emit(image(240),frameID:4)
        try await waitFor {coordinator.diagnosticSnapshot().events.contains {$0.name == "ocr.partial.fallback"}}
        XCTAssertEqual(output.frames.last?.frameID,3)
        capture.emit(image(255),frameID:5)
        try await waitFor {output.frames.last?.frameID == 5}
        XCTAssertNil(ocr.regions.last!)
        XCTAssertFalse(output.frames.contains {$0.frameID == 4})
        XCTAssertEqual(ocr.regions.count,4)
        try await waitFor {coordinator.automaticOCRSettled}
        defaults.set(1000,forKey:OCRProviderSettings.partialIntervalKey(for: provider))
        ocr.batchForROI = {roi in roi == nil ? initial : changed}
        let waits = coordinator.diagnosticSnapshot().events.filter {$0.name == "ocr.interval.wait"}.count
        capture.emit(image(180),frameID:6)
        try await waitFor {coordinator.diagnosticSnapshot().events.filter {$0.name == "ocr.interval.wait"}.count > waits}
        let manualStart = ContinuousClock.now
        coordinator.translateImmediately()
        try await waitFor {output.frames.last?.frameID == 6 && coordinator.automaticOCRSettled}
        XCTAssertLessThan(manualStart.duration(to:.now), .milliseconds(500))
        XCTAssertNil(ocr.regions.last!)
        let beforePause = ocr.regions.count
        let waitsBeforePause = coordinator.diagnosticSnapshot().events.filter {$0.name == "ocr.interval.wait"}.count
        capture.emit(image(220),frameID:7)
        try await waitFor {coordinator.diagnosticSnapshot().events.filter {$0.name == "ocr.interval.wait"}.count > waitsBeforePause}
        coordinator.setPaused(true)
        capture.emit(image(255),frameID:8)
        try await Task.sleep(for:.milliseconds(1100))
        XCTAssertEqual(ocr.regions.count,beforePause)
        coordinator.setPaused(false)
        try await waitFor {output.frames.last?.frameID == 8 && coordinator.automaticOCRSettled}
        XCTAssertNil(ocr.regions.last!)
        let sceneWaits = coordinator.diagnosticSnapshot().events.filter {$0.name == "ocr.interval.wait"}.count
        capture.emit(image(180),frameID:9)
        try await waitFor {coordinator.diagnosticSnapshot().events.filter {$0.name == "ocr.interval.wait"}.count > sceneWaits}
        let sceneStart = ContinuousClock.now
        capture.emit(makeImage(width:1000,height:1000,gray:120),frameID:10)
        try await waitFor {output.frames.last?.frameID == 10}
        // An urgent full update follows the 500ms full deadline, not the 1000ms partial deadline.
        XCTAssertLessThan(sceneStart.duration(to:.now), .milliseconds(850))
        XCTAssertNil(ocr.regions.last!)
        try await waitFor {coordinator.automaticOCRSettled}
        defaults.set(0,forKey:OCRProviderSettings.partialIntervalKey(for: provider))
        let crossing = RecognizedLine(sourceText:"境界",normalizedRect:CGRect(x:0,y:0.7,width:1,height:0.05),confidence:1,background:.lightBackground,foreground:.darkText)
        let crossingBatch = makeBatch(lines:[crossing])
        ocr.batchForROI = {roi in roi == nil ? initial : crossingBatch}
        let beforeBoundary = ocr.regions.count
        capture.emit(image(180,background:120),frameID:11)
        try await waitFor {output.frames.last?.frameID == 11}
        XCTAssertEqual(ocr.regions.count,beforeBoundary+2)
        XCTAssertNil(ocr.regions.last!)
        XCTAssertFalse(output.frames.last?.ocrDebugItems.contains {$0.rawText == "境界"} == true)
        try await waitFor {coordinator.automaticOCRSettled}
        defaults.set(2000,forKey:OCRProviderSettings.partialIntervalKey(for:provider))
        let beforeSwitchWaits = coordinator.diagnosticSnapshot().events.filter {$0.name == "ocr.interval.wait"}.count
        capture.emit(image(240,background:120),frameID:12)
        try await waitFor {coordinator.diagnosticSnapshot().events.filter {$0.name == "ocr.interval.wait"}.count > beforeSwitchWaits}
        let other: OCRProvider = provider == .vision ? .yomi : .vision
        defaults.set(2000,forKey:OCRProviderSettings.intervalKey(for:other))
        let beforeSwitch = ocr.contexts.count, switchStart = ContinuousClock.now
        other.save();coordinator.ocrProviderChanged()
        try await waitFor {ocr.contexts.last?.provider == other && coordinator.automaticOCRSettled}
        XCTAssertLessThan(switchStart.duration(to:.now),.milliseconds(500))
        XCTAssertEqual(ocr.contexts.count,beforeSwitch+1)
        XCTAssertNil(ocr.regions.last!)
        await coordinator.stop()
    }

    private func makeCoordinator(
        capture: TestCaptureProvider,
        ocr: TestOCRProvider,
        translator: TestTranslationProvider,
        output: TestOutputSink
    ) async throws -> SessionCoordinator {
        let (screen, selection) = try makeScreenAndSelection()
        let coordinator = SessionCoordinator(
            broker: translator, capture: capture, targetResolver: TestTargetResolver(),
            ocr: ocr, outputSink: output, createsOutputWindow: false
        )
        try await coordinator.start(
            screen: screen, selection: selection, mirrorUpdateStyle: .atomic,
            captureTarget: .allContent
        )
        coordinatorsUnderTest.append(coordinator)
        coordinator.setRefreshMode(.automatic)
        coordinator.setPaused(false)
        return coordinator
    }

    func testNewestStartWinsWhenCapturePreparationIsInFlight() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let gate = TestGate()
        capture.startGate = gate
        let coordinator = makeHeadlessCoordinator(capture: capture)
        let first = Task { try await coordinator.start(screen: screen, selection: selection) }
        await gate.waitUntilStarted()
        let secondSelection = selection.offsetBy(dx: 40, dy: 15)
        let second = Task { try await coordinator.start(screen: screen, selection: secondSelection) }
        for _ in 0..<10 { await Task.yield() }
        await gate.release()
        do { try await first.value; XCTFail("Superseded startup must be cancelled") }
        catch { XCTAssertTrue(error is CancellationError) }
        try await second.value
        XCTAssertEqual(capture.startedSelection, secondSelection)
        XCTAssertEqual(coordinator.sessionState, .running)
    }

    private func waitFor(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testClipboardAndLiveMirrorHaveIndependentWindowsAndLifetimes() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let liveTranslator = TestTranslationProvider(translations: ["日本語": "실시간"])
        let live = SessionCoordinator(broker: liveTranslator, capture: capture,
            targetResolver: TestTargetResolver(), ocr: TestOCRProvider(batch: makeBatch(lines: [makeLine(sourceText: "日本語")])))
        coordinatorsUnderTest.append(live)
        try await live.start(screen: screen, selection: selection, initialDockingState: .undocked,
                             initialDisplayMode: .mirror, mirrorUpdateStyle: .atomic, captureTarget: .allContent)
        let mirror = try XCTUnwrap(NSApp.windows.compactMap { $0 as? TranslationMirrorWindow }
            .first { live.isTranslationSessionKeyWindow($0) })
        let translator = TestTranslationProvider(translations: ["日本語": "클립보드"])
        let name = "ClipboardSession." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let clipboard = ClipboardTranslationCoordinator(screen: screen, defaults: defaults, makeTranslator: { _ in translator })
        defer { clipboard.close() }
        clipboard.present(.text("日本語"))
        try await waitFor { clipboard.state == .completed }
        XCTAssertTrue(mirror.isVisible)
        XCTAssertTrue(clipboard.window.isVisible)
        XCTAssertFalse(live.isTranslationSessionKeyWindow(clipboard.window))
        XCTAssertFalse(clipboard.window.owns(mirror))
        XCTAssertTrue(clipboard.window.performShortcut(.translationDirection))
        try await waitFor { clipboard.state == .noTarget }
        XCTAssertEqual(live.currentTranslationDirection, .japaneseToKorean)
        XCTAssertEqual(clipboard.options.direction, .koreanToJapanese)
        clipboard.close()
        XCTAssertTrue(mirror.isVisible)
        XCTAssertTrue(live.isSessionActive)
        XCTAssertEqual(capture.stopCount, 0)
        let reopened = ClipboardTranslationCoordinator(screen: screen, defaults: defaults, makeTranslator: { _ in translator })
        defer { reopened.close() }
        XCTAssertEqual(reopened.options.direction, .koreanToJapanese)
        reopened.present(.text("日本語"))
        try await waitFor { reopened.state == .noTarget }
        XCTAssertTrue(reopened.window.performShortcut(.translationDirection))
        try await waitFor { reopened.state == .completed }
        capture.emit(makeImage(width: 320, height: 200, gray: 190), frameID: 1)
        try await waitFor { !liveTranslator.calls.isEmpty }
        XCTAssertEqual(liveTranslator.calls.first, "日本語")
        await live.stop()
        XCTAssertFalse(live.isSessionActive)
        XCTAssertFalse(mirror.isVisible)
        XCTAssertTrue(reopened.window.isVisible)
        XCTAssertEqual(reopened.window.mirrorView.clipboardText(), "클립보드")
    }

    func testSelectionDragFreezesBothPresentationsUntilFinalCaptureForEveryEngine() async throws {
        let defaults = UserDefaults.standard
        let keys = [OCRProvider.defaultsKey, RefreshMode.defaultsKey, AXCoordinateCorrection.enabledKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        defaults.set(true, forKey: AXCoordinateCorrection.enabledKey)
        let (screen, selection) = try makeScreenAndSelection()
        let source = PreviewTestPage.image()
        let target = CaptureTarget.application(CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier,
            bundleIdentifier: "notion.id", name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame))
        for style in MirrorUpdateStyle.allCases {
            for provider in OCRProviderChoice.allCases.map(Optional.some) + [nil] {
                let isAX = provider == nil
                (provider ?? .vision).save()
                let capture = TestCaptureProvider(), output = TestOutputSink()
                let broker = TestTranslationProvider(translations: ["日本語": "번역"])
                let ax = TestAXProvider(snapshot: try renderableAXFixture())
                let ocr = TestOCRProvider(batch: makeBatch(lines: [makeLine(sourceText: "日本語")]))
                let coordinator = SessionCoordinator(broker: broker, capture: capture, targetResolver: TestTargetResolver(),
                    ocr: ocr, ax: ax, outputSink: output, createsOutputWindow: false,
                    initialTextExtractionMode: isAX ? .ax : .ocr)
                coordinatorsUnderTest.append(coordinator)
                try await coordinator.start(screen: screen, selection: selection, mirrorUpdateStyle: style,
                    captureTarget: isAX ? target : .allContent)
                coordinator.setRefreshMode(.automatic)
                coordinator.setPaused(false)
                capture.emit(source, frameID: 1)
                try await waitFor { output.frames.last?.frameID == 1 && !broker.calls.isEmpty && coordinator.automaticOCRSettled }
                let draws = output.frames.count, requests = broker.calls.count
                let recognitions = ocr.contexts.count, collections = await ax.calls
                let moved = selection.offsetBy(dx: 12, dy: 0)
                coordinator.handleInteractiveSelectionChange(rect: moved, screen: screen, change: .move(delta: CGPoint(x: 12, y: 0)),
                    finished: false, synchronizeBorder: true)
                capture.emit(source, frameID: 2)
                try await Task.sleep(for: .milliseconds(30))
                var resized = moved
                resized.size.width += 20
                coordinator.handleInteractiveSelectionChange(rect: resized, screen: screen, change: .resize(.right),
                    finished: false, synchronizeBorder: false)
                capture.emit(makeImage(gray: 30), frameID: 3)
                try await Task.sleep(for: .milliseconds(50))
                XCTAssertTrue(capture.regionUpdates.isEmpty)
                XCTAssertFalse(coordinator.translateImmediately())
                let gate = TestGate()
                capture.regionGate = gate
                coordinator.handleInteractiveSelectionChange(rect: resized, screen: screen, change: .resize(.right),
                    finished: true, synchronizeBorder: false)
                try await waitFor { !capture.regionUpdates.isEmpty }
                capture.emit(source, frameID: 4)
                try await Task.sleep(for: .milliseconds(30))
                let duringDrag = await ax.calls
                XCTAssertEqual(duringDrag, collections)
                XCTAssertEqual(ocr.contexts.count, recognitions)
                XCTAssertEqual(broker.calls.count, requests)
                XCTAssertEqual(output.frames.count, draws)
                XCTAssertEqual(capture.regionUpdates, [resized])
                XCTAssertEqual(capture.stopCount, 0)
                await gate.release()
                try await waitFor { coordinator.diagnosticSnapshot().state["acceptingFrames"] == "true" }
                capture.emit(source, frameID: 5)
                try await waitFor { output.frames.last?.frameID == 5 && coordinator.automaticOCRSettled }
                if isAX {
                    let requests = await ax.requests
                    XCTAssertEqual(requests.count, collections + 1)
                    XCTAssertEqual(requests.map(\.trackGeometryObservations), [false, false])
                    XCTAssertFalse(coordinator.diagnosticSnapshot().events.contains { $0.name == "ax.yomi_alignment" })
                } else {
                    XCTAssertGreaterThan(ocr.contexts.count, recognitions)
                }
                await coordinator.stop()
            }
        }
    }

    func testAXManualRefreshUsesNativeGeometryForEachNewSelection() async throws {
        let defaults = UserDefaults.standard
        let keys = [AXCoordinateCorrection.enabledKey, RefreshMode.defaultsKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        defaults.set(true, forKey: AXCoordinateCorrection.enabledKey)
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider(), ax = TestAXProvider(snapshot: try renderableAXFixture())
        let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: ["日本語": "번역"]),
            capture: capture, targetResolver: TestTargetResolver(), ax: ax, createsOutputWindow: false,
            initialTextExtractionMode: .ax)
        coordinatorsUnderTest.append(coordinator)
        try await coordinator.start(screen: screen, selection: selection, captureTarget: .application(
            CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier, bundleIdentifier: "notion.id",
                               name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame)))
        coordinator.setRefreshMode(.manual)
        for id in [1, 2, 3] as [UInt64] {
            if id == 3 {
                let moved = selection.offsetBy(dx: 12, dy: 0)
                coordinator.handleInteractiveSelectionChange(rect: moved, screen: screen,
                    change: .move(delta: CGPoint(x: 12, y: 0)), finished: true, synchronizeBorder: true)
                try await waitFor {
                    capture.regionUpdates == [moved] && coordinator.diagnosticSnapshot().state["acceptingFrames"] == "true"
                }
            }
            capture.emit(PreviewTestPage.image(), frameID: id)
            try await waitFor { coordinator.diagnostics.events.contains {
                $0.name == "capture.received" && $0.fields["frameID"] == String(id)
            } }
            XCTAssertTrue(coordinator.translateImmediately())
            try await waitFor { coordinator.latestAXTranslation?.frame.frameID == id && coordinator.automaticOCRSettled }
        }
        let requests = await ax.requests
        XCTAssertEqual(requests.map(\.trackGeometryObservations), [false, true, false])
    }

    func testSelectionDragDiscardsLateTranslationAndRespectsManualAndPausedModes() async throws {
        let defaults = UserDefaults.standard
        let keys = [OCRProvider.defaultsKey, RefreshMode.defaultsKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        OCRProviderChoice.vision.save()
        let (screen, selection) = try makeScreenAndSelection()
        for manual in [true, false] {
            let gate = TestGate()
            let broker = TestTranslationProvider(translations: ["設定": "설정"], gate: gate)
            let capture = TestCaptureProvider(), output = TestOutputSink()
            let ocr = TestOCRProvider(batch: makeBatch(lines: [makeLine(sourceText: "設定")]))
            let coordinator = try await makeCoordinator(capture: capture, ocr: ocr, translator: broker, output: output)
            capture.emit(makeImage(gray: 20), frameID: 1)
            try await waitFor { !broker.calls.isEmpty }
            let moved = selection.offsetBy(dx: 15, dy: 0)
            let change = RegionBorderController.Change.move(delta: CGPoint(x: 15, y: 0))
            coordinator.handleInteractiveSelectionChange(rect: moved, screen: screen, change: change,
                finished: false, synchronizeBorder: false)
            await gate.release()
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(output.frames.isEmpty)
            if manual { coordinator.setRefreshMode(.manual) } else { coordinator.setPaused(true) }
            coordinator.handleInteractiveSelectionChange(rect: moved, screen: screen, change: change,
                finished: true, synchronizeBorder: false)
            try await waitFor { capture.regionUpdates == [moved] && coordinator.diagnosticSnapshot().state["acceptingFrames"] == "true" }
            capture.emit(makeImage(gray: 100), frameID: 2)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(ocr.contexts.count, 1)
            XCTAssertTrue(output.frames.isEmpty)
            if manual { XCTAssertTrue(coordinator.translateImmediately()) } else { coordinator.setPaused(false) }
            try await waitFor { output.frames.last?.frameID == 2 }
            await coordinator.stop()
        }
    }

    func testSelectionDragSupersedesPendingRegionAndRecoversFromLostMouseUp() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let ocr = TestOCRProvider(batch: makeBatch(lines: [makeLine(sourceText: "設定")]))
        let coordinator = try await makeCoordinator(capture: capture, ocr: ocr,
            translator: TestTranslationProvider(translations: ["設定": "설정"]), output: output)
        let gate = TestGate()
        capture.regionGate = gate
        func drag(_ dx: CGFloat, finished: Bool) {
            coordinator.handleInteractiveSelectionChange(rect: selection.offsetBy(dx: dx, dy: 0), screen: screen,
                change: .move(delta: CGPoint(x: dx, y: 0)), finished: finished, synchronizeBorder: true)
        }
        drag(0, finished: true)
        drag(10, finished: false)
        drag(10, finished: true)
        try await waitFor { capture.regionUpdates.count == 1 }
        drag(20, finished: false)
        await gate.release()
        try await Task.sleep(for: .milliseconds(30))
        capture.emit(makeImage(gray: 50), frameID: 1)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(ocr.contexts.isEmpty)
        drag(20, finished: true)
        try await waitFor { capture.regionUpdates.count == 2 && coordinator.diagnosticSnapshot().state["acceptingFrames"] == "true" }
        XCTAssertEqual(capture.regionUpdates, [10, 20].map { selection.offsetBy(dx: $0, dy: 0) })
        capture.emit(makeImage(gray: 60), frameID: 2)
        try await waitFor { output.frames.last?.frameID == 2 && coordinator.automaticOCRSettled }

        drag(30, finished: false)
        coordinator.setOutsideActiveSpace(true)
        coordinator.setOutsideActiveSpace(false)
        try await waitFor { capture.startCount == 2 && coordinator.diagnosticSnapshot().state["acceptingFrames"] == "true" }
        XCTAssertEqual(capture.startedSelection, selection.offsetBy(dx: 30, dy: 0))
        capture.emit(makeImage(gray: 80), frameID: 3)
        try await waitFor { output.frames.last?.frameID == 3 }
    }

    func testSelectionCancellationPreservesRefreshPauseAndApplicationTarget() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let previousRefresh = RefreshMode.load()
        defer { previousRefresh.save() }
        let target = CaptureTarget.application(.init(processID: ProcessInfo.processInfo.processIdentifier,
            bundleIdentifier: "test.app", name: "Test App"))
        for mode in [RefreshMode.automatic, .manual] {
            for paused in [false, true] {
                let capture = TestCaptureProvider(), output = TestOutputSink()
                let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]),
                    capture: capture, targetResolver: TestTargetResolver(),
                    ocr: TestOCRProvider(batch: makeBatch(lines: [])), outputSink: output, createsOutputWindow: false)
                coordinatorsUnderTest.append(coordinator)
                try await coordinator.start(screen: screen, selection: selection, captureTarget: target)
                coordinator.setRefreshMode(mode)
                coordinator.setPaused(paused)
                let token = try XCTUnwrap(coordinator.suspendForSelection())
                try await waitFor { coordinator.selectionTiming?.captureStoppedAt != nil }
                coordinator.resumeAfterSelection(token: token)
                try await waitFor { coordinator.selectionTiming?.resumedAt != nil }
                XCTAssertEqual(coordinator.currentRefreshMode, mode)
                XCTAssertEqual(coordinator.isPaused, paused)
                XCTAssertEqual(capture.startedTarget, target)
                XCTAssertEqual(capture.startedSelection, selection)
                XCTAssertTrue(output.frames.isEmpty)
                await coordinator.stop()
            }
        }
    }

    func testSelectionDiscardsLateTranslationAndFramesUntilResume() async throws {
        let gate = TestGate(), capture = TestCaptureProvider(), output = TestOutputSink()
        let coordinator = try await makeCoordinator(capture: capture,
            ocr: TestOCRProvider(batch: makeBatch(lines: [makeLine(sourceText: "設定")])),
            translator: TestTranslationProvider(translations: ["設定": "설정"], gate: gate), output: output)
        capture.emit(makeImage(gray: 60), frameID: 1)
        await gate.waitUntilStarted()
        let count = output.frames.count
        let token = try XCTUnwrap(coordinator.suspendForSelection())
        capture.emit(makeImage(gray: 70), frameID: 2)
        await gate.release()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(output.frames.count, count)
        coordinator.resumeAfterSelection(token: token)
        try await waitFor { coordinator.selectionTiming?.resumedAt != nil }
        let displayed = expectation(description: "New frame after cancellation")
        output.onDisplay = { if $0.frameID == 3 { displayed.fulfill() } }
        capture.emit(makeImage(gray: 90), frameID: 3)
        await fulfillment(of: [displayed], timeout: 3)
    }

    func testSelectionDuringPendingCaptureCanCancelAndRestoreStartup() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider(), gate = TestGate()
        capture.startGate = gate
        let coordinator = makeHeadlessCoordinator(capture: capture)
        let starting = Task { try await coordinator.start(screen: screen, selection: selection) }
        await gate.waitUntilStarted()
        let token = try XCTUnwrap(coordinator.suspendForSelection())
        coordinator.resumeAfterSelection(token: token)
        await gate.release()
        do { try await starting.value; XCTFail("Suspended startup must be cancelled") }
        catch { XCTAssertTrue(error is CancellationError) }
        try await waitFor { coordinator.sessionState == .running }
        XCTAssertEqual(capture.startCount, 2)
        XCTAssertEqual(capture.stopCount, 1)
        XCTAssertEqual(capture.startedSelection, selection)
    }

    func testCancellationDuringStartupPreservesTheAlreadyResolvedTarget() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider(), resolver = TestTargetResolver(), gate = TestGate()
        let app = CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier,
            bundleIdentifier: "test.app", name: "Test App")
        resolver.resolution = CaptureTargetResolution(target: .application(app), candidate: app)
        capture.startGate = gate
        let coordinator = makeHeadlessCoordinator(capture: capture, resolver: resolver)
        let starting = Task { try await coordinator.start(screen: screen, selection: selection) }
        await gate.waitUntilStarted()
        let token = try XCTUnwrap(coordinator.suspendForSelection())
        resolver.resolution = CaptureTargetResolution(target: .allContent, candidate: nil)
        coordinator.resumeAfterSelection(token: token)
        await gate.release()
        do { try await starting.value; XCTFail("Suspended startup must be cancelled") }
        catch { XCTAssertTrue(error is CancellationError) }
        try await waitFor { coordinator.sessionState == .running }
        XCTAssertEqual(capture.startedTarget, .application(app))
        XCTAssertEqual(resolver.calls, 1)
    }

    func testSelectionDuringPendingDiscoveryCanBeReplaced() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider(), resolver = TestTargetResolver(), gate = TestGate()
        resolver.gate = gate
        let coordinator = makeHeadlessCoordinator(capture: capture, resolver: resolver)
        let starting = Task { try await coordinator.start(screen: screen, selection: selection) }
        await gate.waitUntilStarted()
        let token = try XCTUnwrap(coordinator.suspendForSelection())
        resolver.gate = nil
        let replacement = Task { try await coordinator.start(screen: screen,
            selection: selection.offsetBy(dx: 35, dy: 10), selectionToken: token) }
        await gate.release()
        do { try await starting.value; XCTFail("Superseded discovery must be cancelled") }
        catch { XCTAssertTrue(error is CancellationError) }
        try await replacement.value
        XCTAssertEqual(capture.startCount, 1)
        XCTAssertEqual(capture.startedSelection, selection.offsetBy(dx: 35, dy: 10))
    }

    func testStopInvalidatesSelectionCancellationAndCompletion() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let coordinator = makeHeadlessCoordinator(capture: capture)
        try await coordinator.start(screen: screen, selection: selection)
        let token = try XCTUnwrap(coordinator.suspendForSelection())
        await coordinator.stop()
        coordinator.resumeAfterSelection(token: token)
        do {
            try await coordinator.start(screen: screen, selection: selection, selectionToken: token)
            XCTFail("A closed session must reject its stale selection")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(capture.startCount, 1)
        XCTAssertEqual(coordinator.sessionState, .idle)
    }

    func testStaleSelectionCancellationDoesNotResumeNewerSelection() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let coordinator = makeHeadlessCoordinator(capture: capture)
        try await coordinator.start(screen: screen, selection: selection)
        let first = try XCTUnwrap(coordinator.suspendForSelection())
        coordinator.resumeAfterSelection(token: first)
        let second = try XCTUnwrap(coordinator.suspendForSelection())
        coordinator.resumeAfterSelection(token: first)
        XCTAssertTrue(coordinator.isSessionSuspendedForSelection)
        try await waitFor { coordinator.selectionTiming?.captureStoppedAt != nil }
        XCTAssertEqual(capture.startCount, 1)
        coordinator.resumeAfterSelection(token: second)
        try await waitFor { capture.startCount == 2 }
    }

    func testSelectionCancellationDoesNotLiftOtherSuspensionReasons() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]),
            capture: capture, targetResolver: TestTargetResolver(), createsOutputWindow: false)
        coordinatorsUnderTest.append(coordinator)
        try await coordinator.start(screen: screen, selection: selection)
        coordinator.setOutsideActiveSpace(true)
        let token = try XCTUnwrap(coordinator.suspendForSelection())
        coordinator.resumeAfterSelection(token: token)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(capture.startCount, 1)
        coordinator.setOutsideActiveSpace(false)
        try await waitFor { capture.startCount == 2 }
    }

    func testSelectionDiscardsLateAXAndResumesSameBoundTarget() async throws {
        let gate = TestGate(), ax = TestAXProvider(gate: gate)
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]), capture: capture,
            targetResolver: TestTargetResolver(), ocr: TestOCRProvider(batch: makeBatch(lines: [])),
            ax: ax, outputSink: output, createsOutputWindow: false, translatesAXParagraphs: false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        let target = CaptureTarget.application(CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier,
            bundleIdentifier: "notion.id", name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame))
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen: screen, selection: selection, captureTarget: target)
        coordinator.setRefreshMode(.automatic)
        coordinator.setPaused(false)
        capture.emit(makeImage(gray: 40), frameID: 1)
        await gate.waitUntilStarted()
        let token = try XCTUnwrap(coordinator.suspendForSelection())
        await gate.release()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(coordinator.latestAXSnapshot)
        coordinator.resumeAfterSelection(token: token)
        try await waitFor { coordinator.selectionTiming?.resumedAt != nil }
        let done = expectation(description: "AX resumes on new frame")
        coordinator.onAXExtraction = { _, _, id in if id == 2 { done.fulfill() } }
        capture.emit(makeImage(gray: 50), frameID: 2)
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(capture.startedTarget, target)
    }

    func testSelectionCancellationPreservesOriginalViewSuspension() async throws {
        let capture = TestCaptureProvider()
        let coordinator = try await makeCoordinator(capture: capture, ocr: TestOCRProvider(batch: makeBatch(lines: [])),
            translator: TestTranslationProvider(translations: [:]), output: TestOutputSink())
        let previousMode = TranslationDisplayMode.load()
        defer { previousMode.save() }
        coordinator.setDisplayMode(.overlay)
        coordinator.toggleOverlayOriginalView()
        let token = try XCTUnwrap(coordinator.suspendForSelection())
        coordinator.resumeAfterSelection(token: token)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(coordinator.overlayOriginalView)
        XCTAssertEqual(capture.startCount, 1)
        coordinator.toggleOverlayOriginalView()
        try await waitFor { capture.startCount == 2 }
    }

    func testUnavailableTargetOnCancellationNeverFallsBackToAllContent() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let coordinator = makeHeadlessCoordinator(capture: capture)
        let target = CaptureTarget.application(.init(processID: ProcessInfo.processInfo.processIdentifier,
            bundleIdentifier: "test.app", name: "Test App"))
        try await coordinator.start(screen: screen, selection: selection, captureTarget: target)
        let token = try XCTUnwrap(coordinator.suspendForSelection())
        try await waitFor { coordinator.selectionTiming?.captureStoppedAt != nil }
        capture.startError = TranslatorError.captureApplicationUnavailable("Test App")
        let failure = expectation(description: "Resume failure is retained in result surface")
        coordinator.onFailure = { _ in failure.fulfill() }
        coordinator.resumeAfterSelection(token: token)
        await fulfillment(of: [failure], timeout: 2)
        XCTAssertEqual(capture.startedTarget, target)
        XCTAssertEqual(capture.startCount, 2)
        capture.startError = nil
    }

    func testTrackingDiagnosticsKeepFailureSeparateFromExportTimeCheck() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let pid = ProcessInfo.processInfo.processIdentifier
        var processChecks = 0
        let probe = WindowTrackingProbe(process: { _ in
            processChecks += 1
            return processChecks == 1 ? .lookupFailed : .running
        }, window: { owner, window in
            XCTAssertEqual(owner, pid)
            XCTAssertEqual(window, 86)
            return .visible(selection)
        })
        let coordinator = makeHeadlessCoordinator(capture: capture, trackingProbe: probe)
        let target = CaptureTarget.application(.init(processID: pid, bundleIdentifier: "test.tracking",
            name: "PRIVATE_NAME", anchorWindowID: 86, anchorWindowFrame: selection))
        try await coordinator.start(screen: screen, selection: selection, captureTarget: target)
        try await waitFor { capture.stopCount == 1 }
        XCTAssertEqual(processChecks, 1)

        let snapshot = coordinator.diagnosticSnapshot()
        XCTAssertEqual(processChecks, 2)
        XCTAssertEqual(snapshot.state["trackingTaskActive"], "false")
        XCTAssertEqual(snapshot.state["trackingProcess"], "lookupFailed")
        XCTAssertEqual(snapshot.state["trackingPIDCheck"], "exists")
        XCTAssertEqual(snapshot.state["trackingWindow"], "visible")
        XCTAssertEqual(snapshot.state["trackingBadgeReason"], "lookupFailed")
        XCTAssertEqual(snapshot.state["captureTransitionReason"], "target.lookupFailed")
        XCTAssertEqual(snapshot.state["snapshotProcess"], "running")
        XCTAssertEqual(snapshot.state["snapshotPIDCheck"], "exists")
        XCTAssertEqual(snapshot.state["snapshotWindow"], "visible")
        XCTAssertEqual(snapshot.state["waitingForTargetWindow"], "true")
        XCTAssertEqual(snapshot.state["captureSuspended"], "true")
        XCTAssertEqual(snapshot.state["acceptingFrames"], "false")
        XCTAssertEqual(capture.startCount, 1, "Diagnostic probes must not restart capture")

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manifest = try DiagnosticBundleWriter.writeFolder(snapshot, options: .init(includesContent: false), to: folder)
        XCTAssertEqual(manifest.state["trackingProcess"], "lookupFailed")
        XCTAssertEqual(manifest.state["snapshotProcess"], "running")
        let log = try String(contentsOf: folder.appendingPathComponent("events.jsonl"), encoding: .utf8)
        XCTAssertFalse(log.contains("PRIVATE_NAME"))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try log.split(separator: "\n").map { try decoder.decode(DiagnosticEvent.self, from: Data($0.utf8)) }
        XCTAssertEqual(events.first { $0.name == "tracking.wait" }?.fields["reason"], "lookupFailed")
        XCTAssertEqual(events.first { $0.name == "tracking.badge" }?.fields["trackingBadgeReason"], "lookupFailed")
        XCTAssertEqual(events.first { $0.name == "capture.suspend" }?.fields["trackingTaskActive"], "false")
    }

    func testTrackingDiagnosticsOnlyLogChangesDuringPolling() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        var lookups = 0
        let probe = WindowTrackingProbe(process: { _ in .running }, window: { _, _ in
            lookups += 1
            return lookups <= 2 ? .queryFailed : .unavailable(.missing)
        })
        let coordinator = makeHeadlessCoordinator(capture: capture, trackingProbe: probe)
        let target = CaptureTarget.application(.init(processID: ProcessInfo.processInfo.processIdentifier,
            bundleIdentifier: "test.tracking", name: "Test", anchorWindowID: 86, anchorWindowFrame: selection))
        try await coordinator.start(screen: screen, selection: selection, captureTarget: target)
        try await waitFor { lookups >= 3 }
        let events = coordinator.diagnostics.events.filter { $0.name == "tracking.observed" }
        XCTAssertEqual(events.compactMap { $0.fields["trackingWindow"] }, ["queryFailed", "missing"])
        XCTAssertTrue(events.allSatisfy { $0.fields["trackingPIDCheck"] == "notChecked" })
    }

    func testTrackingDiagnosticsDistinguishTerminationAndOffscreenWindow() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let probe = WindowTrackingProbe(process: { _ in .terminated },
                                        window: { _, _ in .unavailable(.offscreen) })
        let coordinator = makeHeadlessCoordinator(capture: capture, trackingProbe: probe)
        let target = CaptureTarget.application(.init(processID: Int32.max, bundleIdentifier: "test.tracking",
            name: "Test", anchorWindowID: 86, anchorWindowFrame: selection))
        try await coordinator.start(screen: screen, selection: selection, captureTarget: target)
        try await waitFor { capture.stopCount == 1 }
        let snapshot = coordinator.diagnosticSnapshot()
        XCTAssertEqual(snapshot.state["trackingProcess"], "terminated")
        XCTAssertEqual(snapshot.state["trackingPIDCheck"], "missing")
        XCTAssertEqual(snapshot.state["trackingWindow"], "offscreen")
        XCTAssertEqual(snapshot.state["trackingBadgeReason"], "terminated")
        XCTAssertEqual(snapshot.state["captureTransitionReason"], "target.terminated")
        try await coordinator.start(screen: screen, selection: selection)
        let reset = coordinator.diagnosticSnapshot()
        XCTAssertEqual(reset.state["trackingProcess"], "notChecked")
        XCTAssertEqual(reset.state["trackingBadgeReason"], "hidden")
        XCTAssertEqual(reset.state["snapshotProcess"], "notChecked")
        XCTAssertEqual(reset.state["captureTransitionReason"], "none")
    }

    func testTerminatedTargetOnCancellationRemainsScopedWithoutRestartingCapture() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let coordinator = makeHeadlessCoordinator(capture: capture)
        let target = CaptureTarget.application(.init(processID: Int32.max,
            bundleIdentifier: "test.terminated", name: "Terminated App"))
        try await coordinator.start(screen: screen, selection: selection, captureTarget: target)
        let token = try XCTUnwrap(coordinator.suspendForSelection())
        try await waitFor { coordinator.selectionTiming?.captureStoppedAt != nil }
        coordinator.resumeAfterSelection(token: token)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(capture.startCount, 1)
        XCTAssertEqual(coordinator.diagnosticSnapshot().state["targetBundleID"], "test.terminated")
        XCTAssertEqual(coordinator.diagnosticSnapshot().state["acceptingFrames"], "false")
        XCTAssertTrue(coordinator.isSessionActive)
    }

    func testAccessibilityRevocationSuspendsAndRestoresSameCaptureTarget() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let coordinator = makeHeadlessCoordinator(capture: capture)
        let target = CaptureTarget.application(.init(processID: ProcessInfo.processInfo.processIdentifier,
            bundleIdentifier: "test.accessibility", name: "Permission test"))
        try await coordinator.start(screen: screen, selection: selection, captureTarget: target)
        coordinator.setAccessibilityPermissionAvailable(false)
        try await waitFor { capture.stopCount == 1 }
        XCTAssertTrue(coordinator.isSessionActive)
        let token = coordinator.suspendForSelection()
        coordinator.resumeAfterSelection(token: token)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(capture.startCount, 1)
        coordinator.setAccessibilityPermissionAvailable(true)
        try await waitFor { capture.startCount == 2 }
        XCTAssertEqual(capture.startedTarget, target)
        XCTAssertEqual(capture.startedSelection, selection)
        await coordinator.stop()
        let starts = capture.startCount
        coordinator.setAccessibilityPermissionAvailable(false)
        coordinator.setAccessibilityPermissionAvailable(true)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(capture.startCount, starts, "Restoring permission must not restart a stopped session")
    }

    func testAccessibilityRevocationDuringStartupWaitsAndKeepsSession() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider(), gate = TestGate()
        capture.startGate = gate
        let coordinator = makeHeadlessCoordinator(capture: capture)
        let starting = Task { try await coordinator.start(screen: screen, selection: selection) }
        await gate.waitUntilStarted()
        coordinator.setAccessibilityPermissionAvailable(false)
        XCTAssertEqual(capture.stopCount, 0)
        await gate.release()
        try await starting.value
        try await waitFor { capture.stopCount == 1 }
        XCTAssertTrue(coordinator.isSessionActive)
        XCTAssertEqual(capture.startCount, 1)
        coordinator.setAccessibilityPermissionAvailable(true)
        try await waitFor { capture.startCount == 2 }
        XCTAssertEqual(capture.startedSelection, selection)
    }

    private func makeHeadlessCoordinator(
        capture: TestCaptureProvider, resolver: TestTargetResolver = TestTargetResolver(),
        trackingProbe: WindowTrackingProbe = .init()
    ) -> SessionCoordinator {
        let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]),
            capture: capture, targetResolver: resolver,
            ocr: TestOCRProvider(batch: makeBatch(lines: [])), createsOutputWindow: false, trackingProbe: trackingProbe)
        coordinatorsUnderTest.append(coordinator)
        return coordinator
    }

    private func makeScreenAndSelection() throws -> (NSScreen, CGRect) {
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        application.finishLaunching()
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            throw XCTSkip("AppKit 화면이 없는 환경에서는 SessionCoordinator 통합 테스트를 실행할 수 없습니다.")
        }
        guard screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] is NSNumber else {
            throw XCTSkip("디스플레이 식별자가 없는 AppKit 화면입니다.")
        }

        let selection = CGRect(
            x: screen.visibleFrame.minX + 20, y: screen.visibleFrame.minY + 20,
            width: min(320, screen.visibleFrame.width - 40),
            height: min(200, screen.visibleFrame.height - 40)
        )
        return (screen, selection)
    }

    private func makeBatch(lines: [RecognizedLine]) -> OCRService.RecognitionBatch {
        OCRService.RecognitionBatch(
            lines: lines, debugItems: [], rawObservationCount: lines.count,
            missingCandidateCount: 0, confidenceRejected: []
        )
    }

    private func makeLine(sourceText: String) -> RecognizedLine {
        RecognizedLine(
            sourceText: sourceText, normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.2),
            confidence: 0.95, background: .lightBackground, foreground: .darkText
        )
    }

    private func makeImage(
        width: Int = 1, height: Int = 1, gray: UInt8, changedPixel: (Int, Int, UInt8)? = nil
    ) -> CGImage {
        var pixels = [UInt8](repeating: gray, count: width * height)
        if let changedPixel,
           changedPixel.0 >= 0, changedPixel.0 < width,
           changedPixel.1 >= 0, changedPixel.1 < height {
            pixels[changedPixel.1 * width + changedPixel.0] = changedPixel.2
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }
}
#endif
