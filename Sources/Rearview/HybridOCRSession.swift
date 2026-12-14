import CoreGraphics
import Foundation

extension OCRRefreshSchedule {
    // Avoid saturating the machine with optional recognition. Beyond this
    // floor use the same full / partial deadlines as standalone OCR.
    func hybridYomiWait(for kind: Kind, fullMilliseconds: Int, partialMilliseconds: Int, floor: Int = 250,
                        now: ContinuousClock.Instant) -> Duration {
        let configured = remaining(for: kind, fullMilliseconds: fullMilliseconds,
                                   partialMilliseconds: partialMilliseconds, now: now)
        guard let lastAny else { return configured }
        return max(configured, .milliseconds(floor) - lastAny.duration(to: now))
    }
}

/// Scheduling and translation limits are independent of the capture rate.
/// Never adjust a global OCR preference while a request is in flight.
struct HybridOCRPlan: Equatable {
    let delay: Duration
    let budget: Int
    let roi: CGRect?
    let minimumConfidence: Float
    let characterBudget = 320

    init(_ observation: OCRPreviewResult, first: Bool, scene: Bool, continuous: Bool = false,
         timing: HybridTiming = .balanced, partial: Bool = true) {
        let local = !first && !scene && observation.localEdit && observation.moved == 0
        let covered = observation.confirmedCount > 0 &&
            observation.confirmedVisible * 4 >= observation.confirmedCount * 3
        // After a pause the first small scroll can leave just one or two
        // new rows. Begin Vision now and debounce subsequent movement.
        if first || (!continuous && (scene || local || covered)) {
            delay = .zero
        } else if local || (covered && observation.exposedBand != nil) {
            delay = .milliseconds(timing.localDelay)
        } else {
            delay = .milliseconds(timing.motionDelay)
        }
        let sparse = observation.confirmedCount == 0 || observation.confirmedVisible * 2 < observation.confirmedCount
        if local || covered { budget = 0 }
        else if first || scene { budget = 4 }
        else { budget = sparse ? 16 : 8 }
        roi = partial ? observation.exposedBand : nil
        minimumConfidence = first || scene ? 0.90 : 0.70
    }
}

struct HybridOCRText: Hashable, Sendable {
    let source: String
    let language: TranslationSource
    init(_ line: RecognizedLine) {
        source = line.sourceText
        language = line.translationSource ?? .primary
    }
}

enum HybridOCRLines {
    static func eligible(_ batch: OCRService.RecognitionBatch, roi: CGRect?, height: Int,
                         direction: TranslationDirection, includesEnglish: Bool) -> [RecognizedLine] {
        batch.lines.compactMap { original in
            var line = original
            let box = line.normalizedRect
            guard box.width > 0, box.height > 0, !line.sourceText.isEmpty else { return nil }
            if let roi {
                // A crop boundary can cut through a word. Only the physical
                // edge of the screen is allowed to touch a recognized box.
                let margin = 1 / CGFloat(height)
                if roi.minY > 0 && box.minY <= roi.minY + margin { return nil }
                if roi.maxY < 1 && box.maxY >= roi.maxY - margin { return nil }
            }
            line.translationSource = original.translationSource ?? EnglishSentencePolicy.classify(
                line.sourceText, direction: direction, enabled: includesEnglish)
            guard line.translationSource != .excluded else { return nil }
            line.ocrProvider = .yomi
            return line
        }
    }

    static func select(_ lines: [RecognizedLine], occupied: [CGRect], plan: HybridOCRPlan,
                       cached: Set<HybridOCRText>) -> [RecognizedLine] {
        let candidates = lines.filter { line in
            guard line.confidence >= plan.minimumConfidence || cached.contains(HybridOCRText(line)) else { return false }
            return !occupied.contains { OCRPreviewWorker.overlaps(line.normalizedRect, $0) }
        }.sorted {
            if $0.confidence != $1.confidence { return $0.confidence > $1.confidence }
            if $0.normalizedRect.midY != $1.normalizedRect.midY { return $0.normalizedRect.midY > $1.normalizedRect.midY }
            return $0.normalizedRect.minX < $1.normalizedRect.minX
        }
        var keys = cached, remaining = plan.budget, characters = plan.characterBudget
        return candidates.filter { line in
            let key = HybridOCRText(line)
            if keys.contains(key) { return true }
            guard remaining > 0, line.sourceText.count <= characters else { return false }
            characters -= line.sourceText.count
            remaining -= 1
            keys.insert(key)
            return true
        }
    }

