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
    var startGate: TestGate?
    var stopGate: TestGate?
    var startError: Error?
    let stillImage: CGImage?
    private var onFrame: (@Sendable (CGImage, UInt64, UInt64) -> Void)?

    init(startError: Error? = nil, stillImage: CGImage? = nil) {
        self.startError = startError
        self.stillImage = stillImage
    }

    func start(
        displayID: CGDirectDisplayID, screenFrame: CGRect, backingScale: CGFloat,
        selection: CGRect, target: CaptureTarget, policy: CapturePolicy,
        onFrame: @escaping @Sendable (CGImage, UInt64, UInt64) -> Void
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
    ) async throws {}

    func updateTarget(displayID: CGDirectDisplayID, target: CaptureTarget) async throws {}

    func stop() async {
        stopCount += 1
        if let stopGate { await stopGate.wait() }
        onFrame = nil
    }

    func captureStill() async throws -> (CGImage, UInt64, UInt64)? {
        stillImage.map { ($0, 100, DispatchTime.now().uptimeNanoseconds) }
    }

    func emit(_ image: CGImage, frameID: UInt64, receivedAt: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        onFrame?(image, frameID, receivedAt)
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
    let batch: OCRService.RecognitionBatch
    let gate: TestGate?
    let gatedWidth: Int?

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
        return batch
    }
}

