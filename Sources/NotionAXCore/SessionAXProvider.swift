import AppKit
import ApplicationServices

public enum TextExtractionMode: Sendable { case ocr, ax }
public struct AXExtractionRequest: Sendable {
    public let diagnosticRequestID = UUID()
    /// Acknowledged native snapshot to reuse. Nil always requests a full collection.
    public var partialReference: UUID?
    public var collectRefreshTrace = false
    public var trackGeometryObservations = false
    public var changedRegions: [CGRect] = []
    /// Screen top-left points. Independent of preview and fresh-coordinate correction.
    public var scrollReuse: AXScrollReuse?

    public var trackScrollCoordinates = false
    public var scrollCoordinateReference: UUID?
    public var scrollCoordinateReferenceIsStable = true
    public var scrollCoordinateDisplacement: CGFloat?
    public let prefetch: Bool
    public let retainScrollAnchors: Bool
    public let readsScrollAnchorPositions: Bool
    public let visibleFirst: Bool
    public let pruneOffscreenBranches: Bool
    public let collectParentTextDiagnostics: Bool
    public let processID: pid_t
    public let windowID: CGWindowID
    public let windowFrame: CGRect
    public let selectionRegion: CGRect
    public init(processID: pid_t, windowID: CGWindowID, windowFrame: CGRect, selectionRegion: CGRect, collectParentTextDiagnostics: Bool = false, visibleFirst: Bool = false, pruneOffscreenBranches: Bool = false, prefetch: Bool = false, retainScrollAnchors: Bool = false, readsScrollAnchorPositions: Bool = true) {
        self.prefetch = prefetch
        self.retainScrollAnchors = retainScrollAnchors
        self.readsScrollAnchorPositions = readsScrollAnchorPositions
        self.visibleFirst = visibleFirst
        self.pruneOffscreenBranches = pruneOffscreenBranches
        self.collectParentTextDiagnostics = collectParentTextDiagnostics
        self.processID = processID; self.windowID = windowID
        self.windowFrame = windowFrame; self.selectionRegion = selectionRegion
    }
}
public struct AXScrollReuse: Sendable {
    public let deltaY: CGFloat
    /// Image-validated moving region in screen points; not an AX clipping viewport.
    /// Vertical reuse constrains full source/destination height, not horizontal width.
    public let body: CGRect
    public init(deltaY: CGFloat, body: CGRect) { self.deltaY = deltaY; self.body = body }
    package var isValid: Bool {
        [deltaY,body.minX,body.minY,body.width,body.height].allSatisfy(\.isFinite) &&
            body.width > 0 && body.height > 0 && abs(deltaY) > 0 && abs(deltaY) < body.height
    }
}