    /// Late recognition may still have useful lines. Verify before spending
    /// any translation budget, then verify again in the live presenter.
    static func projected(_ lines: [RecognizedLine], from source: CGImage, to target: CGImage,
                          scale: CGFloat, allowScroll: Bool) async -> [RecognizedLine] {
        guard !lines.isEmpty, !Task.isCancelled, let a = FramePixels(source),
              let b = FramePixels(target), a.compatible(b) else { return [] }
        let projection = OCRLineProjection(pixels: a, rects: lines.map(\.normalizedRect), scale: scale)
        let size = projection.size
        return projection.tracking.placements(in: b, allowScroll: allowScroll).map { placement in
            let line = lines[placement.index]
            guard placement.dy != 0 else { return line }
            let dy = CGFloat(placement.dy) / size.height
            var moved = RecognizedLine(id: line.id, sourceText: line.sourceText,
                normalizedRect: line.normalizedRect.offsetBy(dx: 0, dy: dy),
                confidence: line.confidence, background: line.background, foreground: line.foreground,
                selectionFragments: line.selectionFragments.map {
                    .init(text: $0.text, normalizedRect: $0.normalizedRect.offsetBy(dx: 0, dy: dy))
                }, selectionGeometrySource: line.selectionGeometrySource?.mapped(
                    to: CGRect(x: 0, y: CGFloat(placement.dy), width: size.width, height: size.height), frameSize: size))
            moved.translationSource = line.translationSource
            moved.ocrProvider = .yomi
            return moved
        }
    }
}

/// One speculative Yomi job and one replaceable Vision deadline. All
/// translations use the session broker. The small memo belongs to this one
/// direction, protection policy and capture scope, and is discarded with it.
@MainActor final class HybridOCRSession {
    private struct Input {
        let preview: OCRPreviewResult
        let plan: HybridOCRPlan
        var id: UInt64 { preview.frame.frameID }
    }

    private let ocr: any SessionOCRProvider
    private let broker: any SessionTranslationProvider
    private let direction: TranslationDirection
    private let includesEnglish: Bool
    private let protection: Bool
    private let scale: Double
    private let publish: ((OCRPreviewUpdate) -> Void)?
    private let confirm: (UInt64) -> Void
    private let event: (String, [String: String]) -> Void
    private var latest: Input?
    private var waiting: Task<Void, Never>?
    private var speculative: Task<Void, Never>?
    private var yomiSchedule = OCRRefreshSchedule()
    private var waitingForYomiInterval = false
    private var lastAttempt: UInt64?
    private var retriedVision: UInt64?
    private var previousChange: ContinuousClock.Instant?
    var timing = HybridTiming.load()
    private var closed = false
    private var visionReady = false
    private var memo: [HybridOCRText: String] = [:]
    var needsConfirmationForEmptyComparison: Bool {
        guard let observation = latest?.preview else { return true }
        return observation.confirmedCount == 0 || observation.confirmedVisible < observation.confirmedCount ||
            observation.moved != 0 || evidence != nil
    }
    private(set) var evidence: (id: UInt64, batch: OCRService.RecognitionBatch)?
    var busy: Bool { waiting != nil || speculative != nil }

    init(ocr: any SessionOCRProvider, broker: any SessionTranslationProvider,
         direction: TranslationDirection, includesEnglish: Bool, protection: Bool, scale: Double,
         publish: ((OCRPreviewUpdate) -> Void)?, confirm: @escaping (UInt64) -> Void,
         event: @escaping (String, [String: String]) -> Void) {
        self.ocr = ocr
        self.broker = broker
        self.direction = direction
        self.includesEnglish = includesEnglish
        self.protection = protection
        self.scale = scale
        self.publish = publish
        self.confirm = confirm
        self.event = event
    }

    func invalidate() {
        closed = true
        cancelAutomaticRequests()
        memo.removeAll()
    }

    /// An explicit refresh owns its result even if an idle timer was armed
    /// for an earlier ID with identical pixels. Preserve displayed geometry.
    func cancelAutomaticRequests() {
        waiting?.cancel()
        waiting = nil
        speculative?.cancel()
        latest = nil
        previousChange = nil
        evidence = nil
        visionReady = true
    }