private actor TestAXProvider: SessionAXProvider {
    var requestID:UUID?
    var calls = 0
    var lastRequest: AXExtractionRequest?
    var scrollMotionCalls = 0
    var scrollCorrectionRequests: [AXExtractionRequest] = []
    var scrollMotionGate: TestGate?

    func setScrollMotionGate(_ gate: TestGate) { scrollMotionGate = gate }

    func scrollMotion(from sourceID: UUID, to request: AXExtractionRequest) async -> AXScrollMotion? {
        scrollMotionCalls += 1
        guard let scrollMotionGate else { return nil }
        await scrollMotionGate.wait()
        let geometry = AXScrollGeometry(viewport: request.selectionRegion, exclusions: [])
        return AXScrollMotion(displacement: 5, previous: geometry, current: geometry, cpuNanoseconds: 0)
    }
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
        lastRequest = request
        if request.scrollCoordinateDisplacement != nil { scrollCorrectionRequests.append(request) }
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
    var failingSources: Set<String>
    private(set) var calls: [String] = []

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
        try await translate(source)
    }

    func translate(_ source: String) async throws -> String {
        calls.append(source)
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
            let coordinator = SessionCoordinator(broker:TestTranslationProvider(translations:[:],gate:gate),capture:capture,
                targetResolver:TestTargetResolver(),ocr:TestOCRProvider(batch:makeBatch(lines:[])),
                ax:TestAXProvider(snapshot:try translatedAXFixture()),outputSink:output,createsOutputWindow:false,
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
        await gate.release()
        await fulfillment(of:[first],timeout:2)
        try await Task.sleep(for:.milliseconds(120))
        capture.emit(changed,frameID:12)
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

    func testAXScrollFeaturesDefaultToDisabledForBothMethods() async throws {
        let defaults = UserDefaults.standard
        let key = AppDefaults.axScrollPreviewKey
        let correctionKey = AppDefaults.axScrollCoordinateCorrectionKey
        let previous = defaults.object(forKey: key)
        let previousCorrection = defaults.object(forKey: correctionKey)
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: correctionKey)
        defer {
            defaults.set(previous, forKey: key)
            defaults.set(previousCorrection, forKey: correctionKey)
        }

        for method in [AXScrollMethod.ax, .pixel] {
            let capture = TestCaptureProvider()
            let ax = TestAXProvider(snapshot: try translatedAXFixture())
            let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]), capture: capture,
                targetResolver: TestTargetResolver(), ocr: TestOCRProvider(batch: makeBatch(lines: [])),
                ax: ax, outputSink: TestOutputSink(), createsOutputWindow: false)
            coordinatorsUnderTest.append(coordinator)
            let (screen, selection) = try makeScreenAndSelection()
            await coordinator.setTextExtractionMode(.ax)
            try await coordinator.start(screen: screen, selection: selection, captureTarget: .application(
                CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier, bundleIdentifier: "notion.id",
                                   name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame)))
            await coordinator.setCapturePolicy(CapturePolicy(axScrollMethod: method))
            coordinator.setRefreshMode(.automatic)
            coordinator.setPaused(false)
            let translated = expectation(description: "AX translation with \(method)")
            coordinator.onAXTranslation = { _ in translated.fulfill() }
            capture.emit(makeImage(gray: 40), frameID: 10)
            await fulfillment(of: [translated], timeout: 2)
            let lastRequest = await ax.lastRequest
            let request = try XCTUnwrap(lastRequest)
            XCTAssertFalse(request.retainScrollAnchors)
            XCTAssertFalse(request.readsScrollAnchorPositions)
            XCTAssertFalse(request.trackScrollCoordinates)
            XCTAssertNil(request.scrollCoordinateDisplacement)
            let motionCalls = await ax.scrollMotionCalls
            XCTAssertEqual(motionCalls, 0)
            await coordinator.stop()
        }
    }

    func testAXScrollCorrectionDisabledWhileReadingMotionUsesAnUncorrectedRequest() async throws {
        let defaults = UserDefaults.standard
        let key = AppDefaults.axScrollPreviewKey
        let correctionKey = AppDefaults.axScrollCoordinateCorrectionKey
        let previous = defaults.object(forKey: key)
        let previousCorrection = defaults.object(forKey: correctionKey)
        defaults.set(false, forKey: key)
        defaults.set(true, forKey: correctionKey)
        defer {
            defaults.set(previous, forKey: key)
            defaults.set(previousCorrection, forKey: correctionKey)
        }

        let gate = TestGate()
        let capture = TestCaptureProvider()
        let ax = TestAXProvider(snapshot: try translatedAXFixture())
        await ax.setScrollMotionGate(gate)
        let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]), capture: capture,
            targetResolver: TestTargetResolver(), ocr: TestOCRProvider(batch: makeBatch(lines: [])),
            ax: ax, outputSink: TestOutputSink(), createsOutputWindow: false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen: screen, selection: selection, captureTarget: .application(
            CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier, bundleIdentifier: "notion.id",
                               name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame)))
        await coordinator.setCapturePolicy(CapturePolicy(axRefreshIntervalMilliseconds: 100,
                                                         axSettleMilliseconds: 1000, axScrollMethod: .ax))
        coordinator.setRefreshMode(.automatic)
        coordinator.setPaused(false)
        let initial = expectation(description: "initial translation")
        let motion = expectation(description: "scroll motion query started")
        let updated = expectation(description: "uncorrected translation")
        let observer = Task {
            await gate.waitUntilStarted()
            motion.fulfill()
        }
        defer { observer.cancel() }
        coordinator.onAXTranslation = { value in
            if value.frame.frameID == 10 { initial.fulfill() }
            if value.frame.frameID == 11 {
                XCTAssertFalse(value.frame.appliesScrollCoordinateCorrection)
                updated.fulfill()
            }
        }
        capture.emit(makeImage(width: 32, height: 24, gray: 40), frameID: 10)
        await fulfillment(of: [initial], timeout: 2)
        try await Task.sleep(for: .milliseconds(120))
        capture.emit(makeImage(width: 32, height: 24, gray: 40, changedPixel: (0, 0, 255)), frameID: 11)
        await fulfillment(of: [motion], timeout: 2)
        defaults.set(false, forKey: correctionKey)
        coordinator.scrollOptionsChanged()
        await gate.release()
        await fulfillment(of: [updated], timeout: 2)
        let lastRequest = await ax.lastRequest
        let request = try XCTUnwrap(lastRequest)
        XCTAssertFalse(request.retainScrollAnchors)
        XCTAssertNil(request.scrollCoordinateDisplacement)
    }

    func testAXScrollCorrectionUsesAXDisplacementWithoutPreviewAndPreservesStableRefresh() async throws {
        try await verifyAXScrollCorrectionAndStableRefresh(method: .ax)
    }

    func testAXScrollCorrectionUsesPixelDisplacementWithoutPreviewAndPreservesStableRefresh() async throws {
        try await verifyAXScrollCorrectionAndStableRefresh(method: .pixel)
    }

    private func verifyAXScrollCorrectionAndStableRefresh(method: AXScrollMethod) async throws {
        let defaults = UserDefaults.standard
        let key = AppDefaults.axScrollPreviewKey
        let correctionKey = AppDefaults.axScrollCoordinateCorrectionKey
        let previous = defaults.object(forKey: key)
        let previousCorrection = defaults.object(forKey: correctionKey)
        defaults.set(false, forKey: key)
        defaults.set(true, forKey: correctionKey)
        defer {
            defaults.set(previous, forKey: key)
            defaults.set(previousCorrection, forKey: correctionKey)
        }

        func image(shift: Int) throws -> CGImage {
            let context = try XCTUnwrap(CGContext(data: nil, width: 320, height: 480,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 480))
            for index in 0..<37 {
                let y = index * 13 + (index * index) % 11 - shift
                context.setFillColor(gray: CGFloat(index % 5) / 10, alpha: 1)
                context.fill(CGRect(x: (index * 23) % 110, y: y, width: 164 + index % 27, height: 4 + index % 3))
            }
            if shift != 0 {
                context.setFillColor(gray: 0.8, alpha: 1)
                context.fill(CGRect(x: 0, y: 185, width: 45, height: 34))
            }
            return try XCTUnwrap(context.makeImage())
        }

        let gate = TestGate()
        await gate.release()
        let capture = TestCaptureProvider()
        let ax = TestAXProvider(snapshot: try translatedAXFixture(complete: true))
        await ax.setScrollMotionGate(gate)
        let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]), capture: capture,
            targetResolver: TestTargetResolver(), ocr: TestOCRProvider(batch: makeBatch(lines: [])),
            ax: ax, outputSink: TestOutputSink(), createsOutputWindow: false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen: screen, selection: selection, captureTarget: .application(
            CaptureApplication(processID: ProcessInfo.processInfo.processIdentifier, bundleIdentifier: "notion.id",
                               name: "Notion", anchorWindowID: 42, anchorWindowFrame: screen.frame)))
        await coordinator.setCapturePolicy(CapturePolicy(axRefreshIntervalMilliseconds: 100,
                                                         axSettleMilliseconds: 300, axScrollMethod: method))
        coordinator.setRefreshMode(.automatic)
        coordinator.setPaused(false)
        let initial = expectation(description: "initial translation")
        let corrected = expectation(description: "temporary corrected translation")
        let settled = expectation(description: "uncorrected stable translation")
        coordinator.onAXTranslation = { value in
            if value.frame.frameID == 10 {
                XCTAssertTrue(value.frame.scrollAlignmentReference)
                initial.fulfill()
            }
            if value.frame.frameID == 11 {
                if value.frame.appliesScrollCoordinateCorrection {
                    XCTAssertFalse(value.frame.scrollAlignmentReference)
                    corrected.fulfill()
                } else {
                    XCTAssertTrue(value.frame.scrollAlignmentReference)
                    settled.fulfill()
                }
            }
        }
        capture.emit(try image(shift: 0), frameID: 10)
        await fulfillment(of: [initial], timeout: 2)
        try await Task.sleep(for: .milliseconds(120))
        // Make the regular capture eligible for the timestamp check alone.
        capture.emit(try image(shift: 13), frameID: 11, receivedAt: DispatchTime.now().uptimeNanoseconds + 350_000_000)
        await fulfillment(of: [corrected, settled], timeout: 2, enforceOrder: true)
        let correctionRequests = await ax.scrollCorrectionRequests
        XCTAssertEqual(correctionRequests.count, 1)
        let request = try XCTUnwrap(correctionRequests.first)
        XCTAssertEqual(request.readsScrollAnchorPositions, method == .ax)
        let expected = method == .ax ? 5 : 13 * request.selectionRegion.height / 480
        XCTAssertEqual(try XCTUnwrap(request.scrollCoordinateDisplacement), expected, accuracy: 0.01)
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

    func testAXSettlesUsingNewestStreamFrameWithoutDuplicateCollection() async throws {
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
        try await Task.sleep(for: .milliseconds(200))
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
        await coordinator.setCapturePolicy(CapturePolicy(targetFPS: 30, axRefreshIntervalMilliseconds: 100))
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

    func testNewestPendingFrameRunsAfterInFlightAXFinishes() async throws {
        let gate = TestGate(), ax = TestAXProvider(gate:gate)
        let capture = TestCaptureProvider(), output = TestOutputSink()
        let coordinator = SessionCoordinator(broker:TestTranslationProvider(translations:[:]),capture:capture,
            targetResolver:TestTargetResolver(),ocr:TestOCRProvider(batch:makeBatch(lines:[])),ax:ax,outputSink:output,createsOutputWindow:false)
        coordinatorsUnderTest.append(coordinator)
        let (screen, selection) = try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(
            CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
        await coordinator.setCapturePolicy(CapturePolicy(targetFPS: 30, axRefreshIntervalMilliseconds: 100))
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
        await gate.release()
        await fulfillment(of:[first],timeout:2)
        try await Task.sleep(for:.milliseconds(120))
        capture.emit(newestImage,frameID:12)
        await fulfillment(of:[latest],timeout:2)
        XCTAssertEqual(output.frames.last?.frameID,12)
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
            let coordinator=SessionCoordinator(broker:TestTranslationProvider(translations:[:]),capture:capture,
                targetResolver:TestTargetResolver(),ocr:TestOCRProvider(batch:makeBatch(lines:[makeLine(sourceText:"設定")]),gate:gate),
                ax:TestAXProvider(snapshot:try translatedAXFixture(),images:true),outputSink:output,createsOutputWindow:false)
            coordinatorsUnderTest.append(coordinator)
            let (screen,selection)=try makeScreenAndSelection()
            await coordinator.setTextExtractionMode(.ax)
            try await coordinator.start(screen:screen,selection:selection,mirrorUpdateStyle:.atomic,captureTarget:.application(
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
    func testEachImagePublishesBeforeSlowImageAndRetainsAX() async throws {
        for style in [MirrorUpdateStyle.atomic,.progressive] {
            let gate=TestGate(),capture=TestCaptureProvider(),output=TestOutputSink()
            let coordinator=SessionCoordinator(broker:TestTranslationProvider(translations:["設定":"설정"]),capture:capture,
                targetResolver:TestTargetResolver(),ocr:TestOCRProvider(batch:makeBatch(lines:[makeLine(sourceText:"設定")]),gate:gate,gatedWidth:160),
                ax:TestAXProvider(snapshot:try renderableAXFixture(),images:true,imageCount:2),outputSink:output,createsOutputWindow:false)
            coordinatorsUnderTest.append(coordinator)
            let (screen,selection)=try makeScreenAndSelection()
            await coordinator.setTextExtractionMode(.ax)
            try await coordinator.start(screen:screen,selection:selection,mirrorUpdateStyle:style,captureTarget:.application(
                CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
            coordinator.setRefreshMode(.automatic);coordinator.setPaused(false)
            let first=expectation(description:"fast image and AX visible"),last=expectation(description:"both images complete")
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
            await fulfillment(of:[first],timeout:2)
            await gate.release()
            await fulfillment(of:[last],timeout:2)
            XCTAssertEqual(output.frames.last?.imageOCRLayers.count,2)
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
                XCTAssertTrue(output.frames.contains { $0.axArtwork == nil })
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

    func testImageBeforeAXRemainsVisibleWhenAXCompletes() async throws {
        let gate=TestGate(),capture=TestCaptureProvider(),output=TestOutputSink()
        let coordinator=SessionCoordinator(broker:TestTranslationProvider(translations:[:],gate:gate),capture:capture,
            targetResolver:TestTargetResolver(),ocr:TestOCRProvider(batch:makeBatch(lines:[])),
            ax:TestAXProvider(snapshot:try renderableAXFixture(),images:true),outputSink:output,createsOutputWindow:false)
        coordinatorsUnderTest.append(coordinator)
        let (screen,selection)=try makeScreenAndSelection()
        await coordinator.setTextExtractionMode(.ax)
        try await coordinator.start(screen:screen,selection:selection,captureTarget:.application(
            CaptureApplication(processID:123,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:42,anchorWindowFrame:screen.frame)))
        coordinator.setRefreshMode(.automatic);coordinator.setPaused(false)
        let image=expectation(description:"image visible before AX"),finished=expectation(description:"AX finished")
        var seen=false
        output.onDisplay = { frame in
            if !seen,!frame.imageOCRLayers.isEmpty { seen=true;XCTAssertTrue(frame.axArtwork?.items.isEmpty == true);image.fulfill() }
        }
        coordinator.onAXTranslation = { _ in finished.fulfill() }
        capture.emit(makeImage(width:320,height:200,gray:40),frameID:62)
        await gate.waitUntilStarted()
        await fulfillment(of:[image],timeout:2)
        await gate.release()
        await fulfillment(of:[finished],timeout:2)
        XCTAssertEqual(output.frames.last?.imageOCRLayers.count,1)
        XCTAssertFalse(output.frames.last?.axArtwork?.items.isEmpty ?? true)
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

        try? await Task.sleep(for: .milliseconds(120))
        // An unchanged follow-up lets the coordinator re-check the pending
        // frame after the realtime interval has elapsed.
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

    func testPrewarmedWindowsAreHiddenAndReusedAcrossSessionReplacement() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let coordinator = makeWindowCoordinator(capture: capture)
        coordinator.prewarmOutputWindows()
        let window = try XCTUnwrap(coordinator.reusableMirror)
        let count = NSApp.windows.count
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.sessionPresentationActive)
        XCTAssertFalse(coordinator.isSessionActive)
        XCTAssertEqual(capture.startCount, 0)
        coordinator.prewarmOutputWindows()
        XCTAssertEqual(NSApp.windows.count, count)
        try await coordinator.start(screen: screen, selection: selection)
        XCTAssertTrue(coordinator.reusableMirror === window)
        await coordinator.stop()
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.sessionPresentationActive)
        try await coordinator.start(screen: screen, selection: selection.offsetBy(dx: 25, dy: 25))
        XCTAssertTrue(coordinator.reusableMirror === window)
        try await coordinator.start(screen: screen, selection: selection)
        XCTAssertTrue(coordinator.reusableMirror === window)
        XCTAssertEqual(coordinator.sessionState, .running)
        XCTAssertEqual(capture.startCount, 3)
        let windowCount = NSApp.windows.count
        for index in 0..<10 {
            await coordinator.stop()
            try await coordinator.start(screen: screen,
                selection: selection.offsetBy(dx: CGFloat(index), dy: 0),
                initialDisplayMode: index.isMultiple(of: 2) ? .mirror : .overlay)
            XCTAssertTrue(coordinator.reusableMirror === window)
        }
        XCTAssertEqual(NSApp.windows.count, windowCount)
    }

    func testWindowIsPresentedBeforeCaptureCompletesAndCloseCancelsStart() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let gate = TestGate()
        capture.startGate = gate
        let coordinator = makeWindowCoordinator(capture: capture)
        let starting = Task { try await coordinator.start(screen: screen, selection: selection) }
        await gate.waitUntilStarted()
        let window = try XCTUnwrap(coordinator.reusableMirror)
        XCTAssertTrue(window.sessionPresentationActive)
        XCTAssertNotNil(coordinator.startupTiming?.windowPresentedAt)
        XCTAssertNil(coordinator.startupTiming?.captureStartedAt)
        XCTAssertEqual(coordinator.sessionState, .starting)
        window.close()
        // The close callback enqueues stop on the main actor.
        for _ in 0..<10 { await Task.yield() }
        await gate.release()
        do { try await starting.value; XCTFail("Closed startup must be cancelled") }
        catch { XCTAssertTrue(error is CancellationError) }
        await coordinator.stop()
        XCTAssertFalse(coordinator.isSessionActive)
        XCTAssertFalse(window.sessionPresentationActive)
        XCTAssertFalse(window.isVisible)
    }

    func testNewestStartWinsWhenCapturePreparationIsInFlight() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let gate = TestGate()
        capture.startGate = gate
        let coordinator = makeWindowCoordinator(capture: capture)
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

    func testFailedStartLeavesErrorSurfaceInactiveAndAllowsRetry() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider(startError: TestSessionError.captureStart)
        let coordinator = makeWindowCoordinator(capture: capture)
        do { try await coordinator.start(screen: screen, selection: selection, initialDisplayMode: .mirror); XCTFail("Expected failure") }
        catch { XCTAssertTrue(error is TestSessionError) }
        XCTAssertEqual(coordinator.sessionState, .idle)
        XCTAssertFalse(coordinator.isSessionActive)
        XCTAssertFalse(try XCTUnwrap(coordinator.reusableMirror).sessionPresentationActive)
        XCTAssertTrue(try XCTUnwrap(coordinator.reusableMirror).sessionSurfaceIsOnActiveSpace)
        let window = coordinator.reusableMirror
        // A failed startup has no active session to recover automatically.
        // Keep its explanation visible beyond the normal transient-error timeout.
        try await Task.sleep(for: .milliseconds(5300))
        func visibleLabels(_ view: NSView) -> [String] {
            guard !view.isHiddenOrHasHiddenAncestor else { return [] }
            return (view as? NSTextField).map { [$0.stringValue] } ?? view.subviews.flatMap(visibleLabels)
        }
        let errorMessage = SessionFailure.make(TestSessionError.captureStart, stage: .capture).message
        XCTAssertTrue(try XCTUnwrap(window?.contentView).subviews.flatMap(visibleLabels).contains(errorMessage))
        capture.startError = nil
        try await coordinator.start(screen: screen, selection: selection)
        XCTAssertTrue(coordinator.reusableMirror === window)
        XCTAssertEqual(coordinator.sessionState, .running)
        await coordinator.stop()
        XCTAssertFalse(try XCTUnwrap(coordinator.reusableMirror).sessionPresentationActive)
    }

    func testReplacementKeepsWindowVisibleWhileOldCaptureStopsAndClearsOutput() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let coordinator = makeWindowCoordinator(capture: capture)
        try await coordinator.start(screen: screen, selection: selection, initialDisplayMode: .mirror)
        let window = try XCTUnwrap(coordinator.reusableMirror)
        window.display(MirrorFrame(image: makeImage(gray: 80), translatedItems: [], frameID: 123))
        func translationViews(_ view: NSView) -> [NativeTranslationMirrorView] {
            (view as? NativeTranslationMirrorView).map { [$0] } ?? view.subviews.flatMap(translationViews)
        }
        let view = try XCTUnwrap(window.contentView.flatMap { translationViews($0).first })
        XCTAssertNotNil(view.frameSnapshot)
        let gate = TestGate()
        capture.stopGate = gate
        let replacement = Task { try await coordinator.start(screen: screen,
            selection: selection.offsetBy(dx: 30, dy: 20), initialDisplayMode: .mirror) }
        await gate.waitUntilStarted()
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.sessionPresentationActive)
        XCTAssertNotNil(coordinator.startupTiming?.windowPresentedAt)
        XCTAssertNil(coordinator.startupTiming?.captureStartedAt)
        XCTAssertNil(view.frameSnapshot)
        await gate.release()
        try await replacement.value
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.sessionPresentationActive)
        XCTAssertNil(view.frameSnapshot)
    }

    func testTargetResolutionFailureCleansUpAndRetryReusesTheWindow() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let resolver = TestTargetResolver()
        resolver.error = TestSessionError.captureStart
        let coordinator = makeWindowCoordinator(capture: capture, resolver: resolver)
        do {
            try await coordinator.start(screen: screen, selection: selection)
            XCTFail("Expected target resolution failure")
        } catch {
            XCTAssertTrue(error is TestSessionError)
        }
        let window = try XCTUnwrap(coordinator.reusableMirror)
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertFalse(coordinator.isSessionActive)
        XCTAssertFalse(window.sessionPresentationActive)
        resolver.error = nil
        try await coordinator.start(screen: screen, selection: selection)
        XCTAssertTrue(coordinator.reusableMirror === window)
        XCTAssertEqual(capture.startCount, 1)
    }

    func testStopWhileResolvingTargetNeverStartsCapture() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let resolver = TestTargetResolver()
        let gate = TestGate()
        resolver.gate = gate
        let coordinator = makeWindowCoordinator(capture: capture, resolver: resolver)
        let starting = Task { try await coordinator.start(screen: screen, selection: selection) }
        await gate.waitUntilStarted()
        XCTAssertTrue(try XCTUnwrap(coordinator.reusableMirror).sessionPresentationActive)
        XCTAssertEqual(capture.startCount, 0)
        let stopping = Task { await coordinator.stop() }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(try XCTUnwrap(coordinator.reusableMirror).sessionPresentationActive)
        await gate.release()
        do {
            try await starting.value
            XCTFail("Stopped target resolution must be cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        await stopping.value
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertEqual(coordinator.sessionState, .idle)
    }

    private func waitFor(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testSelectionSuspendsImmediatelyKeepsResultsAndResumesWithoutDuplicateStop() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let previousMode = TranslationDisplayMode.load()
        defer { previousMode.save() }
        for mode in [TranslationDisplayMode.mirror, .overlay] {
            let capture = TestCaptureProvider()
            let coordinator = makeWindowCoordinator(capture: capture)
            try await coordinator.start(screen: screen, selection: selection, initialDisplayMode: mode)
            let window = try XCTUnwrap(coordinator.reusableMirror)
            window.display(MirrorFrame(image: makeImage(gray: 80), translatedItems: [], frameID: 123))
            let frame = window.frame
            func views(_ root: NSView) -> [NativeTranslationMirrorView] {
                (root as? NativeTranslationMirrorView).map { [$0] } ?? root.subviews.flatMap(views)
            }
            let view = try XCTUnwrap(window.contentView.flatMap { views($0).first })
            let snapshot = view.frameSnapshot
            let gate = TestGate()
            capture.stopGate = gate
            let token = try XCTUnwrap(coordinator.suspendForSelection())
            XCTAssertNil(coordinator.suspendForSelection())
            XCTAssertTrue(coordinator.isSessionSuspendedForSelection)
            // A mouse-up queued by an older border/overlay drag must not
            // move the frozen session after the picker has taken over.
            let frozenSelection = coordinator.diagnosticSnapshot().state["selection"]
            window.onOverlaySelectionDrag?(selection.offsetBy(dx: 80, dy: 40), screen, .move(delta: CGPoint(x: 80, y: 40)), true)
            XCTAssertEqual(coordinator.diagnosticSnapshot().state["selection"], frozenSelection)
            XCTAssertEqual(window.frame, frame)
            XCTAssertEqual(view.frameSnapshot?.frameID, snapshot?.frameID)
            await gate.waitUntilStarted()
            coordinator.resumeAfterSelection(token: token)
            XCTAssertFalse(coordinator.isSessionSuspendedForSelection)
            XCTAssertEqual(capture.startCount, 1)
            await gate.release()
            try await waitFor { capture.startCount == 2 }
            XCTAssertEqual(capture.stopCount, 1)
            XCTAssertEqual(capture.startedSelection, selection)
            XCTAssertTrue(coordinator.reusableMirror === window)
            XCTAssertEqual(view.frameSnapshot?.frameID, snapshot?.frameID)
            await coordinator.stop()
        }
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

    func testReplacementPresentsAndDiscoversTargetWhileOldCaptureIsStopping() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider(), resolver = TestTargetResolver()
        let coordinator = makeWindowCoordinator(capture: capture, resolver: resolver)
        try await coordinator.start(screen: screen, selection: selection)
        let gate = TestGate()
        capture.stopGate = gate
        let token = try XCTUnwrap(coordinator.suspendForSelection())
        await gate.waitUntilStarted()
        let replacement = Task { try await coordinator.start(screen: screen,
            selection: selection.offsetBy(dx: 30, dy: 20), selectionToken: token) }
        try await waitFor { resolver.calls == 2 }
        XCTAssertNotNil(coordinator.startupTiming?.windowPresentedAt)
        XCTAssertNil(coordinator.startupTiming?.captureStartedAt)
        XCTAssertEqual(capture.startCount, 1)
        XCTAssertTrue(try XCTUnwrap(coordinator.reusableMirror).sessionPresentationActive)
        await gate.release()
        try await replacement.value
        XCTAssertEqual(capture.stopCount, 1)
        XCTAssertEqual(capture.startCount, 2)
        XCTAssertLessThan(try XCTUnwrap(coordinator.startupTiming?.windowPresentedAt),
                          try XCTUnwrap(coordinator.startupTiming?.previousStoppedAt))
    }

    func testSelectionDuringPendingCaptureCanCancelAndRestoreStartup() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider(), gate = TestGate()
        capture.startGate = gate
        let coordinator = makeWindowCoordinator(capture: capture)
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
        let coordinator = makeWindowCoordinator(capture: capture, resolver: resolver)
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
        let coordinator = makeWindowCoordinator(capture: capture, resolver: resolver)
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
        let coordinator = makeWindowCoordinator(capture: capture)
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
        let coordinator = makeWindowCoordinator(capture: capture)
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

    func testSelectionControllerCallsSuspensionOnlyWhenAccepted() throws {
        _ = try makeScreenAndSelection()
        let selector = ScreenSelectionController(targetResolver: TestTargetResolver())
        defer { selector.cancel() }
        var begins = 0, completions = 0
        func select() -> Bool {
            selector.select(displayMode: .mirror, dockingShortcuts: [:], displayModeShortcut: nil,
                presentationState: .automatic, regionBorderOpacity: 1,
                willBegin: { begins += 1 }) { _ in completions += 1 }
        }
        XCTAssertTrue(select())
        XCTAssertFalse(select())
        XCTAssertEqual(begins, 1)
        selector.cancel()
        selector.cancel()
        XCTAssertEqual(completions, 1)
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
        let coordinator = makeWindowCoordinator(capture: capture)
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

    func testTerminatedTargetOnCancellationRemainsScopedWithoutRestartingCapture() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let coordinator = makeWindowCoordinator(capture: capture)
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

    func testSelectionWithNoSessionLeavesIdleAndStartsNoCapture() async throws {
        let capture = TestCaptureProvider()
        let coordinator = makeWindowCoordinator(capture: capture)
        coordinator.prewarmOutputWindows()
        XCTAssertNil(coordinator.suspendForSelection())
        coordinator.resumeAfterSelection(token: nil)
        XCTAssertEqual(coordinator.sessionState, .idle)
        XCTAssertEqual(capture.startCount, 0)
        XCTAssertEqual(capture.stopCount, 0)
        XCTAssertFalse(try XCTUnwrap(coordinator.reusableMirror).sessionPresentationActive)
    }

    func testResetReloadsAllLiveOpacitiesWithoutResavingStaleValues() async throws {
        let defaults = UserDefaults.standard
        let saved = AppSettings.defaultsKeys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(AppSettings.defaultsKeys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        let (screen, selection) = try makeScreenAndSelection()
        for mode in [TranslationDisplayMode.mirror, .overlay] {
            let coordinator = makeWindowCoordinator(capture: TestCaptureProvider())
            coordinator.setDisplayMode(mode)
            try await coordinator.start(screen: screen, selection: selection)
            coordinator.setMirrorBackgroundOpacity(0.36)
            XCTAssertEqual(MirrorBackgroundOpacity.load(), 0.36)
            coordinator.setOverlayOpacity(0.42)
            coordinator.setRegionBorderOpacity(0.73)
            coordinator.setInactiveRegionBorderOpacity(0.16)
            coordinator.setOverlayControlBarOpacity(0.27)
            coordinator.setActiveOverlayControlBarOpacity(0.69)
            defaults.set(0.94, forKey: "overlayActiveOpacity")
            AppSettings.reset()
            coordinator.reloadDisplaySettings()
            coordinator.setDisplayMode(TranslationDisplayMode.load())
            let window = try XCTUnwrap(coordinator.reusableMirror)
            let expected = OverlayPresentationSettings.load()
            XCTAssertEqual(window.currentOverlayPresentationSettings, expected)
            XCTAssertEqual(expected.contentOpacity, 0.85)
            XCTAssertEqual(expected.regionBorderOpacity, 0.96)
            XCTAssertEqual(expected.inactiveRegionBorderOpacity, 0.30)
            XCTAssertEqual(expected.inactiveControlBarOpacity, 0.20)
            XCTAssertEqual(expected.activeControlBarOpacity, 0.75)
            XCTAssertEqual(window.currentBackgroundOpacity, 0.96)
            coordinator.setOverlayIgnoresMouseEvents(false)
            XCTAssertEqual(MirrorBackgroundOpacity.load(), 0.96)
            XCTAssertEqual(OverlayOpacity.load(), 0.85)
            XCTAssertNil(defaults.object(forKey: "overlayActiveOpacity"))
            await coordinator.stop()
            try await coordinator.start(screen: screen, selection: selection)
            XCTAssertEqual(window.currentOverlayPresentationSettings.contentOpacity, 0.85)
            XCTAssertEqual(window.currentBackgroundOpacity, 0.96)
            await coordinator.stop()
        }
    }

    func testAccessibilityRevocationSuspendsAndRestoresSameCaptureTarget() async throws {
        let (screen, selection) = try makeScreenAndSelection()
        let capture = TestCaptureProvider()
        let coordinator = makeWindowCoordinator(capture: capture)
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
        let coordinator = makeWindowCoordinator(capture: capture)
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

    private func makeWindowCoordinator(
        capture: TestCaptureProvider, resolver: TestTargetResolver = TestTargetResolver()
    ) -> SessionCoordinator {
        let coordinator = SessionCoordinator(broker: TestTranslationProvider(translations: [:]),
            capture: capture, targetResolver: resolver,
            ocr: TestOCRProvider(batch: makeBatch(lines: [])))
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