public enum AXExtractionError: String, Error, Sendable {
    case permissionDenied, targetTerminated, windowMappingFailed, windowChanged, activationFailed, invalidRequest
}
// JSON is the versioned report wire format. Only value data crosses the queue;
// handles and Chromium text markers remain private to a single traversal.
public struct AXExtractionSnapshot: Sendable {
    public var imageRegions: [AXImageRegion] {
        struct Metadata: Decodable { let imageRegions: [AXImageRegion]? }
        return (try? JSONDecoder().decode(Metadata.self, from: metadata).imageRegions) ?? []
    }
    public let imageViewerActive: Bool
    public let observations: [AXNode]
    public let paragraphUnits: [AXParagraph]
    public let prefetchCandidateCount: Int
    public let status: AXCollectionStatus
    public let nodes: Data
    public let selected: Data
    public let paragraphs: Data
    public let metadata: Data
    package init(nodes: Data, selected: Data, paragraphs: Data, metadata: Data) throws {
        struct Units: Decodable { let units: [AXParagraph] }
        self.nodes = nodes; self.selected = selected; self.paragraphs = paragraphs; self.metadata = metadata
        let decoder = JSONDecoder()
        observations = try decoder.decode([AXNode].self,from:nodes)
        paragraphUnits = try decoder.decode(Units.self,from:paragraphs).units
        let fields = try JSONSerialization.jsonObject(with:metadata) as? [String:Any]
        imageViewerActive = fields?["imageViewerActive"] as? Bool ?? false
        prefetchCandidateCount = fields?["prefetchCandidateCount"] as? Int ?? 0
        status = AXCollectionStatus(rawValue:fields?["status"] as? String ?? "failed") ?? .failed
    }
    private init(copying source: Self, metadata fields: [String: Any]) throws {
        nodes = source.nodes
        selected = source.selected
        paragraphs = source.paragraphs
        observations = source.observations
        paragraphUnits = source.paragraphUnits
        metadata = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .prettyPrinted])
        imageViewerActive = fields["imageViewerActive"] as? Bool ?? false
        prefetchCandidateCount = fields["prefetchCandidateCount"] as? Int ?? 0
        status = AXCollectionStatus(rawValue: fields["status"] as? String ?? "failed") ?? .failed
    }

    package func replacingMetadata(_ fields: [String: Any]) throws -> Self {
        try Self(copying: self, metadata: fields)
    }

    init(nodes: [[String: Any]], selected: [[String: Any]], paragraphs: [[String: Any]], metadata: [String: Any]) throws {
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .prettyPrinted]
        self.nodes = try JSONSerialization.data(withJSONObject: nodes, options: options)
        self.selected = try JSONSerialization.data(withJSONObject: selected, options: options)
        self.paragraphs = try JSONSerialization.data(withJSONObject: ["schemaVersion":1,"units":paragraphs,"unresolved":[]], options: options)
        self.metadata = try JSONSerialization.data(withJSONObject: metadata, options: options)
        self.observations = try JSONDecoder().decode([AXNode].self, from:self.nodes)
        self.paragraphUnits = try JSONDecoder().decode([AXParagraph].self, from:JSONSerialization.data(withJSONObject:paragraphs))
        self.imageViewerActive = metadata["imageViewerActive"] as? Bool ?? false
        self.prefetchCandidateCount = metadata["prefetchCandidateCount"] as? Int ?? 0
        self.status = AXCollectionStatus(rawValue:metadata["status"] as? String ?? "failed") ?? .failed
    }
}
public struct AXScrollGeometry: Sendable {
    public let viewport: CGRect
    public let exclusions: [CGRect]
}

public struct AXScrollMotion: Sendable {
    public let displacement: CGFloat?
    public let previous: AXScrollGeometry
    public let current: AXScrollGeometry
    public let cpuNanoseconds: UInt64
}

struct AXScrollAnchors {
    let elements: [(AXUIElement, CGPoint)]
    let viewport: (AXUIElement, CGRect)
    let exclusions: [(AXUIElement, CGRect)]
    let branches: [(AXUIElement, [AXUIElement])]
}

