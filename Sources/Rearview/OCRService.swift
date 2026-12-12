import AppKit
import Vision

enum OCRMode: String, Codable, Sendable {
    case realtime
    case refinement
}

func ocrScaledImage(_ image: CGImage, by scale: Float) -> CGImage {
    guard scale > 1.001 else { return image }
    let width = max(1, Int((CGFloat(image.width) * CGFloat(scale)).rounded()))
    let height = max(1, Int((CGFloat(image.height) * CGFloat(scale)).rounded()))
    let space: CGColorSpace
    if let originalSpace = image.colorSpace, originalSpace.model == .rgb {
        space = originalSpace
    } else {
        space = CGColorSpaceCreateDeviceRGB()
    }
    // CGImage accepts unpremultiplied alpha; CGContext does not. Never copy
    // an arbitrary input bitmapInfo into a drawing destination.
    guard let context = CGContext(data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage() ?? image
}

/// A CGImage subimage can expose a parent stride with an offset into the
/// last row. Vision/Core Image may read a complete stride past that row.
/// Render into independently owned, tightly packed rows even at the bottom
/// right edge of a large capture. The input crop uses top-down pixels.
func ocrVisionCrop(_ image: CGImage, to crop: CGRect) -> CGImage? {
    let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    guard !crop.isEmpty, bounds.contains(crop), crop.integral == crop else { return nil }
    let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
    let width = Int(crop.width), height = Int(crop.height)
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: space,
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
    else { return nil }
    context.setBlendMode(.copy)
    context.interpolationQuality = .none
    context.draw(image, in: bounds.offsetBy(dx: -crop.minX, dy: crop.maxY - bounds.height))
    return context.makeImage()
}

enum OCRRecognitionPolicy {
    static var minimumConfidenceKey: String { key(for: .load()) }
    static func key(for provider: OCRProvider) -> String { provider == .vision ? "ocr.filter.minimumConfidence" : "ocr.yomi.minimumConfidence" }
    @TaskLocal static var requestMinimumTextHeight: Float?
    @TaskLocal static var requestLanguageChoice: OCRRecognitionLanguageChoice?
    @TaskLocal static var requestConfidence: Float?
    static let defaultMinimumConfidence = AppDefaults.ocrMinimumConfidence
    static let minimumConfidenceRange: ClosedRange<Float> = 0...1

    static var minimumConfidence: Float { load() }

    static func load(from defaults: UserDefaults = .standard, provider: OCRProvider = .load()) -> Float {
        let minimumConfidenceKey = key(for: provider)
        guard defaults.object(forKey: minimumConfidenceKey) != nil else {
            return defaultMinimumConfidence
        }
        return clamp(defaults.float(forKey: minimumConfidenceKey))
    }

    static func save(_ confidence: Float, to defaults: UserDefaults = .standard) {
        defaults.set(clamp(confidence), forKey: minimumConfidenceKey)
    }

    static func clamp(_ confidence: Float) -> Float {
        min(minimumConfidenceRange.upperBound, max(minimumConfidenceRange.lowerBound, confidence))
    }

    static func accepts(
        text: String, confidence: Float, visionLanguages: [Locale.Language]? = nil,
        minimumConfidence: Float? = nil,
        direction: TranslationDirection = .japaneseToKorean
    ) -> Bool {
        confidence >= (minimumConfidence ?? Self.minimumConfidence)
            || LanguageProtector.containsSourceLanguage(
                text, direction: direction, visionLanguages: visionLanguages
            )
    }
}

final class OCRService: @unchecked Sendable {
    private let yomi: YomiOCR
    init(yomi: YomiOCR = .shared) { self.yomi = yomi }

    private struct CandidateValue: Sendable {
        let text: String
        let confidence: Float
    }

    private struct ParsedObservation: Sendable {
        let normalizedRect: CGRect
        let recognitionLanguages: [Locale.Language]
        let candidates: [CandidateValue]
        let selectionGeometrySource: OCRSelectionGeometrySource?
    }

    struct RejectedCandidate: Codable, Sendable {
        struct Alternative: Codable, Sendable {
            let text: String
            let confidence: Float
        }
        let text: String
        let normalizedRect: CGRect
        let confidence: Float
        let alternatives: [Alternative]
    }

    struct RecognitionBatch: Sendable {
        let lines: [RecognizedLine]
        let debugItems: [OCRDebugItem]
        let rawObservationCount: Int
        let missingCandidateCount: Int
        let confidenceRejected: [RejectedCandidate]
    }

    func recognize(
        image: CGImage, mode: OCRMode, regionOfInterest: CGRect? = nil,
        includeRejectedAlternatives: Bool = false,
        settings: OCRSettings? = nil,
        direction: TranslationDirection = .japaneseToKorean
    ) async throws -> RecognitionBatch {
        try await recognize(image: image, mode: mode, regionOfInterest: regionOfInterest,
            includeRejectedAlternatives: includeRejectedAlternatives, settings: settings,
            direction: direction, includesEnglish: false)
    }

    func recognize(
        image: CGImage, mode: OCRMode, regionOfInterest: CGRect? = nil,
        includeRejectedAlternatives: Bool = false,
        settings: OCRSettings? = nil,
        direction: TranslationDirection = .japaneseToKorean, includesEnglish: Bool
    ) async throws -> RecognitionBatch {
        return try await recognize(image: image, mode: mode, regionOfInterest: regionOfInterest,
            includeRejectedAlternatives: includeRejectedAlternatives, settings: settings,
            direction: direction, includesEnglish: includesEnglish, context: OCRRequestContext())
    }

    func recognize(image: CGImage, mode: OCRMode, regionOfInterest: CGRect? = nil,
        includeRejectedAlternatives: Bool = false, settings: OCRSettings? = nil,
        direction: TranslationDirection = .japaneseToKorean, includesEnglish: Bool = false,
        context: OCRRequestContext) async throws -> RecognitionBatch {
        try await OCRRecognitionPolicy.$requestLanguageChoice.withValue(context.recognitionLanguageChoice) {
        try await OCRRecognitionPolicy.$requestConfidence.withValue(context.minimumConfidence) {
        if context.provider == .yomi {
            try Task.checkCancellation()
            return try await recognizeYomi(image: image, roi: regionOfInterest, context: context,
                direction: direction, includesEnglish: includesEnglish)
        }
        let effectiveSettings = settings ?? OCRSettings.defaultProfile(for: mode)
        if let regionOfInterest {
            let crop = Self.yomiPixelCrop(regionOfInterest, imageSize: CGSize(width: image.width, height: image.height))
            guard !crop.isNull, crop.width > 2, crop.height > 2 else {
                return makeBatch(observations: [], image: image, direction: direction, includesEnglish: includesEnglish)
            }
            guard let pixels = ocrVisionCrop(image, to: crop) else { throw OCRPartialError.emptyRecognition }
            // Preserve the source-image minimum text height after physically cropping.
            let minimumHeight = effectiveSettings.minimumTextHeight * Float(image.height) / Float(pixels.height)
            if minimumHeight > 1 { return makeBatch(observations: [], image: image, direction: direction, includesEnglish: includesEnglish) }
            let batch = try await OCRRecognitionPolicy.$requestMinimumTextHeight.withValue(minimumHeight) {
                try await recognize(image: pixels, mode: mode, includeRejectedAlternatives: includeRejectedAlternatives,
                    settings: effectiveSettings, direction: direction, includesEnglish: includesEnglish, context: context)
            }
            return Self.mapCroppedBatch(batch, crop: crop, size: CGSize(width: image.width, height: image.height))
        }
        if effectiveSettings.engine == .document {
            if #available(macOS 26.0, *) {
                return try await recognizeDocument(
                    image: image,
                    regionOfInterest: regionOfInterest,
                    includeRejectedAlternatives: includeRejectedAlternatives,
                    settings: effectiveSettings, direction: direction, includesEnglish: includesEnglish
                )
            }
        }
        return try await recognizeText(
            image: image,
            regionOfInterest: regionOfInterest,
            includeRejectedAlternatives: includeRejectedAlternatives,
            settings: effectiveSettings, direction: direction, includesEnglish: includesEnglish
        )
        }
        }
    }

    private static func mapCroppedBatch(_ batch: RecognitionBatch, crop: CGRect, size: CGSize) -> RecognitionBatch {
        let bottomLeft = CGRect(x: crop.minX, y: size.height-crop.maxY, width: crop.width, height: crop.height)
        func mapped(_ rect: CGRect) -> CGRect { AXImageOCRProcessor.normalized(rect, in: bottomLeft, frameSize: size) }
        return RecognitionBatch(lines: batch.lines.map { line in
            var result = RecognizedLine(id: line.id, sourceText: line.sourceText, normalizedRect: mapped(line.normalizedRect),
                confidence: line.confidence, background: line.background, foreground: line.foreground,
                selectionFragments: line.selectionFragments.map { .init(text: $0.text, normalizedRect: mapped($0.normalizedRect)) },
                selectionGeometrySource: line.selectionGeometrySource?.mapped(to: bottomLeft, frameSize: size))
            result.translationSource = line.translationSource
            return result
        }, debugItems: batch.debugItems.map { item in
            OCRDebugItem(id: item.id, status: item.status, rawText: item.rawText, confidence: item.confidence,
                recognitionLanguages: item.recognitionLanguages, translatedText: item.translatedText, normalizedRect: mapped(item.normalizedRect))
        }, rawObservationCount: batch.rawObservationCount, missingCandidateCount: batch.missingCandidateCount,
           confidenceRejected: batch.confidenceRejected.map { .init(text: $0.text, normalizedRect: mapped($0.normalizedRect), confidence: $0.confidence, alternatives: $0.alternatives) })
    }

    private func recognizeYomi(image: CGImage, roi: CGRect?, context: OCRRequestContext,
                               direction: TranslationDirection, includesEnglish: Bool) async throws -> RecognitionBatch {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let crop = Self.yomiPixelCrop(roi, imageSize: bounds.size)
        guard !crop.isNull, crop.width > 2, crop.height > 2, let pixels = image.cropping(to: crop) else {
            return makeBatch(observations: [], image: image, direction: direction, includesEnglish: includesEnglish)
        }
        let diagnostic = DiagnosticTaskScope.context
        let started = DispatchTime.now().uptimeNanoseconds
        do {
            let result = try await yomi.recognize(pixels, scale: context.captureScale)
            await diagnostic?.recordYomi(result)
            let width = Double(pixels.width)/context.captureScale, height = Double(pixels.height)/context.captureScale
            func mapped(_ box: YomiOCRResult.Box) -> CGRect {
                AXImageOCRProcessor.normalized(box.normalized(width: width, height: height),
                    in: CGRect(x: crop.minX, y: bounds.height-crop.maxY, width: crop.width, height: crop.height), frameSize: bounds.size)
            }
            let observations = try (result.lines ?? []).map { line -> ParsedObservation in
                let text = line.Words.map(\.Text).joined(separator: " ")
                var fragments: [RecognizedTextFragment] = []
                for (index, word) in line.Words.enumerated() {
                    guard word.Text.unicodeScalars.count == word.Chars.count else {
                        throw NSError(domain: "YomiOCR", code: 4, userInfo: [NSLocalizedDescriptionKey: "Yomi OCR 문자와 박스 개수가 다릅니다."])
                    }
                    if index > 0 {
                        let before = mapped(line.Words[index-1].Box), after = mapped(word.Box)
                        fragments.append(.init(text: " ", normalizedRect: CGRect(x: before.maxX, y: after.minY,
                            width: max(0, after.minX-before.maxX), height: after.height)))
                    }
                    var scalar = 0
                    for character in word.Text {
                        let count = String(character).unicodeScalars.count
                        let rect = word.Chars[scalar..<scalar+count].map(mapped).reduce(CGRect.null) { $0.union($1) }
                        fragments.append(.init(text: String(character), normalizedRect: rect))
                        scalar += count
                    }
                }
                return ParsedObservation(normalizedRect: mapped(line.textBox), recognitionLanguages: [],
                    candidates: [.init(text: text, confidence: line.Words.map(\.Confidence).min() ?? 0)],
                    selectionGeometrySource: OCRSelectionGeometrySource(fragments: fragments))
            }
            try Task.checkCancellation()
            await diagnostic?.recordEvent("ocr.yomi", fields: ["provider": "yomi", "model": YomiOCR.modelVersion,
                "workers": "4", "scale": String(context.captureScale), "roi": String(describing: roi),
                "modelMS": String(result.model_ms), "readMS": String(result.read_ms),
                "seconds": String(Double(DispatchTime.now().uptimeNanoseconds-started)/1e9)])
            return makeBatch(observations: observations, image: image, direction: direction, includesEnglish: includesEnglish)
        } catch {
            await diagnostic?.recordEvent("ocr.yomi.failed", fields: ["model": YomiOCR.modelVersion,
                "errorDomain": (error as NSError).domain, "errorCode": String((error as NSError).code)])
            throw error
        }
    }

    static func yomiPixelCrop(_ roi: CGRect?, imageSize: CGSize) -> CGRect {
        let bounds = CGRect(origin: .zero, size: imageSize)
        guard let roi else { return bounds }
        guard roi.minX.isFinite, roi.minY.isFinite, roi.width.isFinite, roi.height.isFinite,
              roi.width > 0, roi.height > 0 else { return .null }
        let clipped = roi.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clipped.isNull else { return .null }
        // Avoid expanding an exact pixel edge because normalized decimal arithmetic
        // produced e.g. 199.99999999999997 instead of 200.
        func snap(_ value: CGFloat) -> CGFloat {
            abs(value-value.rounded()) < 1e-7 ? value.rounded() : value
        }
        let left = floor(snap(clipped.minX*imageSize.width))
        let top = floor(snap((1-clipped.maxY)*imageSize.height))
        let right = ceil(snap(clipped.maxX*imageSize.width))
        let bottom = ceil(snap((1-clipped.minY)*imageSize.height))
        return CGRect(x: left, y: top, width: right-left, height: bottom-top).intersection(bounds)
    }

    private func recognizeText(
        image: CGImage, regionOfInterest: CGRect?,
        includeRejectedAlternatives: Bool, settings: OCRSettings,
        direction: TranslationDirection, includesEnglish: Bool
    ) async throws -> RecognitionBatch {
        let minimumConfidence = OCRRecognitionPolicy.requestConfidence ?? OCRRecognitionPolicy.minimumConfidence
        let minimumTextHeight = OCRRecognitionPolicy.requestMinimumTextHeight ?? settings.minimumTextHeight
        let diagnostic = DiagnosticTaskScope.context
        let languageChoice = OCRRecognitionPolicy.requestLanguageChoice ?? .load()
        let timing = OCRDiagnosticTiming()
        let result: RecognitionBatch
        do { result = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                timing.entered = DispatchTime.now().uptimeNanoseconds
                autoreleasepool {
                    let preparedImage = ocrScaledImage(image, by: settings.imageScale)
                    guard preparedImage.width > 2, preparedImage.height > 2 else {
                        continuation.resume(returning: self.makeBatch(
                            observations: [], image: image, direction: direction, includesEnglish: includesEnglish, minimumConfidence: minimumConfidence
                        ))
                        return
                    }

                    let request = VNRecognizeTextRequest()
                    request.recognitionLevel = .accurate
                    request.revision = VNRecognizeTextRequest.currentRevision
                    // Vision applies one dominant language model to an observation. The
                    // user can choose either supported ordering, or let Vision decide.
                    if let languages = languageChoice.languages {
                        request.recognitionLanguages = languages
                    }
                    request.automaticallyDetectsLanguage = settings.automaticallyDetectsLanguage
                    request.usesLanguageCorrection = settings.usesLanguageCorrection
                    request.minimumTextHeight = minimumTextHeight
                    if let regionOfInterest { request.regionOfInterest = regionOfInterest }
                    do {
                        try VNImageRequestHandler(cgImage: preparedImage, options: [:]).perform([request])
                    } catch {
                        continuation.resume(throwing: error)
                        return
                    }

                    let observations = request.results ?? []
                    let candidateLimit = includeRejectedAlternatives ? 10 : 1
                    let parsed = observations.map { observation in
                        let candidates = observation.topCandidates(candidateLimit)
                        return ParsedObservation(
                            normalizedRect: observation.boundingBox,
                            recognitionLanguages: self.recognizedLanguages(for: observation),
                            candidates: candidates.map {
                                CandidateValue(text: $0.string, confidence: $0.confidence)
                            },
                            selectionGeometrySource: candidates.first.map {
                                OCRSelectionGeometrySource(
                                    candidate: $0, fallbackRect: observation.boundingBox
                                )
                            }
                        )
                    }
                    continuation.resume(returning: self.makeBatch(
                        observations: parsed, image: image, direction: direction, includesEnglish: includesEnglish, minimumConfidence: minimumConfidence
                    ))
                }
            }
        } } catch {
            await diagnostic?.recordTiming("ocr.recognition",started:timing.queued,entered:timing.entered,ended:DispatchTime.now().uptimeNanoseconds)
            throw error
        }
        await diagnostic?.recordTiming("ocr.recognition",started:timing.queued,entered:timing.entered,ended:DispatchTime.now().uptimeNanoseconds)
        return result
    }

    @available(macOS 26.0, *)
    private func recognizeDocument(
        image: CGImage, regionOfInterest: CGRect?,
        includeRejectedAlternatives: Bool, settings: OCRSettings,
        direction: TranslationDirection, includesEnglish: Bool
    ) async throws -> RecognitionBatch {
        let preparedImage = ocrScaledImage(image, by: settings.imageScale)
        guard preparedImage.width > 2, preparedImage.height > 2 else {
            return makeBatch(observations: [], image: image, direction: direction, includesEnglish: includesEnglish)
        }
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.minimumTextHeightFraction = OCRRecognitionPolicy.requestMinimumTextHeight ?? settings.minimumTextHeight
        request.textRecognitionOptions.automaticallyDetectLanguage =
            settings.automaticallyDetectsLanguage
        request.textRecognitionOptions.useLanguageCorrection = settings.usesLanguageCorrection
        request.textRecognitionOptions.maximumCandidateCount =
            includeRejectedAlternatives ? 10 : 1
        request.textRecognitionOptions.recognitionLanguages =
            ((OCRRecognitionPolicy.requestLanguageChoice ?? .load()).languages ?? []).map {
                Locale.Language(identifier: $0)
            }
        request.barcodeDetectionOptions.enabled = false
        if let regionOfInterest {
            request.regionOfInterest = NormalizedRect(normalizedRect: regionOfInterest)
        }
        let documents = try await request.perform(on: preparedImage)
        let observations = documents.flatMap(\.document.text.lines)
        let candidateLimit = includeRejectedAlternatives ? 10 : 1
        let parsed = observations.map { observation in
            let candidates = observation.topCandidates(candidateLimit)
            let rect = observation.boundingBox.cgRect
            return ParsedObservation(
                normalizedRect: rect,
                recognitionLanguages: observation.recognitionLanguages,
                candidates: candidates.map {
                    CandidateValue(text: $0.string, confidence: $0.confidence)
                },
                selectionGeometrySource: candidates.first.map {
                    OCRSelectionGeometrySource(candidate: $0, fallbackRect: rect)
                }
            )
        }
        return makeBatch(observations: parsed, image: image, direction: direction, includesEnglish: includesEnglish)
    }

    private func makeBatch(
        observations: [ParsedObservation], image: CGImage,
        direction: TranslationDirection = .japaneseToKorean, includesEnglish: Bool = false, minimumConfidence override: Float? = nil
    ) -> RecognitionBatch {
        var lines: [RecognizedLine] = []
        var debugItems: [OCRDebugItem] = []
        var missingCandidateCount = 0
        var confidenceRejected: [RejectedCandidate] = []
        let minimumConfidence = override ?? OCRRecognitionPolicy.requestConfidence ?? OCRRecognitionPolicy.minimumConfidence
        for observation in observations {
            let visionLanguages = observation.recognitionLanguages
            let languageIdentifiers = visionLanguages.compactMap {
                $0.languageCode?.identifier
            }
            guard let candidate = observation.candidates.first else {
                missingCandidateCount += 1
                debugItems.append(OCRDebugItem(
                    id: UUID(), status: .noCandidate, rawText: nil,
                    confidence: nil, recognitionLanguages: languageIdentifiers,
                    normalizedRect: observation.normalizedRect
                ))
                continue
            }
            let source = EnglishSentencePolicy.classify(candidate.text, direction: direction,
                enabled: includesEnglish, visionLanguages: visionLanguages)
            guard candidate.confidence >= minimumConfidence || source != .excluded else {
                confidenceRejected.append(RejectedCandidate(
                    text: candidate.text,
                    normalizedRect: observation.normalizedRect,
                    confidence: candidate.confidence,
                    alternatives: observation.candidates.dropFirst().map {
                        RejectedCandidate.Alternative(
                            text: $0.text, confidence: $0.confidence
                        )
                    }
                ))
                debugItems.append(OCRDebugItem(
                    id: UUID(), status: .lowConfidence, rawText: candidate.text,
                    confidence: candidate.confidence,
                    recognitionLanguages: languageIdentifiers,
                    normalizedRect: observation.normalizedRect
                ))
                continue
            }
            let isSourceLanguage = source != .excluded
            let lineID = UUID()
            let colors = isSourceLanguage
                ? ColorSampler.colors(in: image, normalizedRect: observation.normalizedRect)
                : (.lightBackground, .darkText)
            lines.append(RecognizedLine(
                id: lineID,
                sourceText: candidate.text,
                normalizedRect: observation.normalizedRect,
                confidence: candidate.confidence,
                background: colors.background,
                foreground: colors.foreground,
                selectionGeometrySource: observation.selectionGeometrySource
            ))
            // Vision hints retain their legacy confidence/color behavior, but the old
            // translation filter did not use those hints. Preserve that behavior while off.
            lines[lines.count - 1].translationSource = includesEnglish ? source
                : EnglishSentencePolicy.classify(candidate.text, direction:direction, enabled:false)
            debugItems.append(OCRDebugItem(
                id: lineID,
                status: isSourceLanguage ? .translationPending : .nonJapanese,
                rawText: candidate.text,
                confidence: candidate.confidence,
                recognitionLanguages: languageIdentifiers,
                normalizedRect: observation.normalizedRect
            ))
        }
        return RecognitionBatch(
            lines: lines,
            debugItems: debugItems,
            rawObservationCount: observations.count,
            missingCandidateCount: missingCandidateCount,
            confidenceRejected: confidenceRejected
        )
    }

    private func recognizedLanguages(for observation: VNRecognizedTextObservation) -> [Locale.Language] {
        guard #available(macOS 26.0, *) else { return [] }
        return RecognizedTextObservation(observation).recognitionLanguages
    }

}

