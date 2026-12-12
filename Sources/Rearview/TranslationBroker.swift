import Foundation
import SwiftUI
@preconcurrency import Translation

/// Request policy is immutable even when differently protected paragraphs share a batch.
struct TranslationRequestOptions: Hashable, Sendable {
    let protectsNonSourceText: Bool
    let context: String
    let preservesCodeSyntax: Bool
    let sourceLanguage: TranslationSource

    init(protectsNonSourceText: Bool, context: String, preservesCodeSyntax: Bool = false, sourceLanguage: TranslationSource = .primary) {
        self.protectsNonSourceText = sourceLanguage == .english ? false : protectsNonSourceText
        self.context = context
        self.preservesCodeSyntax = sourceLanguage == .english ? false : preservesCodeSyntax
        self.sourceLanguage = sourceLanguage
    }
}

@MainActor
final class TranslationPrefetch {
    @TaskLocal static var current: TranslationPrefetch?
    var cancelled = false
}

enum TranslationScheduling {
    @TaskLocal static var isFollowUp = false
}

@MainActor
final class TranslationBroker: ObservableObject {
    struct RequestKey: Hashable {
        let source: String
        let direction: TranslationDirection
        let options: TranslationRequestOptions
    }
    weak var diagnosticRecorder: DiagnosticRecorder?
    private struct Pending {
        let diagnosticContext:DiagnosticFrameContext?
        let id: UUID
        let key: RequestKey
        let plan: TranslationPlan
        var prefetch: TranslationPrefetch?
        let characters: Int
        let isFollowUp: Bool
        let enqueuedAt: UInt64
    }
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<String, Error>
    }
    private var runningPrefetchIDs: Set<UUID> = []
    private var prefetchRequests: [RequestKey: TranslationPrefetch] = [:]
    private var queue: [Pending] = []
    private var workAvailable: AsyncStream<Void>.Continuation?
    private var requests: [RequestKey: UUID] = [:]
    private var waiters: [UUID: [Waiter]] = [:]
    private var cache: [RequestKey: String] = [:]
    private var prefetchedKeys: Set<RequestKey> = []
    private let segmentCache = TranslationSegmentCache<RequestKey>(capacity: 2_048)
    private(set) var preparationError: String?
    private var sessionReady = false
    private var sessionGeneration = 0
    private var policyGeneration = 0
    @Published private(set) var englishBroker: TranslationBroker?
    private let isEnglishWorker: Bool
    var sourceLocale: Locale.Language { isEnglishWorker ? Locale.Language(identifier: "en") : direction.sourceLocale }
    @Published private(set) var direction: TranslationDirection
    @Published private(set) var protectsNonSourceText: Bool

    static func canCommitResults(activeGeneration: Int, currentGeneration: Int, isCancelled: Bool) -> Bool {
        !isCancelled && activeGeneration == currentGeneration
    }
    var isReadyForTranslation: Bool { sessionReady }
    init(direction: TranslationDirection = TranslationDirection.load(),
         protectsNonSourceText: Bool = TranslationTextProtection.load(),
         englishWorker: Bool = false) {
        self.direction = direction
        self.protectsNonSourceText = protectsNonSourceText
        self.isEnglishWorker = englishWorker
    }
    func setDirection(_ direction: TranslationDirection) {
        guard self.direction != direction else { return }
        self.direction = direction
        direction.save()
        englishBroker?.setDirection(direction)
        invalidateWorker()
        preparationError = nil
        clearPolicy()
    }
    func setProtectsNonSourceText(_ enabled: Bool) {
        guard protectsNonSourceText != enabled else { return }
        protectsNonSourceText = enabled
        clearPolicy()
    }
    func setIncludesEnglish(_ enabled: Bool) {
        guard !isEnglishWorker else { return }
        if enabled, englishBroker == nil {
            let worker = TranslationBroker(direction: direction, protectsNonSourceText: false, englishWorker: true)
            worker.diagnosticRecorder = diagnosticRecorder
            englishBroker = worker
        } else if !enabled, let worker = englishBroker {
            worker.invalidateWorker()
            worker.clearPolicy()
            englishBroker = nil
        }
    }
    private func invalidateWorker() {
        sessionGeneration += 1
        workAvailable?.finish()
        workAvailable = nil
        sessionReady = false
    }

    private func clearPolicy() {
        policyGeneration += 1
        cache.removeAll(); segmentCache.removeAll(); prefetchedKeys.removeAll()
        failPending(TranslatorError.translationSessionUnavailable)
    }
    func translate(_ source: String) async throws -> String {
        try await translate(source, options: .init(protectsNonSourceText: protectsNonSourceText, context: "ocr"))
    }
    func translate(_ source: String, options: TranslationRequestOptions) async throws -> String {
        if options.sourceLanguage == .english, !isEnglishWorker {
            guard let worker = englishBroker else { throw CancellationError() }
            let generation = worker.sessionGeneration
            let deadline = ContinuousClock.now + .seconds(60)
            while !worker.sessionReady, worker.preparationError == nil,
                  worker.sessionGeneration == generation, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(12))
            }
            try Task.checkCancellation()
            guard englishBroker === worker, worker.sessionGeneration == generation else { throw CancellationError() }
            guard worker.sessionReady else {
                if worker.preparationError == nil { worker.preparationError = "english_preparation_timeout" }
                throw TranslatorError.englishLanguageModelUnavailable
            }
            return try await worker.translate(source, options: .init(protectsNonSourceText: false,
                context: options.context, sourceLanguage: .english))
        }
        guard let context=DiagnosticTaskScope.context,context.recorder?.enabled == true else { return try await performTranslate(source,options:options) }
        let requestID=UUID(),started=Date()
        let performanceStarted = DispatchTime.now().uptimeNanoseconds
        var record=["source":source,"context":options.context,"protectsNonSourceText":String(options.protectsNonSourceText),"preservesCodeSyntax":String(options.preservesCodeSyntax),"direction":direction.rawValue,"sourceLanguage":sourceLocale.languageCode?.identifier ?? "unknown","targetLanguage":direction.targetLocale.languageCode?.identifier ?? "unknown"]
        record["status"]="pending"
        context.recorder?.event("translation.request",frame:context.id,["request":requestID.uuidString])
        context.recorder?.add("request-\(requestID).json",document:.init(record,estimatedBytes:source.utf8.count*4+1024),to:context.id)
        defer {
            context.recorder?.event("translation.request.finished",frame:context.id,["request":requestID.uuidString,"seconds":String(Double(DispatchTime.now().uptimeNanoseconds-performanceStarted)/1e9),"status":record["status"] ?? "unknown"])
            record["seconds"]=String(Date().timeIntervalSince(started))
            context.recorder?.add("request-\(requestID).json",document:.init(record,estimatedBytes:record.values.reduce(0) { $0+$1.utf8.count*4 }+512),to:context.id)
        }
        do {
            let result=try await performTranslate(source,options:options)
            record["output"]=result;record["status"]="completed"
            return result
        } catch { record["status"]=error is CancellationError ? "cancelled":"failed";record["error"]=String(describing:error);throw error }
    }
    private func performTranslate(_ source:String,options:TranslationRequestOptions) async throws -> String {
        try Task.checkCancellation()
        PerformanceProfiler.shared.increment("translation.requested")
        // Preserve AX text exactly; the legacy OCR API keeps its trimming behavior.
        let text = options.context == "ocr" && options.sourceLanguage != .english ? source.trimmingCharacters(in: .whitespacesAndNewlines) : source
        let key = RequestKey(source: text, direction: direction, options: options)
        let diagnostic = DiagnosticTaskScope.context
        func metric(_ name:String) { (diagnostic?.recorder ?? diagnosticRecorder)?.event("translation."+name,frame:diagnostic?.id,["kind":TranslationPrefetch.current != nil ? "prefetch" : TranslationScheduling.isFollowUp ? "followup" : "foreground"]) }
        if let cached = cache[key] {
            metric("cache.hit")
            if TranslationPrefetch.current == nil, prefetchedKeys.remove(key) != nil {
                PerformanceProfiler.shared.increment("translation.prefetchReused")
            }
            PerformanceProfiler.shared.increment("translation.cacheHit")
            PerformanceProfiler.shared.increment("translation.completed")
            return cached
        }
        metric("cache.miss")
        PerformanceProfiler.shared.increment("translation.cacheMiss")
        guard sessionReady else { throw TranslatorError.translationSessionUnavailable }
        let prefetch = TranslationPrefetch.current
        guard prefetch?.cancelled != true else { throw CancellationError() }
        // A changed wrapper (e.g. code around a label) can be assembled while
        // the model is busy. Never join segments from another policy or context.
        func makePlan() -> TranslationPlan {
            LanguageProtector.makeTranslationPlan(for: text, direction: direction,
                protectNonSourceText: options.protectsNonSourceText, preserveCodeSyntax: options.preservesCodeSyntax)
        }
        let prepared = requests[key] == nil ? makePlan() : nil
        if let prepared, let reused = reuse(prepared, key: key) {
            metric(prepared.translatableCharacterCount > 0 ? "segment.cache_hit" : "preserved")
            PerformanceProfiler.shared.increment("translation.completed")
            return reused
        }
        let waiterID = UUID()
        let result: String = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                if prefetchRequests[key]?.cancelled == true, let stale = requests[key],
                   !runningPrefetchIDs.contains(stale) {
                    requests.removeValue(forKey: key)
                    prefetchRequests.removeValue(forKey: key)
                    queue.removeAll { $0.id == stale }
                    waiters.removeValue(forKey: stale)?.forEach { $0.continuation.resume(throwing: CancellationError()) }
                }
                let requestID: UUID
                if let existing = requests[key] {
                    metric("inflight.join")
                    requestID = existing
                    if prefetch == nil, runningPrefetchIDs.contains(existing) {
                        PerformanceProfiler.shared.increment("translation.prefetchJoined")
                    } else if prefetch == nil, prefetchRequests[key] != nil,
                              let index = queue.firstIndex(where: { $0.id == existing }) {
                        // The visible waiter must survive cancellation of the speculative read.
                        queue[index].prefetch = nil
                        prefetchRequests.removeValue(forKey: key)
                    }
                    PerformanceProfiler.shared.increment("translation.inFlightHit")
                } else {
                    requestID = UUID()
                    requests[key] = requestID
                    prefetchRequests[key] = prefetch
                    let plan = prepared ?? makePlan()
                    queue.append(Pending(diagnosticContext:DiagnosticTaskScope.context,id: requestID, key: key,
                        plan: plan, prefetch: prefetch, characters: plan.translatableCharacterCount,
                        isFollowUp: TranslationScheduling.isFollowUp, enqueuedAt: DispatchTime.now().uptimeNanoseconds))
                    if queue.count == 1 { workAvailable?.yield(()) }
                }
                waiters[requestID, default: []].append(Waiter(id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelWaiter(waiterID, key: key) }
        }
        try Task.checkCancellation()
        return result
    }
    private func reuse(_ plan: TranslationPlan, key: RequestKey) -> String? {
        var output = ""
        var hits = 0
        for segment in plan.segments {
            if segment.kind == .preserve {
                output += segment.text
            } else {
                let part = RequestKey(source: segment.text, direction: key.direction, options: key.options)
                guard let text = segmentCache.value(for: part) else { return nil }
                output += text
                hits += 1
            }
        }
        if hits > 0 { PerformanceProfiler.shared.increment("translation.segmentCacheHit", by: hits) }
        return output
    }

    /// Apple can keep processing a submitted batch after the caller leaves.
    /// Keep the next cancellation / follow-up boundary close without cutting
    /// a paragraph or changing its translation context.
    private func nextBatch() -> [Pending] {
        let visible = prefetchRequests.isEmpty ? queue : queue.filter { $0.prefetch == nil }
        guard !visible.isEmpty else { return Array(queue.prefix(1)) }
        let followUps = visible.filter(\.isFollowUp)
        var candidates = followUps.isEmpty ? visible : followUps
        // Give short visible labels one head start before a long paragraph.
        // Age limits bypass even when short requests arrive continuously.
        let characterBudget = 96
        if followUps.isEmpty, let first = candidates.first, first.characters > characterBudget,
           DispatchTime.now().uptimeNanoseconds - first.enqueuedAt < 100_000_000 {
            let small = candidates.filter { $0.characters <= 32 }
            if !small.isEmpty { candidates = small }
        }
        var batch = [Pending]()
        var characters = 0
        for item in candidates.prefix(4) {
            if !batch.isEmpty && characters + item.characters > characterBudget { break }
            characters += item.characters
            batch.append(item)
        }
        return batch
    }

    private func cancelWaiter(_ id: UUID, key: RequestKey) {
        guard let requestID = requests[key], var values = waiters[requestID],
              let index = values.firstIndex(where: { $0.id == id }) else { return }
        values.remove(at: index).continuation.resume(throwing: CancellationError())
        if values.isEmpty {
            waiters.removeValue(forKey: requestID)
            guard !runningPrefetchIDs.contains(requestID) else { return }
            requests.removeValue(forKey: key)
            prefetchRequests.removeValue(forKey: key)
            queue.removeAll { $0.id == requestID }
        } else { waiters[requestID] = values }
    }
    func run(session: TranslationSession) async {
        await runStreaming(prepare: { try await session.prepareTranslation() }, model: { sources, receive in
            nonisolated(unsafe) let requests = sources.enumerated().map {
                TranslationSession.Request(sourceText: $1, clientIdentifier: String($0))
            }
            var received = Set<Int>()
            for try await response in session.translate(batch: requests) {
                guard let id = response.clientIdentifier, let index = Int(id),
                      sources.indices.contains(index), received.insert(index).inserted else {
                    throw TranslatorError.translationSessionUnavailable
                }
                try receive(index, response.targetText)
            }
            guard received.count == sources.count else { throw TranslatorError.translationSessionUnavailable }
        })
    }
    /// Array adapter retained for deterministic cache/cancellation tests.
    func run(prepare: () async throws -> Void, model: ([String]) async throws -> [String]) async {
        await runStreaming(prepare: prepare, model: { sources, receive in
            let output = try await model(sources)
            guard output.count == sources.count else { throw TranslatorError.translationSessionUnavailable }
            for (index, text) in output.enumerated() { try receive(index, text) }
        })
    }
    func runStreaming(prepare: () async throws -> Void,
        model: @MainActor ([String], @MainActor (Int, String) throws -> Void) async throws -> Void) async {
        // A new host may start before the previous translationTask unwinds.
        // A late teardown must not close the new worker's wake-up stream.
        guard !Task.isCancelled else { return }
        if workAvailable != nil {
            invalidateWorker()
            failPending(TranslatorError.translationSessionUnavailable)
        }
        let activeGeneration = sessionGeneration
        let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        workAvailable = signal
        defer {
            signal.finish()
            if activeGeneration == sessionGeneration {
                workAvailable = nil
                sessionReady = false
                failPending(TranslatorError.translationSessionUnavailable)
            }
        }
        preparationError = nil
        diagnosticRecorder?.event("translation.prepare.start")
        do { try await prepare() } catch {
            diagnosticRecorder?.event("translation.prepare.failed", ["code":String((error as NSError).code)])
            if activeGeneration == sessionGeneration {
                preparationError = String(describing:error)
                failPending(error)
            }
            return
        }
        guard activeGeneration == sessionGeneration, !Task.isCancelled else { return }
        var iterator = events.makeAsyncIterator()
        sessionReady = true
        diagnosticRecorder?.event("translation.prepare.ready")
        while !Task.isCancelled, activeGeneration == sessionGeneration {
            if queue.isEmpty {
                guard await iterator.next() != nil else { return }
                continue
            }
            let cancelled = queue.filter { $0.prefetch?.cancelled == true }
            for pending in cancelled { finish(pending, result: .failure(CancellationError())) }
            queue.removeAll { $0.prefetch?.cancelled == true }
            let batch = nextBatch()
            let ids = Set(batch.map(\.id))
            queue.removeAll { ids.contains($0.id) }
            guard !batch.isEmpty else { continue }
            let activePolicy = policyGeneration
            do {
                var missing: [RequestKey] = [], seen = Set<RequestKey>()
                // Keep batch results alive even when inserting a miss evicts a hit used below.
                var batchResults: [RequestKey: String] = [:]
                let modelBatchID = UUID()
                for pending in batch {
                    pending.diagnosticContext?.recorder?.event("translation.queue.finished",frame:pending.diagnosticContext?.id,["modelBatch":modelBatchID.uuidString,"seconds":String(Double(DispatchTime.now().uptimeNanoseconds-pending.enqueuedAt)/1e9),"kind":pending.prefetch != nil ? "prefetch" : pending.isFollowUp ? "followup" : "foreground"])
                    PerformanceProfiler.shared.recordElapsed(.translationQueue, startedAt: pending.enqueuedAt,
                        itemCount: 1, characterCount: pending.characters)
                    for segment in pending.plan.segments where segment.kind == .translate {
                        let key = RequestKey(source: segment.text, direction: pending.key.direction, options: pending.key.options)
                        if let cached = segmentCache.value(for: key) {
                            pending.diagnosticContext?.recorder?.event("translation.segment.cache_hit",frame:pending.diagnosticContext?.id)
                            batchResults[key] = cached
                            PerformanceProfiler.shared.increment("translation.segmentCacheHit")
                        } else if seen.insert(key).inserted {
                            PerformanceProfiler.shared.increment("translation.segmentCacheMiss"); missing.append(key)
                        } else { PerformanceProfiler.shared.increment("translation.segmentBatchDuplicate") }
                    }
                }
                func finishReady() {
                    for pending in batch {
                        // An orphaned old request cannot complete newly queued waiters for the same key.
                        guard requests[pending.key] == pending.id else { continue }
                        guard pending.plan.segments.allSatisfy({ segment in
                            segment.kind == .preserve || batchResults[RequestKey(source: segment.text, direction: pending.key.direction, options: pending.key.options)] != nil
                        }) else { continue }
                        var output = ""
                        for segment in pending.plan.segments {
                            if segment.kind == .preserve { output += segment.text }
                            else if let text = batchResults[RequestKey(source: segment.text,
                                direction: pending.key.direction, options: pending.key.options)] { output += text }
                            else { continue }
                        }
                        let willTrim = cache.count >= 512
                        trimCacheIfNeeded(&cache, maximumCount: 512, removalCount: 128)
                        cache[pending.key] = output
                        if pending.prefetch != nil { prefetchedKeys.insert(pending.key) }
                        if willTrim, !prefetchedKeys.isEmpty { prefetchedKeys = prefetchedKeys.filter { cache[$0] != nil } }
                        finish(pending, result: .success(output))
                    }
                }
                finishReady()
                if !missing.isEmpty {
                    let token = PerformanceProfiler.shared.begin(.translationModel, itemCount: missing.count,
                        characterCount: missing.reduce(0) { $0 + $1.source.count })
                    PerformanceProfiler.shared.increment("translation.modelCall")
                    PerformanceProfiler.shared.increment("translation.modelBatchSegments", by: missing.count)
                    var output = Array(repeating: "", count: missing.count)
                    let performanceModelStarted = DispatchTime.now().uptimeNanoseconds
                    var firstResponse = true
                    let contexts = batch.compactMap(\.diagnosticContext)
                    var linked = Set<UUID>()
                    let uniqueContexts = contexts.filter { linked.insert($0.id).inserted }
                    func modelEvent(_ name:String,_ fields:[String:String]) {
                        var values=fields
                        values["modelBatch"]=modelBatchID.uuidString
                        values["kind"]=batch.first?.prefetch != nil ? "prefetch" : "foreground"
                        if uniqueContexts.isEmpty { diagnosticRecorder?.event(name,values) }
                        else { for context in uniqueContexts { context.recorder?.event(name,frame:context.id,values) } }
                    }
                    modelEvent("translation.model.start",["count":String(missing.count)])
                    defer { modelEvent("translation.model.end",["seconds":String(Double(DispatchTime.now().uptimeNanoseconds-performanceModelStarted)/1e9)]) }
                    var received = Set<Int>()
                    let diagnosticModelID=modelBatchID,modelStarted=Date()
                    let runningPrefetch = batch.first.flatMap { $0.prefetch == nil ? nil : $0.id }
                    if let runningPrefetch { runningPrefetchIDs.insert(runningPrefetch) }
                    defer { if let runningPrefetch { runningPrefetchIDs.remove(runningPrefetch) } }
                    do {
                        try await model(missing.map(\.source)) { index, text in
                            guard Self.canCommitResults(activeGeneration: activeGeneration, currentGeneration: self.sessionGeneration,
                                isCancelled: Task.isCancelled), activePolicy == self.policyGeneration else { return }
                            guard missing.indices.contains(index), received.insert(index).inserted else {
                                self.diagnosticRecorder?.event("translation.response.invalid", ["index":String(index)])
                                throw TranslatorError.translationSessionUnavailable
                            }
                            if firstResponse {
                                firstResponse = false
                                modelEvent("translation.model.first_response",["seconds":String(Double(DispatchTime.now().uptimeNanoseconds-performanceModelStarted)/1e9)])
                            }
                            let key = missing[index]
                            output[index] = text
                            self.segmentCache.insert(text, for: key)
                            batchResults[key] = text
                            PerformanceProfiler.shared.increment("translation.segmentTranslated")
                            if received.count == missing.count {
                                modelEvent("translation.model.last_response",["seconds":String(Double(DispatchTime.now().uptimeNanoseconds-performanceModelStarted)/1e9)])
                            }
                            finishReady()
                        }
                        guard received.count == missing.count else { throw TranslatorError.translationSessionUnavailable }
                        PerformanceProfiler.shared.end(token)
                        recordModelBatch(batch,id:diagnosticModelID,sources:missing.map(\.source),outputs:output,error:nil,started:modelStarted)
                    } catch {
                        recordModelBatch(batch,id:diagnosticModelID,sources:missing.map(\.source),outputs:[],error:error,started:modelStarted,
                            receivedOutputs:Dictionary(uniqueKeysWithValues:received.map { ($0,output[$0]) }))
                        PerformanceProfiler.shared.end(token);throw error
                    }
                    if batch.first?.prefetch != nil {
                        for pending in queue where pending.prefetch == nil {
                            PerformanceProfiler.shared.recordElapsed(.translationPrefetchForegroundWait, startedAt: pending.enqueuedAt)
                        }
                    }
                    guard Self.canCommitResults(activeGeneration: activeGeneration, currentGeneration: sessionGeneration,
                        isCancelled: Task.isCancelled) else { return }
                    guard activePolicy == policyGeneration else { continue }
                }
            } catch {
                guard activePolicy == policyGeneration else { continue }
                batch.forEach { finish($0, result: .failure(error)) }
            }
        }
    }
    private func recordModelBatch(_ batch:[Pending],id:UUID,sources:[String],outputs:[String],error:Error?,started:Date,receivedOutputs:[Int:String]? = nil) {
        let data=DiagnosticModelBatch(id:id,sources:sources,outputs:outputs,error:error.map { String(describing:$0) },seconds:Date().timeIntervalSince(started),receivedOutputs:receivedOutputs)
        var recorded=Set<UUID>()
        for request in batch {
            guard let context=request.diagnosticContext,recorded.insert(context.id).inserted else { continue }
            context.recorder?.add("model-\(id).json",document:.init(data,estimatedBytes:(sources+outputs).reduce(0) { $0+$1.utf8.count*4 }+1024),to:context.id)
            context.recorder?.event("translation.model.finished",frame:context.id,["modelBatch":id.uuidString,"count":String(sources.count),"seconds":String(data.seconds),"failed":String(error != nil)])
        }
    }
    private func failPending(_ error: Error) {
        queue.removeAll(); requests.removeAll(); prefetchRequests.removeAll()
        let all = waiters; waiters.removeAll()
        all.values.joined().forEach { $0.continuation.resume(throwing: error) }
    }
    private func finish(_ pending: Pending, result: Result<String, Error>) {
        guard requests[pending.key] == pending.id else { return }
        requests.removeValue(forKey: pending.key)
        prefetchRequests.removeValue(forKey: pending.key)
        guard let values = waiters.removeValue(forKey: pending.id) else { return }
        if case .success = result { PerformanceProfiler.shared.increment("translation.completed", by: values.count) }
        values.forEach { $0.continuation.resume(with: result) }
    }
    private func trimCacheIfNeeded<K>(_ cache: inout [K: String], maximumCount: Int, removalCount: Int) {
        guard cache.count >= maximumCount else { return }
        for key in cache.keys.prefix(removalCount) { cache[key] = nil }
    }
}

