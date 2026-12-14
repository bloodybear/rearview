import AppKit

/// Contains only the settings that affect recognition for this input.
/// Changes to presentation or an unused pass must not invalidate cached OCR.
struct ClipboardOCRPlan: Equatable, Sendable {
    let context: OCRRequestContext
    let policy: RefinementOCRPolicy
    let realtime: OCRSettings?
    let refinement: OCRSettings?

    init(scale: CGFloat, preferences: ClipboardOCRPreferences) {
        let vision = preferences.provider == .vision
        context = OCRRequestContext(provider: preferences.provider, captureScale: scale,
            minimumConfidence: preferences.active.confidence,
            recognitionLanguageChoice: vision ? preferences.language : .unset)
        let strategy = vision ? preferences.strategy : .realtimeImmediately
        if strategy == .realtimeThenRefinement {
            policy = RefinementOCRPolicy(manualStrategy: strategy, alwaysRun: preferences.alwaysRefine,
                confidenceThreshold: preferences.threshold, delayMilliseconds: preferences.delay)
        } else {
            policy = RefinementOCRPolicy(manualStrategy: strategy)
        }
        realtime = vision && strategy != .refinementImmediately ? preferences.realtime.settings : nil
        refinement = strategy != .realtimeImmediately ? preferences.refinement.settings : nil
    }

    var firstMode: OCRMode { policy.manualStrategy == .refinementImmediately ? .refinement : .realtime }
}

@MainActor
final class ClipboardTranslationCoordinator {
    enum State: Equatable {
        case idle, processing, completed, noText, noTarget, failed, closed
    }

    private struct Unit: Sendable {
        let index: Int
        let text: String
        let language: TranslationSource
    }

    fileprivate struct Recognition {
        let batch: OCRService.RecognitionBatch
        let includedEnglish: Bool
    }

    let window: ClipboardTranslationWindow
    var onClose: (() -> Void)?
    private(set) var state: State = .idle
    var onPreferencesChange: ((ClipboardTranslationPreferences) -> Void)?
    private(set) var preferences: ClipboardTranslationPreferences
    var options: ClipboardTranslationOptions { preferences.options }
    private let ocr: any SessionOCRProvider
    private let defaults: UserDefaults
    private let makeTranslator: (ClipboardTranslationOptions) -> any SessionTranslationProvider
    private var translator: (any SessionTranslationProvider)?
    private var host: NSPanel?
    private var task: Task<Void, Never>?
    private var revision: UInt64 = 0
    private var input: ClipboardInput?
    private var image: CGImage?
    private var plan: ClipboardOCRPlan?
    private var recognition: [OCRMode: Recognition] = [:]

    init(screen: NSScreen,
         ocr: any SessionOCRProvider = OCRService(), defaults: UserDefaults = .standard,
         makeTranslator: @escaping (ClipboardTranslationOptions) -> any SessionTranslationProvider = {
             TranslationBroker(direction: $0.direction, protectsNonSourceText: $0.protectsNonSourceText)
         }) {
        preferences = .load(from: defaults)
        self.ocr = ocr
        self.defaults = defaults
        self.makeTranslator = makeTranslator
        window = ClipboardTranslationWindow(screen: screen, defaults: defaults)
        window.apply(preferences)
        window.controlBar.onTranslationDirectionChange = { [weak self] direction in
            self?.edit { $0.options.direction = direction }
        }
        window.controlBar.onEnglishTranslationToggle = { [weak self] in
            self?.edit { $0.options.includesEnglish.toggle() }
        }
        window.controlBar.onNonSourceTextProtectionToggle = { [weak self] in
            self?.edit { $0.options.protectsNonSourceText.toggle() }
        }
        window.controlBar.onTranslationBackgroundOpacityChange = { [weak self] opacity in
            self?.edit { $0.opacity = MirrorBackgroundOpacity.clamp(opacity) }
        }
        window.onRetry = { [weak self] in self?.retry() }
        window.onClose = { [weak self] in self?.finish() }
    }