final class OCRSelectionGeometrySource: @unchecked Sendable {
    private let text: String
    private let boundingBoxProvider: (Range<String.Index>) -> CGRect?
    private let fallbackRect: CGRect
    private let lock = NSLock()
    private var cached: [RecognizedTextFragment]?
    private var usesNativeFragments = false

    init(fragments: [RecognizedTextFragment]) {
        text = fragments.map(\.text).joined()
        fallbackRect = fragments.reduce(CGRect.null) { $0.union($1.normalizedRect) }
        boundingBoxProvider = { _ in nil }
        cached = fragments
        usesNativeFragments = true
    }

    init(candidate: VNRecognizedText, fallbackRect: CGRect) {
        text = candidate.string
        boundingBoxProvider = { range in
            (try? candidate.boundingBox(for: range))?.boundingBox
        }
        self.fallbackRect = fallbackRect
    }

    @available(macOS 15.0, *)
    init(candidate: RecognizedText, fallbackRect: CGRect) {
        text = candidate.string
        boundingBoxProvider = { range in
            candidate.boundingBox(for: range)?.boundingBox.cgRect
        }
        self.fallbackRect = fallbackRect
    }

    private init(text: String, fallbackRect: CGRect, provider: @escaping (Range<String.Index>) -> CGRect?) {
        self.text = text; self.fallbackRect = fallbackRect; self.boundingBoxProvider = provider
    }
    func mapped(to crop: CGRect, frameSize: CGSize) -> OCRSelectionGeometrySource {
        func convert(_ rect: CGRect) -> CGRect {
            CGRect(x:(crop.minX+rect.minX*crop.width)/frameSize.width,
                   y:(crop.minY+rect.minY*crop.height)/frameSize.height,
                   width:rect.width*crop.width/frameSize.width,height:rect.height*crop.height/frameSize.height)
        }
        if usesNativeFragments, let fragments = lock.withLock({ cached }) {
            return OCRSelectionGeometrySource(fragments: fragments.map { .init(text: $0.text, normalizedRect: convert($0.normalizedRect)) })
        }
        return OCRSelectionGeometrySource(text:text,fallbackRect:convert(fallbackRect),provider: { [self] range in
            boundingBoxProvider(range).map(convert)
        })
    }