@available(macOS 26.4, *)
enum TranslationStrategyPolicy {
    static func preferred() -> TranslationSession.Strategy { .lowLatency }
}

struct TranslationBridgeView: View {
    @ObservedObject var broker: TranslationBroker

    @ViewBuilder
    var body: some View {
        TranslationWorkerHost(broker: broker)
        if let english = broker.englishBroker {
            TranslationWorkerHost(broker: english).id(ObjectIdentifier(english))
        }
    }
}

private struct TranslationWorkerHost: View {
    @ObservedObject var broker: TranslationBroker

    @ViewBuilder var body: some View {
        if #available(macOS 26.4, *) {
            translationHost.translationTask(
                source: broker.sourceLocale,
                target: broker.direction.targetLocale,
                preferredStrategy: TranslationStrategyPolicy.preferred()
            ) { session in
                await broker.run(session: session)
            }
            .id(broker.direction.rawValue)
        } else {
            translationHost.translationTask(
                source: broker.sourceLocale,
                target: broker.direction.targetLocale
            ) { session in
                await broker.run(session: session)
            }
            .id(broker.direction.rawValue)
        }
    }

    private var translationHost: some View {
        Color.clear.frame(width: 1, height: 1)
    }
}

private struct DiagnosticModelBatch:Codable {
    let id:UUID
    let sources,outputs:[String]
    let error:String?
    let seconds:Double
    let receivedOutputs: [Int:String]?
}
