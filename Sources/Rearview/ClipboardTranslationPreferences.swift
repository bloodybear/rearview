import Foundation

struct ClipboardTranslationOptions: Codable, Equatable, Sendable {
    var direction = AppDefaults.translationDirection
    var includesEnglish = AppDefaults.translateEnglish
    var protectsNonSourceText = AppDefaults.protectNonSourceText
}

struct ClipboardWindowPreferences: Codable, Equatable, Sendable {
    enum Zoom: String, Codable, CaseIterable {
        case fixed, fit, session, remember
    }
    enum Size: String, Codable, CaseIterable {
        case content, session, remember
    }

    static let percentRange = 5...1600
    var zoom = Zoom.fixed
    var percent = 100
    var size = Size.content
}

struct ClipboardOCRPreferences: Codable, Equatable, Sendable {
    struct Profile: Codable, Equatable {
        var fontPercent: Int
        var confidence = OCRRecognitionPolicy.defaultMinimumConfidence

        init(_ provider: OCRProvider) {
            fontPercent = OCRFontCorrection.defaultPercent(provider)
        }

        init(_ profile: OCRProfile, from defaults: UserDefaults) {
            fontPercent = profile.font(in: defaults)
            confidence = profile.confidence(in: defaults)
        }
    }

    /// Only the editable Vision parameters are persisted. Use OCRSettings for
    /// validation and for the engine, revision and recognition level.
    struct VisionPass: Codable, Equatable {
        var minimumTextHeight: Float
        var imageScale: Float
        var usesLanguageCorrection: Bool
        var automaticallyDetectsLanguage: Bool

        init(_ settings: OCRSettings) {
            minimumTextHeight = settings.minimumTextHeight
            imageScale = settings.imageScale
            usesLanguageCorrection = settings.usesLanguageCorrection
            automaticallyDetectsLanguage = settings.automaticallyDetectsLanguage
        }

        var settings: OCRSettings {
            OCRSettings(minimumTextHeight: minimumTextHeight, usesLanguageCorrection: usesLanguageCorrection,
                        automaticallyDetectsLanguage: automaticallyDetectsLanguage, imageScale: imageScale)
        }
    }

    var provider = OCRProvider.vision
    var vision = Profile(.vision)
    var yomi = Profile(.yomi)
    var language = OCRRecognitionLanguageChoice.defaultChoice
    var strategy = RefinementOCRPolicy.defaultManualStrategy
    var alwaysRefine = AppDefaults.refinementAlwaysRuns
    var threshold = RefinementOCRPolicy.defaultConfidenceThreshold
    var delay = RefinementOCRPolicy.defaultDelayMilliseconds
    var realtime = VisionPass(.defaultProfile(for: .realtime))
    var refinement = VisionPass(.defaultProfile(for: .refinement))

    var active: Profile {
        get { provider == .vision ? vision : yomi }
        set {
            if provider == .vision { vision = newValue }
            else { yomi = newValue }
        }
    }

    fileprivate mutating func normalize() {
        vision.fontPercent = min(150, max(50, vision.fontPercent))
        yomi.fontPercent = min(150, max(50, yomi.fontPercent))
        vision.confidence = OCRRecognitionPolicy.clamp(vision.confidence)
        yomi.confidence = OCRRecognitionPolicy.clamp(yomi.confidence)
        realtime = VisionPass(realtime.settings)
        refinement = VisionPass(refinement.settings)
        let policy = RefinementOCRPolicy(confidenceThreshold: threshold, delayMilliseconds: delay)
        threshold = policy.confidenceThreshold
        delay = policy.delayMilliseconds
    }
}

struct ClipboardTranslationPreferences: Codable, Equatable, Sendable {
    private static let key = "clipboard.translation.settings.v1"
    static let scaleKey = "clipboard.translation.lastScale"
    static let sizeKey = "clipboard.translation.lastSize"
    static let resetKeys = [key, scaleKey, sizeKey]

    var options = ClipboardTranslationOptions()
    var style = AppDefaults.mirrorUpdateStyle
    var opacity: CGFloat?
    var window = ClipboardWindowPreferences()
    var ocr = ClipboardOCRPreferences()

    mutating func normalize() {
        opacity = opacity.map(MirrorBackgroundOpacity.clamp)
        let range = ClipboardWindowPreferences.percentRange
        window.percent = min(range.upperBound, max(range.lowerBound, window.percent))
        ocr.normalize()
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key),
              var value = try? PropertyListDecoder().decode(Self.self, from: data) else { return Self() }
        value.normalize()
        return value
    }

    func save(to defaults: UserDefaults = .standard) {
        guard let data = try? PropertyListEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key)
    }

    /// Snapshot the former shared preferences once, before the user can change
    /// either session. The presence of the saved settings also marks migration.
    static func migrate(in defaults: UserDefaults, upgrading: Bool) {
        guard defaults.object(forKey: key) == nil else { return }
        var value = Self()
        value.options.direction = .load(from: defaults)
        value.options.includesEnglish = EnglishTranslationPreference.load(from: defaults)
        value.options.protectsNonSourceText = TranslationTextProtection.load(from: defaults)
        value.style = .load(from: defaults)
        if defaults.object(forKey: MirrorBackgroundOpacity.defaultsKey) != nil {
            value.opacity = MirrorBackgroundOpacity.load(from: defaults)
        }

        let choice = OCRProviderChoice.load(from: defaults)
        // Hybrid clipboard jobs previously ran only the fast Vision pass.
        let hybrid = upgrading && choice == .hybrid
        let vision = hybrid ? OCRProfile.confirmation : .standalone(.vision)
        value.ocr.provider = choice.provider
        value.ocr.vision = .init(vision, from: defaults)
        value.ocr.yomi = .init(.standalone(.yomi), from: defaults)
        value.ocr.language = vision.language(in: defaults)
        let policy = RefinementOCRPolicy.load(from: defaults)
        value.ocr.strategy = hybrid ? .realtimeImmediately : policy.manualStrategy
        value.ocr.alwaysRefine = policy.alwaysRun
        value.ocr.threshold = policy.confidenceThreshold
        value.ocr.delay = policy.delayMilliseconds
        value.ocr.realtime = .init(.load(mode: .realtime, from: defaults))
        value.ocr.refinement = .init(.load(mode: .refinement, from: defaults))
        value.save(to: defaults)
    }
}