    func fragments() -> [RecognizedTextFragment] {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        guard !text.isEmpty else { return [] }
        let characters = text.indices.map { index in
            (index, text.index(after: index), String(text[index]))
        }
        let count = CGFloat(characters.count)
        var fragments: [RecognizedTextFragment] = []
        fragments.reserveCapacity(characters.count)
        var start = 0
        while start < characters.count {
            let whitespace = characters[start].2.allSatisfy(\.isWhitespace)
            var end = start + 1
            while end < characters.count,
                  characters[end].2.allSatisfy(\.isWhitespace) == whitespace {
                end += 1
            }
            let range = characters[start].0..<characters[end - 1].1
            let runRect = boundingBoxProvider(range) ?? CGRect(
                x: fallbackRect.minX + fallbackRect.width * CGFloat(start) / count,
                y: fallbackRect.minY,
                width: fallbackRect.width * CGFloat(end - start) / count,
                height: fallbackRect.height
            )
            let characterWidth = runRect.width / CGFloat(end - start)
            for offset in start..<end {
                fragments.append(RecognizedTextFragment(
                    text: characters[offset].2,
                    normalizedRect: CGRect(
                        x: runRect.minX + CGFloat(offset - start) * characterWidth,
                        y: runRect.minY, width: characterWidth, height: runRect.height
                    )
                ))
            }
            start = end
        }
        cached = fragments
        return fragments
    }
}