    func observe(_ observation: OCRPreviewResult, scene: Bool) {
        guard !closed else { return }
        let now = ContinuousClock.now
        let continuous = previousChange.map { $0.duration(to: now) < .milliseconds(350) } ?? false
        previousChange = now
        let plan = HybridOCRPlan(observation, first: latest == nil, scene: scene, continuous: continuous,
                                 timing: timing, partial: OCRProfile.confirmation.partialEnabled())
        let input = Input(preview: observation, plan: plan)
        latest = input
        waiting?.cancel()
        waiting = nil
        evidence = nil
        visionReady = observation.hasCompleteMatch
        if scene || visionReady || plan.budget == 0 || waitingForYomiInterval { speculative?.cancel() }
        guard !visionReady else { return }
        event("plan", ["frameID": String(input.id), "budget": String(plan.budget),
                       "delay": String(describing: plan.delay), "band": String(plan.roi != nil),
                       "visible": String(observation.confirmedVisible), "baseline": String(observation.confirmedCount)])
        scheduleYomi()
        scheduleConfirmation(input.id, delay: plan.delay)
    }

    /// Identical captures do not rearm the idle timer. Give a temporary
    /// recognition failure one more attempt while that screen is current.
    @discardableResult
    func visionFailed(frameID: UInt64) -> Bool {
        guard !closed, !visionReady, latest?.id == frameID, retriedVision != frameID else { return false }
        retriedVision = frameID
        event("retry", ["frameID": String(frameID)])
        scheduleConfirmation(frameID, delay: .milliseconds(500))
        return true
    }

    private func scheduleConfirmation(_ id: UInt64, delay: Duration) {
        if delay == .zero {
            confirm(id)
        } else {
            waiting = Task { [weak self] in
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, !Task.isCancelled, !closed, latest?.id == id else { return }
                waiting = nil
                confirm(id)
            }
        }
    }

    func visionRecognized(frameID: UInt64) {
        guard !closed, latest?.id == frameID else { return }
        visionReady = true
        speculative?.cancel()
        waiting?.cancel()
        waiting = nil
    }

    func remember(_ line: RecognizedLine, translation: String) {
        guard publish != nil, !closed, !translation.isEmpty, translation != line.sourceText else { return }
        if memo.count >= 512 { memo.removeAll(keepingCapacity: true) }
        memo[HybridOCRText(line)] = translation
    }

    private func scheduleYomi() {
        guard !closed, !visionReady, speculative == nil, let input = latest,
              input.plan.budget > 0, input.id != lastAttempt else { return }
        speculative = Task { [weak self] in
            guard let self else { return }
            defer {
                waitingForYomiInterval = false
                speculative = nil
                scheduleYomi()
            }
            // A newly admitted capture cancels only the sleep and evaluates
            // its own region and deadline. No capture queue is accumulated.
            guard let target = latest, !closed, !visionReady, !Task.isCancelled,
                  target.plan.budget > 0, lastAttempt != target.id else { return }
            let kind: OCRRefreshSchedule.Kind = target.plan.roi == nil ? .full : .partial
            let delay = yomiSchedule.hybridYomiWait(for: kind,
                fullMilliseconds: timing.previewFull,
                partialMilliseconds: timing.previewPartial, floor: timing.previewFloor, now: .now)
            if delay > .zero {
                waitingForYomiInterval = true
                do { try await Task.sleep(for: delay) } catch { return }
                waitingForYomiInterval = false
            }
            guard !closed, !visionReady, !Task.isCancelled, latest?.id == target.id else { return }
            lastAttempt = target.id
            yomiSchedule.started(kind, at: .now)
            await recognize(target)
        }
    }

