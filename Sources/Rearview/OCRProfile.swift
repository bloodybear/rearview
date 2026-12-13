import Foundation

/// A choice owns settings; the provider identifies the implementation used for one pass.
/// Preserve standalone keys so existing preferences and saved diagnostics remain valid.
struct OCRProfile: Sendable, Equatable {
    let choice: OCRProviderChoice
    let provider: OCRProvider

    init(_ choice: OCRProviderChoice, stage: OCRProvider? = nil) {
        self.choice = choice
        provider = choice == .hybrid ? (stage ?? .vision) : choice.provider
    }

    static func active(in defaults: UserDefaults = .standard) -> Self {
        Self(.load(from: defaults))
    }

    static let preview = Self(.hybrid, stage: .yomi)
    static let confirmation = Self(.hybrid)
    static func standalone(_ provider: OCRProvider) -> Self {
        Self(provider == .vision ? .vision : .yomi)
    }

    func key(_ original: String) -> String {
        choice == .hybrid ? "hybrid." + original : original
    }

    var fullKey: String { key(OCRProviderSettings.intervalKey(for: provider)) }
    var partialKey: String { key(OCRProviderSettings.partialIntervalKey(for: provider)) }
    var confidenceKey: String { key(OCRRecognitionPolicy.key(for: provider)) }
    var fontKey: String { key(OCRFontCorrection.key(provider)) }
    var languageKey: String { key(OCRRecognitionLanguageChoice.defaultsKey) }
    var partialEnabledKey: String { "ocr.\(choice.rawValue).partialUpdates.enabled" }
    var scrollEnabledKey: String { "ocr.\(choice.rawValue).scrollUpdates.enabled" }

    func full(in defaults: UserDefaults = .standard) -> Int {
        let fallback = provider == .vision ? AppDefaults.realtimeOCRIntervalMilliseconds : OCRProviderSettings.defaultYomiIntervalMilliseconds
        return defaults.object(forKey: fullKey) == nil ? fallback : min(2000, max(100, defaults.integer(forKey: fullKey)))
    }

    func partial(in defaults: UserDefaults = .standard) -> Int {
        let fallback = provider == .vision ? OCRProviderSettings.defaultVisionPartialIntervalMilliseconds : OCRProviderSettings.defaultPartialIntervalMilliseconds
        return defaults.object(forKey: partialKey) == nil ? fallback : min(2000, max(0, defaults.integer(forKey: partialKey)))
    }

    func confidence(in defaults: UserDefaults = .standard) -> Float {
        defaults.object(forKey: confidenceKey) == nil ? OCRRecognitionPolicy.defaultMinimumConfidence :
            OCRRecognitionPolicy.clamp(defaults.float(forKey: confidenceKey))
    }

    func language(in defaults: UserDefaults = .standard) -> OCRRecognitionLanguageChoice {
        OCRRecognitionLanguageChoice(rawValue: defaults.string(forKey: languageKey) ?? "") ?? .defaultChoice
    }

    func font(in defaults: UserDefaults = .standard) -> Int {
        guard let number = defaults.object(forKey: fontKey) as? NSNumber,
              number.doubleValue.isFinite else { return OCRFontCorrection.defaultPercent(provider) }
        return min(150, max(50, number.intValue))
    }

    func partialEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: partialEnabledKey) == nil || defaults.bool(forKey: partialEnabledKey)
    }

    func scrollSelected(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: scrollEnabledKey) == nil || defaults.bool(forKey: scrollEnabledKey)
    }

    private static let migrated = "ocr.independentProfiles.v1"
    static let oldPartial = "ocr.partialUpdates.enabled"
    static let oldScroll = "ocr.scrollUpdates.enabled"
    private static let copies: [(String, String)] = {
        var pairs = OCRProviderChoice.allCases.flatMap { choice in
            [(oldPartial, Self(choice).partialEnabledKey), (oldScroll, Self(choice).scrollEnabledKey)]
        }
        for provider in OCRProvider.allCases {
            let original = standalone(provider)
            for source in [original.fullKey, original.partialKey, original.fontKey, original.confidenceKey] {
                pairs.append((source, confirmation.key(source)))
            }
        }
        let prefix = "ocr.\(OCRMode.realtime.rawValue)."
        let visionKeys = ["engine","level","minimumTextHeight","revision","languageCorrection","autoLanguage","imageScale"].map { prefix + $0 }
        for source in visionKeys + [OCRRecognitionLanguageChoice.defaultsKey] {
            pairs.append((source, confirmation.key(source)))
        }
        return pairs
    }()

    static var resetKeys: [String] {
        [oldPartial, oldScroll, migrated] + copies.map { $0.1 } + HybridTiming.keys
    }

    static func migrate(in defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: migrated) else { return }
        for (old, new) in copies where defaults.object(forKey: new) == nil {
            if let value = defaults.object(forKey: old) { defaults.set(value, forKey: new) }
        }
        defaults.set(true, forKey: migrated)
    }
}

struct HybridTiming: Codable, Equatable, Sendable {
    let full, partial, previewFull, previewPartial, previewFloor, localDelay, motionDelay: Int
    static let floorKey = "hybrid.previewFloor"
    static let localKey = "hybrid.localDelay"
    static let motionKey = "hybrid.motionDelay"
    static let keys = [floorKey, localKey, motionKey]
    static let balanced = Self(full: 500, partial: 50, previewFull: 250, previewPartial: 50,
                               previewFloor: 250, localDelay: 190, motionDelay: 320)
    static let responsive = Self(full: 200, partial: 33, previewFull: 150, previewPartial: 33,
                                 previewFloor: 150, localDelay: balanced.localDelay, motionDelay: balanced.motionDelay)
    static let efficient = Self(full: 500, partial: 150, previewFull: 500, previewPartial: 150,
                                previewFloor: 500, localDelay: 320, motionDelay: 500)

    static func load(from defaults: UserDefaults = .standard) -> Self {
        func read(_ key: String, _ fallback: Int, minimum: Int = 0) -> Int {
            guard defaults.object(forKey: key) != nil else { return fallback }
            return min(2000, max(minimum, defaults.integer(forKey: key)))
        }
        return Self(full: OCRProfile.confirmation.full(in: defaults), partial: OCRProfile.confirmation.partial(in: defaults),
                    previewFull: OCRProfile.preview.full(in: defaults), previewPartial: OCRProfile.preview.partial(in: defaults),
                    previewFloor: read(floorKey, balanced.previewFloor, minimum: 100),
                    localDelay: read(localKey, balanced.localDelay), motionDelay: read(motionKey, balanced.motionDelay))
    }

    var valid: Bool {
        [full, previewFull, previewFloor].allSatisfy((100...2000).contains) &&
        [partial, previewPartial, localDelay, motionDelay].allSatisfy((0...2000).contains)
    }

    func save(to defaults: UserDefaults) {
        defaults.set(full, forKey: OCRProfile.confirmation.fullKey)
        defaults.set(partial, forKey: OCRProfile.confirmation.partialKey)
        defaults.set(previewFull, forKey: OCRProfile.preview.fullKey)
        defaults.set(previewPartial, forKey: OCRProfile.preview.partialKey)
        defaults.set(previewFloor, forKey: Self.floorKey)
        defaults.set(localDelay, forKey: Self.localKey)
        defaults.set(motionDelay, forKey: Self.motionKey)
    }
}