enum ColorSampler {
    static func colors(in image: CGImage, normalizedRect: CGRect) -> (background: RGBAColor, foreground: RGBAColor) {
        let width = image.width
        let height = image.height
        let rect = CGRect(
            x: normalizedRect.minX * CGFloat(width),
            y: (1 - normalizedRect.maxY) * CGFloat(height),
            width: normalizedRect.width * CGFloat(width),
            height: normalizedRect.height * CGFloat(height)
        ).insetBy(dx: -3, dy: -3).integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard rect.width > 2, rect.height > 2, let crop = image.cropping(to: rect) else {
            return (.lightBackground, .darkText)
        }
        let sampleWidth = min(crop.width, 96)
        let sampleHeight = min(crop.height, 48)
        var bytes = [UInt8](repeating: 0, count: sampleWidth * sampleHeight * 4)
        guard let context = CGContext(
            data: &bytes, width: sampleWidth, height: sampleHeight, bitsPerComponent: 8,
            bytesPerRow: sampleWidth * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return (.lightBackground, .darkText) }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight))

        var red = 0, green = 0, blue = 0, count = 0
        for y in 0..<sampleHeight where y < 2 || y >= sampleHeight - 2 {
            for x in 0..<sampleWidth {
                let offset = (y * sampleWidth + x) * 4
                red += Int(bytes[offset]); green += Int(bytes[offset + 1]); blue += Int(bytes[offset + 2]); count += 1
            }
        }
        for y in 2..<(max(2, sampleHeight - 2)) {
            for x in [0, 1, max(0, sampleWidth - 2), max(0, sampleWidth - 1)] {
                let offset = (y * sampleWidth + x) * 4
                red += Int(bytes[offset]); green += Int(bytes[offset + 1]); blue += Int(bytes[offset + 2]); count += 1
            }
        }
        guard count > 0 else { return (.lightBackground, .darkText) }
        let r = CGFloat(red) / CGFloat(count * 255)
        let g = CGFloat(green) / CGFloat(count * 255)
        let b = CGFloat(blue) / CGFloat(count * 255)
        let background = RGBAColor(red: r, green: g, blue: b, alpha: 0.96)
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let foreground: RGBAColor = luminance > 0.52
            ? RGBAColor(red: 0.06, green: 0.06, blue: 0.06, alpha: 1)
            : RGBAColor(red: 0.96, green: 0.96, blue: 0.96, alpha: 1)
        return (background, foreground)
    }
}

/// Written before continuation delivery; the measured work includes worker-result delivery.
private final class OCRDiagnosticTiming: @unchecked Sendable {
    let queued = DispatchTime.now().uptimeNanoseconds
    var entered: UInt64 = 0
}