    private func recognize(_ input: Input) async {
        let frame = input.preview.frame
        let started = ContinuousClock.now
        do {
            let batch = try await ocr.recognize(image: frame.image, mode: .realtime,
                regionOfInterest: input.plan.roi, includeRejectedAlternatives: false, settings: nil,
                direction: direction, includesEnglish: includesEnglish, context: .init(profile: .preview, captureScale: scale))
            guard !closed, !visionReady, !Task.isCancelled, let target = latest else { return }
            var lines = HybridOCRLines.eligible(batch, roi: input.plan.roi, height: frame.image.height,
                direction: direction, includesEnglish: includesEnglish)
            if input.id == target.id {
                evidence = (target.id, .init(lines: lines, debugItems: batch.debugItems,
                    rawObservationCount: batch.rawObservationCount, missingCandidateCount: batch.missingCandidateCount,
                    confidenceRejected: batch.confidenceRejected))
            } else {
                guard publish != nil else { return }
                lines = await HybridOCRLines.projected(lines, from: frame.image, to: target.preview.frame.image,
                    scale: scale, allowScroll: OCRScrollPreference.enabled())
            }
            guard !closed, !visionReady, !Task.isCancelled, latest?.id == target.id, target.plan.budget > 0 else { return }
            // Atomic presentation uses the same-frame evidence above but
            // never requests translations for a provisional result.
            guard publish != nil else {
                event("yomi", ["frameID": String(input.id), "target": String(target.id),
                    "candidates": String(lines.count), "requested": "0", "purpose": "evidence"])
                return
            }
            let occupied = target.preview.frame.translatedItems.filter(\.isTranslated).map(\.normalizedRect)
            let selected = HybridOCRLines.select(lines, occupied: occupied, plan: target.plan, cached: Set(memo.keys))
            var requests: [HybridOCRText: RecognizedLine] = [:]
            for line in selected where memo[HybridOCRText(line)] == nil { requests[HybridOCRText(line)] = line }
            event("yomi", ["frameID": String(input.id), "target": String(target.id), "candidates": String(lines.count),
                "requested": String(requests.count), "elapsed": String(describing: started.duration(to: .now))])
            guard !selected.isEmpty else { return }
            await translate(requests, selected: selected, target: target)
        } catch {
            guard !closed, !Task.isCancelled else { return }
            event("yomi.failed", ["frameID": String(input.id), "code": String((error as NSError).code)])
            // Optional previews must never prevent Vision confirmation.
        }
    }

    private func translate(_ requests: [HybridOCRText: RecognizedLine], selected: [RecognizedLine], target: Input) async {
        let frame = target.preview.frame
        // Keep this preview's completed text even if the bounded session
        // memo rolls over while the other translations are pending.
        var visible: [RecognizedLine] = []
        var translated: [MirrorTranslation] = []
        func append(_ line: RecognizedLine, _ text: String) {
            visible.append(line)
            translated.append(MirrorTranslation(frameID: target.id, line: line, translatedText: text))
        }
        for line in selected {
            if let text = memo[HybridOCRText(line)] { append(line, text) }
        }
        var submitted = 0, publications = 0
        var lastPublish = ContinuousClock.now
        func submit() {
            guard visible.count > submitted, !closed, !visionReady, !Task.isCancelled else { return }
            submitted = visible.count
            publications += 1
            lastPublish = .now
            let items = makeMirrorItems(frameID: target.id, recognizedLines: visible, translations: translated)
            publish?(.init(frame: MirrorFrame(image: frame.image, translatedItems: items, frameID: target.id, ocrProvider: .yomi),
                          final: false, complete: false, provisional: true))
        }
        submit()
        await withTaskGroup(of: (RecognizedLine, String?).self) { group in
            for line in requests.values {
                group.addTask { [broker, protection] in
                    guard !Task.isCancelled else { return (line, nil) }
                    let text = try? await broker.translate(line.sourceText, options: .init(protectsNonSourceText: protection,
                        context: "ocr", sourceLanguage: line.translationSource ?? .primary))
                    return (line, text)
                }
            }
            for await (line, text) in group {
                guard !closed, !visionReady, !Task.isCancelled else { group.cancelAll(); return }
                guard let text, !text.isEmpty, text != line.sourceText else { continue }
                remember(line, translation: text)
                let key = HybridOCRText(line)
                for match in selected where HybridOCRText(match) == key { append(match, text) }
                // Deliver the first line immediately. For slow batches allow
                // up to three more cumulative updates before the final flush.
                if submitted == 0 || (publications < 4 && visible.count < selected.count &&
                    lastPublish.duration(to: .now) >= .milliseconds(64)) {
                    submit()
                }
            }
        }
        submit()
    }
}