    func present(_ value: ClipboardInput) {
        guard state != .closed else { return }
        window.activate()
        let nextPlan: ClipboardOCRPlan?
        if case .image = value {
            nextPlan = ClipboardOCRPlan(scale: window.backingScaleFactor, preferences: preferences.ocr)
        } else { nextPlan = nil }
        let reuse = value == input && plan == nextPlan
        window.beginInput(reusingCurrent: reuse, presentation: preferences.window)
        if reuse {
            if state == .failed { retry() }
            return
        }
        plan = nextPlan
        image = nil
        recognition.removeAll()
        input = value
        start()
    }

    private func edit(_ change: (inout ClipboardTranslationPreferences) -> Void) {
        guard state != .closed else { return }
        var value = preferences
        change(&value)
        guard value != preferences else { return }
        value.save(to: defaults)
        apply(value)
        onPreferencesChange?(value)
    }

    func apply(_ value: ClipboardTranslationPreferences, reset: Bool = false) {
        guard state != .closed else { return }
        let previous = preferences
        preferences = value
        window.apply(value, reset: reset)
        var restart = previous.options != options
        if previous.options.direction != options.direction {
            recognition.removeAll()
            // setDirection also persists the global preference.
            retireTranslator()
        }
        if let old = plan, previous.ocr != value.ocr {
            let next = ClipboardOCRPlan(scale: old.context.captureScale, preferences: value.ocr)
            if old != next {
                if old.context != next.context { recognition.removeAll() }
                if old.realtime != next.realtime { recognition[.realtime] = nil }
                if old.refinement != next.refinement { recognition[.refinement] = nil }
                plan = next
                restart = true
            }
        }
        if restart { start() }
    }

    func retry() {
        guard state == .failed else { return }
        retireTranslator()
        start()
    }

    private func retireTranslator() {
        host?.contentView = nil
        host?.close()
        host = nil
        translator = nil
    }

    func close() { window.close() }

    private func finish() {
        revision &+= 1
        task?.cancel()
        task = nil
        retireTranslator()
        recognition.removeAll()
        input = nil
        image = nil
        state = .closed
        onClose?()
    }

    private func start() {
        guard let input else { return }
        task?.cancel()
        revision &+= 1
        let id = revision
        state = .processing
        window.showProgress(.preparing)
        task = Task { [weak self] in
            guard let self else { return }
            defer { if self.revision == id { self.task = nil } }
            do {
                try self.check(id)
                switch input {
                case .text(let text): try await self.processText(text, id: id)
                case .image(let data): try await self.processImage(data, id: id)
                }
            } catch {
                guard self.revision == id, !Task.isCancelled else { return }
                self.state = .failed
                let message = (error as? ClipboardInputError)?.localizedDescription
                    ?? (error as? TranslatorError)?.localizedDescription
                    ?? L10n.text("번역을 완료하지 못했습니다.")
                self.window.showFailure(message)
            }
        }
    }

    private func check(_ id: UInt64) throws {
        guard id == revision else { throw CancellationError() }
        try Task.checkCancellation()
    }

    private func finishTranslation(requests: Int, successes: Int, hasText: Bool) {
        window.showProgress(nil)
        if requests == 0 {
            state = hasText ? .noTarget : .noText
            window.showNotice(hasText ? L10n.text("현재 번역 방향에 해당하는 텍스트가 없습니다.")
                                      : L10n.text("인식된 텍스트가 없습니다."), warning: true)
        } else if successes < requests {
            state = .failed
            window.showFailure(L10n.format("번역 %d건 실패", requests - successes))
        } else {
            state = .completed
        }
    }