public protocol SessionAXProvider: Sendable {
    func collect(_ request: AXExtractionRequest) async throws -> AXExtractionSnapshot
    func commitCollection(requestID: UUID) async
    func performanceProgress() -> [String:String]
    func diagnosticSnapshot() async -> AXCollectionDiagnostics?
    func diagnosticSnapshot(for requestID:UUID) async -> AXCollectionDiagnostics?
    func endSession() async
    func suspendCollection() async
    func nextPrefetchSource(requestID: UUID) async throws -> String?
    func scrollMotion(from sourceID: UUID, to request: AXExtractionRequest) async -> AXScrollMotion?
}
public extension SessionAXProvider {
    func commitCollection(requestID: UUID) async {}
    func suspendCollection() async { await endSession() }
    func performanceProgress() -> [String:String] { [:] }
    func diagnosticSnapshot() async -> AXCollectionDiagnostics? { nil }
    func diagnosticSnapshot(for requestID:UUID) async -> AXCollectionDiagnostics? {
        guard let result=await diagnosticSnapshot(), result.fields["requestID"] == nil || result.fields["requestID"] == requestID.uuidString else { return nil }
        return result
    }
    func nextPrefetchSource(requestID: UUID) async throws -> String? { nil }
    func scrollMotion(from sourceID: UUID, to request: AXExtractionRequest) async -> AXScrollMotion? { nil }
}
package final class AXCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func check() throws { lock.lock(); let value = cancelled; lock.unlock(); if value { throw CancellationError() } }
    var isCancelled: Bool { (try? check()) == nil }
}
package enum AXWindowMatch {
    package static func near(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX-b.minX)<2 && abs(a.minY-b.minY)<2 && abs(a.width-b.width)<2 && abs(a.height-b.height)<2
    }

    package static func visibleWindows(processID: pid_t, matching frame: CGRect) -> [(id: CGWindowID, frame: CGRect, title: String?)] {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == processID,
                  (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let id = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  near(rect, frame) else { return nil }
            return (id, rect, row[kCGWindowName as String] as? String)
        }
    }

    package static func uniqueTitleIndex(
        target: String?, otherVisibleTitles: [String?], accessibilityTitles: [String?]
    ) -> Int? {
        guard let target, !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              otherVisibleTitles.allSatisfy({ title in
                  guard let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
                  return title != target
              }),
              accessibilityTitles.allSatisfy({ title in
                  guard let title else { return false }
                  return !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else { return nil }

        let matches = accessibilityTitles.indices.filter { accessibilityTitles[$0] == target }
        return matches.count == 1 ? matches.first : nil
    }
}
public final class NativeSessionAXProvider: SessionAXProvider, @unchecked Sendable {
    // Both the handles and the positions captured with them belong to this serial queue.
    private var partialBaseline: (id:UUID, request:AXExtractionRequest, store:AXPartialReadStore)?
    private var partialCandidate: (id:UUID, request:AXExtractionRequest, store:AXPartialReadStore)?
    public func commitCollection(requestID: UUID) async {
        await withCheckedContinuation { continuation in queue.async {
            if self.partialCandidate?.id == requestID {
                self.partialBaseline=self.partialCandidate
                self.partialCandidate=nil
            }
            continuation.resume()
        } }
    }
    private var coordinateReference: (UUID, AXExtractionRequest, [AXScrollCoordinateProbe.Coordinate])?
    private var scrollAnchors: (request: AXExtractionRequest, geometry: AXScrollAnchors)?

    public func scrollMotion(from sourceID: UUID, to request: AXExtractionRequest) async -> AXScrollMotion? {
        let cancellation = AXCancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    guard !cancellation.isCancelled, let anchors = self.scrollAnchors,
                          anchors.request.diagnosticRequestID == sourceID,
                          anchors.request.processID == request.processID,
                          anchors.request.windowID == request.windowID,
                          anchors.request.windowFrame == request.windowFrame,
                          anchors.request.selectionRegion == request.selectionRegion,
                          anchors.geometry.elements.count >= 2 else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    let geometry = anchors.geometry
                    for (parent, previous) in geometry.branches {
                        guard !cancellation.isCancelled,
                              let current = get(parent, "AXChildren") as? [AXUIElement],
                              current.count == previous.count,
                              zip(current, previous).allSatisfy({ CFEqual($0.0, $0.1) }) else {
                            continuation.resume(returning: nil)
                            return
                        }
                    }
                    guard let viewport = frame(geometry.viewport.0), viewport == geometry.viewport.1 else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let exclusions = geometry.exclusions.compactMap { element, _ in frame(element) }
                    guard exclusions == geometry.exclusions.map({ $0.1 }) else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let movements = !request.readsScrollAnchorPositions ? [] : geometry.elements.compactMap { element, before -> CGFloat? in
                        guard !cancellation.isCancelled, let after = position(element),
                              abs(after.x - before.x) <= 1 else { return nil }
                        return after.y - before.y
                    }
                    guard !cancellation.isCancelled else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let region = AXScrollGeometry(viewport: viewport, exclusions: exclusions)
                    continuation.resume(returning: AXScrollMotion(displacement: Self.agreedScrollDisplacement(movements), previous: region, current: region,
                        cpuNanoseconds: clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart))
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    static func agreedScrollDisplacement(_ movements: [CGFloat]) -> CGFloat? {
        guard let first = movements.first(where: { candidate in
            candidate.isFinite && abs(candidate) >= 3 &&
                movements.filter { abs($0 - candidate) <= 1 }.count >= 2
        }) else { return nil }
        return first
    }

    private var prefetchID: UUID?
    private var candidates: ArraySlice<AXUIElement> = []
    public func nextPrefetchSource(requestID: UUID) async throws -> String? {
        let cancellation = AXCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        try cancellation.check()
                        guard self.prefetchID == requestID, let candidate = self.candidates.popFirst() else {
                            continuation.resume(returning: nil)
                            return
                        }
                        self.setPrefetchReading(true)
                        defer { self.setPrefetchReading(false) }
                        continuation.resume(returning: try AXPrefetch.source(candidate, cancellation: cancellation) ?? "")
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    private var activationFacts: [String:String] = [:]
    private var lastDiagnostic: AXCollectionDiagnostics?
    private var recentDiagnostics: [(UUID,AXCollectionDiagnostics)] = []
    public func diagnosticSnapshot(for requestID:UUID) async -> AXCollectionDiagnostics? {
        await withCheckedContinuation { continuation in queue.async {
            continuation.resume(returning:self.recentDiagnostics.last(where:{$0.0==requestID})?.1)
        } }
    }
    public func diagnosticSnapshot() async -> AXCollectionDiagnostics? {
        await withCheckedContinuation { continuation in queue.async { continuation.resume(returning:self.lastDiagnostic) } }
    }
    private let progress = AXCollectionProgress()
    public func performanceProgress() -> [String:String] { progress.snapshot() }
    private let queue = DispatchQueue(label: "rearview.ax-extraction", qos: .userInitiated)
    // Accessed exclusively on queue. Ending a session leaves target AX activation enabled.
    private var activation: (pid_t, AXUIElement)?
    private var boundWindow: (id: CGWindowID, element: AXUIElement)?
    private var activatedAt: TimeInterval = 0
    private var readinessFinished = false
    private let cancellationLock = NSLock()
    private var activeCancellation: AXCancellation?
    private var prefetchReading = false
    private func setPrefetchReading(_ value: Bool) {
        cancellationLock.lock(); prefetchReading = value; cancellationLock.unlock()
    }
    private func prefetchReadInFlight() -> Bool {
        cancellationLock.lock(); defer { cancellationLock.unlock() }
        return prefetchReading
    }
    private func setActiveCancellation(_ value: AXCancellation?) {
        cancellationLock.lock(); activeCancellation = value; cancellationLock.unlock()
    }
    private func cancelActiveCollection() {
        cancellationLock.lock(); activeCancellation?.cancel(); cancellationLock.unlock()
    }
    public init() {}
    private func clearCollectionState() {
        partialBaseline=nil; partialCandidate=nil
        candidates = []; prefetchID = nil
        scrollAnchors = nil
        coordinateReference = nil
    }
    private func clearSessionActivation() {
        clearCollectionState()
        activation = nil
        boundWindow = nil
        readinessFinished = false
        activationFacts=[:]
    }
    public func suspendCollection() async {
        cancelActiveCollection()
        await withCheckedContinuation { continuation in queue.async { self.clearCollectionState(); continuation.resume() } }
    }
    public func endSession() async {
        cancelActiveCollection()
        await withCheckedContinuation { continuation in queue.async { self.clearSessionActivation(); continuation.resume() } }
    }
    public func collect(_ request: AXExtractionRequest) async throws -> AXExtractionSnapshot {
        let queuedAt = DispatchTime.now().uptimeNanoseconds
        progress.update(request:request.diagnosticRequestID,stage:"queue",started:queuedAt)
        let waitStart = prefetchReadInFlight() ? ProcessInfo.processInfo.systemUptime : nil
        let cancellation = AXCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.setActiveCancellation(cancellation)
                    defer { self.setActiveCancellation(nil) }
                    do { continuation.resume(returning: try self.collect(request, cancellation, prefetchWait: waitStart.map { ProcessInfo.processInfo.systemUptime - $0 }, queueWait:Double(DispatchTime.now().uptimeNanoseconds-queuedAt)/1e9)) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { cancellation.cancel() }
    }
    private func collect(_ request: AXExtractionRequest, _ cancellation: AXCancellation, prefetchWait: TimeInterval?, queueWait:Double) throws -> AXExtractionSnapshot {
        partialCandidate=nil
        candidates = []; prefetchID = nil
        scrollAnchors = nil
        let previousCoordinates = coordinateReference.flatMap { id, previous, coordinates in
            request.scrollCoordinateReference == id && previous.processID == request.processID &&
                previous.windowID == request.windowID && previous.selectionRegion == request.selectionRegion
                ? coordinates : nil
        }
        coordinateReference = nil
        let started=Date()
        let queries=AXQueryDiagnostics()
        queries.onStage = { [progress] stage,started in progress.update(request:request.diagnosticRequestID,stage:stage,started:started) }
        queries.enter("request")
        var diagnostic=AXCollectionDiagnostics(fields:["requestID":request.diagnosticRequestID.uuidString,"stage":"request","processID":String(request.processID),"windowID":String(request.windowID)])
        diagnostic.fields["queueWaitSeconds"] = String(queueWait)
        Thread.current.threadDictionary["rearview.ax.diagnostics"]=queries
        if request.trackGeometryObservations { Thread.current.threadDictionary[AXCoordinateTracking.key]=AXCoordinateTracking(request:request.diagnosticRequestID) }
        defer {
            queries.enter("finished")
            diagnostic.fields["elapsedSeconds"]=String(Date().timeIntervalSince(started))
            diagnostic.queryResults=queries.counts
            diagnostic.lineFailures=queries.lineFailures.value
            diagnostic.fields.merge(queries.timingFields) { _,new in new }
            self.lastDiagnostic=diagnostic
            self.recentDiagnostics.append((request.diagnosticRequestID,diagnostic))
            if self.recentDiagnostics.count > 16 { self.recentDiagnostics.removeFirst() }
            Thread.current.threadDictionary.removeObject(forKey:"rearview.ax.diagnostics")
            Thread.current.threadDictionary.removeObject(forKey:AXCoordinateTracking.key)
        }
        try cancellation.check()
        guard [request.windowFrame,request.selectionRegion].allSatisfy({
            [$0.minX,$0.minY,$0.width,$0.height].allSatisfy(\.isFinite) && $0.width > 0 && $0.height > 0
        }) else { throw AXExtractionError.invalidRequest }
        diagnostic.fields["accessibilityTrusted"]=String(AXIsProcessTrusted())
        diagnostic.fields["stage"]="permission"
        guard AXIsProcessTrusted() else { throw AXExtractionError.permissionDenied }
        guard let process = NSRunningApplication(processIdentifier: request.processID), !process.isTerminated,
              process.bundleIdentifier == "notion.id" else { throw AXExtractionError.targetTerminated }
        enterAXStage("initialization")
        let initializationStarted = Date()
        var initialized = false
        if activation?.0 != request.processID {
            clearSessionActivation()
            let app = AXUIElementCreateApplication(request.processID)
            _ = timedAXTimeout(app, 0.35)
            diagnostic.fields["stage"]="activation"
            let prior = get(app, "AXManualAccessibility")
            diagnostic.fields["previousManualAccessibility"]=(prior as? Bool).map(String.init) ?? "unavailable"
            activatedAt = ProcessInfo.processInfo.systemUptime
            let setResult=timedAXSet(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            diagnostic.fields["manualAccessibilitySetResult"]=String(setResult.rawValue)
            diagnostic.fields["manualAccessibilityReadback"]=(get(app,"AXManualAccessibility") as? Bool).map(String.init) ?? "unavailable"
            activationFacts=diagnostic.fields.filter { ["previousManualAccessibility","manualAccessibilitySetResult","manualAccessibilityReadback"].contains($0.key) }
            guard setResult == .success else { throw AXExtractionError.activationFailed }
            activation = (request.processID, app)
            initialized = true
        }
        guard let (_, app) = activation else { throw AXExtractionError.activationFailed }
        try cancellation.check()
        let initializationSeconds = Date().timeIntervalSince(initializationStarted)
        diagnostic.fields.merge(activationFacts) { old,_ in old }
        diagnostic.fields["activationReused"]=String(!initialized)
        diagnostic.fields["initializationSeconds"]=String(initializationSeconds)
        var totalMappingSeconds: TimeInterval = 0
        func attempt() throws -> AXExtractionSnapshot {
            try cancellation.check()
            guard let process = NSRunningApplication(processIdentifier:request.processID), !process.isTerminated else { throw AXExtractionError.targetTerminated }
            diagnostic.fields["stage"]="window_mapping"
            diagnostic.fields["windowCount"] = nil
            diagnostic.fields["matchingWindows"] = nil
            diagnostic.fields["matchingVisibleWindows"] = nil
            diagnostic.fields["windowMatchMethod"] = nil
            enterAXStage("window_mapping")
            let mappingStarted = Date()
            if boundWindow?.id != request.windowID { boundWindow = nil }
            let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], request.windowID) as? [[String: Any]] ?? []
            guard info.contains(where: {
                ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == request.windowID &&
                ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == request.processID
            }) else { throw AXExtractionError.targetTerminated }
            let window: AXUIElement
            if let binding = boundWindow {
                diagnostic.fields["windowMatchMethod"] = "reused"
                guard let currentFrame = frame(binding.element),
                      AXWindowMatch.near(currentFrame, request.windowFrame) else {
                    // A transient read failure must not switch the session to a different window.
                    diagnostic.fields["windowMatchMethod"] = "bound_window_unavailable"
                    throw AXExtractionError.windowChanged
                }
                window = binding.element
            } else {
                let windows = get(app, "AXWindows") as? [AXUIElement] ?? []
                diagnostic.fields["windowCount"]=String(windows.count)
                let matches = windows.filter { frame($0).map { AXWindowMatch.near($0, request.windowFrame) } == true }
                diagnostic.fields["matchingWindows"]=String(matches.count)
                if matches.count == 1 {
                    window = matches[0]
                    diagnostic.fields["windowMatchMethod"] = "geometry"
                } else {
                    diagnostic.fields["windowMatchMethod"] = matches.isEmpty ? "no_geometry_match" : "ambiguous_geometry"
                    guard !matches.isEmpty else { throw AXExtractionError.windowMappingFailed }
                    let visible = AXWindowMatch.visibleWindows(processID: request.processID, matching: request.windowFrame)
                    diagnostic.fields["matchingVisibleWindows"] = String(visible.count)
                    guard let target = visible.first(where: { $0.id == request.windowID }),
                          let index = AXWindowMatch.uniqueTitleIndex(
                            target: target.title,
                            otherVisibleTitles: visible.filter { $0.id != request.windowID }.map(\.title),
                            accessibilityTitles: matches.map { get($0, "AXTitle") as? String }
                          ),
                          let selectedFrame = frame(matches[index]),
                          AXWindowMatch.near(target.frame, selectedFrame),
                          AXWindowMatch.near(request.windowFrame, selectedFrame) else {
                        throw AXExtractionError.windowMappingFailed
                    }
                    window = matches[index]
                    diagnostic.fields["windowMatchMethod"] = "title"
                }
                try cancellation.check()
                boundWindow = (request.windowID, window)
            }
            let mappingSeconds = Date().timeIntervalSince(mappingStarted)
            diagnostic.fields["stage"]="collection"
            candidates = []; prefetchID = nil
            let retain: (([AXUIElement]) -> Void)? = request.prefetch ? { elements in
                self.prefetchID = request.diagnosticRequestID
                self.candidates = elements[...]
            } : nil
            scrollAnchors = nil
            let rememberScrollAnchors: ((AXScrollAnchors) -> Void)? = request.retainScrollAnchors ? { geometry in
                self.scrollAnchors = (request, geometry)
            } : nil
            let trackCoordinates: (([AXScrollCoordinateProbe.Coordinate]) -> Void)? = request.trackScrollCoordinates ? { coordinates in
                self.coordinateReference = (request.diagnosticRequestID, request, coordinates)
            } : nil
            let baseline = partialBaseline.flatMap { baseline -> AXPartialReadStore? in
                let old=baseline.request
                return request.partialReference == baseline.id && !request.changedRegions.isEmpty &&
                    request.changedRegions.allSatisfy({ box in
                        [box.minX,box.minY,box.width,box.height].allSatisfy(\.isFinite) && box.width>0 && box.height>0 &&
                            box.intersects(request.selectionRegion)
                    }) &&
                    old.processID == request.processID && old.windowID == request.windowID &&
                    old.windowFrame == request.windowFrame && old.selectionRegion == request.selectionRegion &&
                    old.visibleFirst == request.visibleFirst && old.pruneOffscreenBranches == request.pruneOffscreenBranches &&
                    !request.collectParentTextDiagnostics && !old.collectParentTextDiagnostics &&
                    request.scrollCoordinateDisplacement == nil &&
                    (request.scrollReuse.map { $0.isValid && request.selectionRegion.contains($0.body) } ?? true) ? baseline.store : nil
            }
            var reads=AXPartialReads(previous:baseline, scroll:request.scrollReuse, tracing:request.collectRefreshTrace)
            func runCollection() throws -> AXExtractionSnapshot {
                try AXCollector.collect(request, window: window, cancellation: cancellation, partialReads:reads,
                    prefetch: retain, scrollAnchors: rememberScrollAnchors, previousCoordinates: previousCoordinates,
                    trackCoordinates: trackCoordinates)
            }
            var snapshot:AXExtractionSnapshot
            var collectionStarted = ProcessInfo.processInfo.systemUptime
            func preserveFallback(_ snapshot: AXExtractionSnapshot? = nil, error: NSError? = nil) {
                let evidence = reads.fallbackEvidence(status:snapshot?.status, metadata:snapshot?.metadata,
                    elapsedSeconds:ProcessInfo.processInfo.systemUptime-collectionStarted, error:error)
                // ax-access.json is shared by diagnostic exports and refresh traces.
                // Append so a later readiness attempt cannot erase an earlier failure.
                AXPartialReads.appendFallback(evidence, to:&diagnostic.fields)
            }
            do { snapshot=try runCollection() }
            catch {
                try cancellation.check()
                guard baseline != nil else { throw error }
                preserveFallback(error:error as NSError)
                diagnostic.fields["partialFallback"]="collection_error"
                diagnostic.fields["partialFallbackErrorDomain"]=(error as NSError).domain
                diagnostic.fields["partialFallbackErrorCode"]=String((error as NSError).code)
                reads=AXPartialReads(previous:nil, tracing:request.collectRefreshTrace)
                collectionStarted = ProcessInfo.processInfo.systemUptime
                snapshot=try runCollection()
            }
            if baseline != nil, reads.requiresFullRetry || snapshot.status != .complete {
                preserveFallback(snapshot)
                diagnostic.fields["partialFallback"]="incomplete_or_invalid_reference"
                reads=AXPartialReads(previous:nil, tracing:request.collectRefreshTrace)
                snapshot=try runCollection()
            }
            if snapshot.status == .complete {
                partialCandidate=(request.diagnosticRequestID,request,reads.output)
            } else { partialCandidate=nil; partialBaseline=nil }
            totalMappingSeconds += mappingSeconds
            return snapshot
        }
        var attempts: [[String:Any]] = []
        var totalWait: TimeInterval = 0
        var snapshot: AXExtractionSnapshot
        while true {
            try cancellation.check()
            let attemptStarted = ProcessInfo.processInfo.systemUptime - activatedAt
            queries.lineFailures.beginAttempt()
            let countsBefore = queries.counts
            var result: AXExtractionSnapshot?
            var pendingError: Error?
            var reasons: [String] = []
            do {
                let collected = try attempt()
                result = collected
                let fields = try JSONSerialization.jsonObject(with:collected.metadata) as? [String:Any]
                reasons = fields?["activationReadinessReasons"] as? [String] ?? []
            } catch let error as AXReadinessError {
                pendingError = error
                reasons = ["visibility_search_unavailable"]
            }
            for reason in reasons { diagnostic.fields["readinessReason."+reason] = "1" }
            let elapsed = ProcessInfo.processInfo.systemUptime - activatedAt
            attempts.append(["startedAfterActivationSeconds":attemptStarted,
                "elapsedSeconds":elapsed-attemptStarted,"reasons":reasons,
                "status":result?.status.rawValue ?? "failed",
                "queryResults":queries.counts.reduce(into:[String:Int]()) { values, entry in
                    let count = entry.value - (countsBefore[entry.key] ?? 0)
                    if count > 0 { values[entry.key] = count }
                }])
            diagnostic.fields["activationReadinessAttempts"] = String(data:try JSONSerialization.data(withJSONObject:attempts),encoding:.utf8)
            guard !readinessFinished, !reasons.isEmpty,
                  let delay = AXActivationReadiness.nextDelay(attemptStarted:attemptStarted,elapsed:elapsed) else {
                readinessFinished = true
                diagnostic.fields["activationReadinessExit"] = reasons.isEmpty ? "no_retryable_missing_data" : "final_attempt_exhausted"
                if let pendingError { throw pendingError }
                guard let result else { throw AXExtractionError.activationFailed }
                snapshot = result
                break
            }
            diagnostic.fields["stage"]="activation_readiness_wait"
            enterAXStage("readiness_wait")
            totalWait += try AXActivationReadiness.wait(delay,cancellation:cancellation)
        }
        var metadata = try JSONSerialization.jsonObject(with: snapshot.metadata) as! [String: Any]
        metadata["prefetchCandidateCount"] = candidates.count
        metadata["prefetchAXWaitSeconds"] = prefetchWait
        metadata["initializationSeconds"] = initializationSeconds
        metadata["windowMappingSeconds"] = totalMappingSeconds
        metadata["activationObservationDelaySeconds"] = totalWait
        metadata["activationReadinessAttempts"] = attempts
        metadata["activationReadinessExit"] = diagnostic.fields["activationReadinessExit"]
        enterAXStage("provider_serialization")
        snapshot = try snapshot.replacingMetadata(metadata)
        diagnostic.fields["stage"]="finished"
        diagnostic.fields["status"]=snapshot.status.rawValue
        diagnostic.fields["nodes"]=String(snapshot.observations.count)
        diagnostic.fields["paragraphs"]=String(snapshot.paragraphUnits.count)
        return snapshot
    }
}