    private func processText(_ text: String, id: UInt64) async throws {
        let document = try ClipboardTextDocument(text)
        let preview = try await document.render(translations: [:], frameID: id)
        try check(id)
        window.display(original: preview.original, result: preview.original, textSize: preview.size)
        let units = document.paragraphs.enumerated().compactMap { index, paragraph -> Unit? in
            let language = EnglishSentencePolicy.classify(paragraph.source, direction: options.direction,
                                                          enabled: options.includesEnglish)
            guard language != .excluded else { return nil }
            return Unit(index: index, text: paragraph.source, language: language)
        }
        let display: @MainActor ([Int: String]) async throws -> Void = { [self] output in
            let pages = try await document.render(translations: output, frameID: id)
            try check(id)
            window.display(original: pages.original, result: pages.result, textSize: pages.size)
        }
        let output = try await translate(units, context: "clipboardText", id: id, publish: display)
        try check(id)
        if !output.isEmpty { try await display(output) }
        try check(id)
        finishTranslation(requests: units.count, successes: output.count, hasText: true)
    }

    private func processImage(_ data: Data, id: UInt64) async throws {
        guard let plan else { return }
        if image == nil {
            let decoded = try await ClipboardInput.decode(data)
            try check(id)
            image = decoded
        }
        guard let image else { throw ClipboardInputError.unreadable }
        let provider = plan.context.provider
        if recognition[plan.firstMode] == nil {
            let preview = MirrorFrame(image: image, translatedItems: [], frameID: id,
                                      ocrProvider: provider, usesHybridProfile: false)
            window.display(original: preview, result: preview)
        }
        var mode = plan.firstMode
        while true {
            window.showProgress(.recognizing)
            if recognition[mode] == nil {
                let batch = try await ocr.recognize(image: image, mode: mode, regionOfInterest: nil,
                    includeRejectedAlternatives: false, settings: mode == .realtime ? plan.realtime : plan.refinement,
                    direction: options.direction, includesEnglish: options.includesEnglish, context: plan.context)
                try check(id)
                recognition[mode] = Recognition(batch: batch, includedEnglish: options.includesEnglish)
            }
            guard let recognized = recognition[mode] else { return }
            let lines = recognized.lines(for: options, image: image, context: plan.context)
            let units = lines.enumerated().compactMap { index, line -> Unit? in
                guard let language = line.translationSource, language != .excluded else { return nil }
                return Unit(index: index, text: line.sourceText, language: language)
            }
            func page(_ output: [Int: String]) -> MirrorFrame {
                let translations = output.map { MirrorTranslation(frameID: id, line: lines[$0.key], translatedText: $0.value) }
                let items = makeMirrorItems(frameID: id, recognizedLines: lines, translations: translations)
                return MirrorFrame(image: image, translatedItems: items, frameID: id,
                                   ocrProvider: provider, usesHybridProfile: false)
            }
            let original = page([:])
            if mode == plan.firstMode { window.display(original: original, result: original) }
            let refine = mode == .realtime && plan.policy.manualStrategy == .realtimeThenRefinement &&
                decideRefinementOCR(observationCount: lines.count, japaneseLines: units.map { lines[$0.index] },
                                    policy: plan.policy) != .skipHighConfidence
            // An atomic presentation needs only the last pass's translation.
            if !refine || preferences.style == .progressive {
                let output = try await translate(units, context: "ocr", id: id) { [weak window] partial in
                    window?.display(original: original, result: page(partial))
                }
                try check(id)
                if (!refine || preferences.style == .progressive), !output.isEmpty || mode != plan.firstMode {
                    window.display(original: original, result: page(output))
                }

                if !refine {
                    finishTranslation(requests: units.count, successes: output.count, hasText: !lines.isEmpty)
                    return
                }
            }
            mode = .refinement
            if recognition[mode] == nil { try await Task.sleep(for: plan.policy.delay) }
            try check(id)
        }
    }

    private func translate(_ units: [Unit], context: String, id: UInt64,
                           publish: @escaping @MainActor ([Int: String]) async throws -> Void) async throws -> [Int: String] {
        try check(id)
        guard !units.isEmpty else { return [:] }
        let worker = translator ?? makeTranslator(options)
        translator = worker
        worker.setIncludesEnglish(options.includesEnglish)
        worker.setProtectsNonSourceText(options.protectsNonSourceText)
        if let broker = worker as? TranslationBroker {
            if host == nil { host = AppDelegate.makeTranslationHost(broker) }
            if units.contains(where: { $0.language == .primary }) {
                window.showProgress(.preparing)
                let deadline = ContinuousClock.now + .seconds(60)
                while !broker.isReadyForTranslation, broker.preparationError == nil,
                      ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(12))
                }
                try check(id)
                guard broker.isReadyForTranslation else {
                    throw broker.preparationError == nil ? TranslatorError.translationSessionUnavailable
                                                        : TranslatorError.languageModelUnavailable
                }
            }
        }
        let protect = options.protectsNonSourceText
        var lastProgress = ContinuousClock.now
        var output: [Int: String] = [:]
        // Coalesce results without making the next model request wait for
        // rendering. A slow last paragraph must not hold back earlier ones.
        var pending: Task<Void, Never>?
        defer { pending?.cancel() }
        func schedulePartial() {
            guard preferences.style == .progressive, pending == nil else { return }
            pending = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(150))
                    guard let self, self.revision == id else { return }
                    let submitted = output.count
                    if self.preferences.style == .progressive, !self.window.showsOriginal, !self.window.mirrorView.hasActiveSelection {
                        try await publish(output)
                    }
                    try self.check(id)
                    pending = nil
                    if output.count > submitted { schedulePartial() }
                } catch {
                    // The final render reports errors. Cancelled previews have no UI effects.
                    pending = nil
                }
            }
        }
        window.showProgress(.translating(completed: 0, total: units.count))
        await withTaskGroup(of: (Int, String?).self) { group in
            func submit(_ unit: Unit) {
                group.addTask {
                    let options = TranslationRequestOptions(protectsNonSourceText: protect, context: context,
                                                            sourceLanguage: unit.language)
                    let value = try? await worker.translate(unit.text, options: options)
                    return (unit.index, value)
                }
            }
            var remaining = units.makeIterator()
            for _ in 0..<min(8, units.count) {
                if let unit = remaining.next() { submit(unit) }
            }
            var completed = 0
            while let (index, text) = await group.next() {
                guard revision == id, !Task.isCancelled else { group.cancelAll(); return }
                if let text, !text.isEmpty { output[index] = text }
                completed += 1
                if let unit = remaining.next() { submit(unit) }
                if completed < units.count, !output.isEmpty { schedulePartial() }
                if completed < units.count, lastProgress.duration(to: .now) >= .milliseconds(100) {
                    window.showProgress(.translating(completed: completed, total: units.count))
                    lastProgress = .now
                }
            }
        }
        try check(id)
        return output
    }
}

private extension ClipboardTranslationCoordinator.Recognition {
    /// The OCR engine already saw the pixels. Changing English eligibility can
    /// admit previously excluded lines, including low-confidence candidates.
    func lines(for options: ClipboardTranslationOptions, image: CGImage,
               context: OCRRequestContext) -> [RecognizedLine] {
        let changed = options.includesEnglish != includedEnglish
        var lines = batch.lines
        if changed, options.includesEnglish {
            for candidate in batch.confidenceRejected where EnglishSentencePolicy.accepts(
                candidate.text, direction: options.direction
            ) {
                lines.append(RecognizedLine(sourceText: candidate.text, normalizedRect: candidate.normalizedRect,
                    confidence: candidate.confidence, background: .lightBackground, foreground: .darkText))
            }
        }
        return lines.compactMap { line in
            var result = line
            let language = EnglishSentencePolicy.classify(line.sourceText, direction: options.direction,
                                                           enabled: options.includesEnglish)
            if changed, language == .excluded, line.confidence < context.minimumConfidence { return nil }
            if changed, language != .excluded, (line.translationSource ?? .excluded) == .excluded {
                let colors = ColorSampler.colors(in: image, normalizedRect: line.normalizedRect)
                result = RecognizedLine(id: line.id, sourceText: line.sourceText, normalizedRect: line.normalizedRect,
                    confidence: line.confidence, background: colors.background, foreground: colors.foreground,
                    selectionFragments: line.selectionFragments, selectionGeometrySource: line.selectionGeometrySource)
            }
            result.translationSource = changed ? language : (line.translationSource ?? language)
            result.ocrProvider = context.provider
            return result
        }
    }
}
