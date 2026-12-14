import Foundation

/// Presets write the existing interval settings. Derive the menu selection
/// from all engines, including the inactive one, so any manual edit counts.
struct RefreshTiming: Equatable, Codable, Sendable {
    let fps: Int
    let axFull: Int
    let axPartial: Int
    let axSettle: Int
    let visionFull: Int
    let visionPartial: Int
    let yomiFull: Int
    let yomiPartial: Int
    // Only blobs saved before profile separation omit hybrid timing.
    var hybrid: HybridTiming? = .balanced
    var refinement: Int? = RefinementOCRPolicy.defaultDelayMilliseconds

    static let customKey = "capture.lastCustomTiming"

    static func load(from defaults: UserDefaults = .standard) -> Self {
        let policy = CapturePolicy.load(from: defaults, provider: .vision)
        return Self(fps: policy.targetFPS, axFull: policy.axRefreshIntervalMilliseconds,
                    axPartial: policy.axPartialIntervalMilliseconds, axSettle: policy.axSettleMilliseconds,
                    visionFull: policy.realtimeOCRIntervalMilliseconds,
                    visionPartial: OCRProviderSettings.partialInterval(provider: .vision, from: defaults),
                    yomiFull: OCRProviderSettings.load(provider: .yomi, from: defaults).minimumIntervalMilliseconds,
                    yomiPartial: OCRProviderSettings.partialInterval(provider: .yomi, from: defaults),
                    hybrid: .load(from: defaults), refinement: RefinementOCRPolicy.load(from: defaults).delayMilliseconds)
    }

    static func savedCustom(in defaults: UserDefaults = .standard) -> Self? {
        guard let data = defaults.data(forKey: customKey),
              var saved = try? PropertyListDecoder().decode(Self.self, from: data),
              CapturePolicy.targetFPSRange.contains(saved.fps), saved.hybrid?.valid != false,
              [saved.axFull, saved.visionFull, saved.yomiFull].allSatisfy(CapturePolicy.refreshIntervalMillisecondsRange.contains),
              [saved.axPartial, saved.visionPartial, saved.yomiPartial, saved.axSettle].allSatisfy((0...2000).contains)
        else { return nil }
        if saved.hybrid == nil {
            saved.hybrid = HybridTiming(full: saved.visionFull, partial: saved.visionPartial,
                previewFull: saved.yomiFull, previewPartial: saved.yomiPartial,
                previewFloor: 250, localDelay: 190, motionDelay: 320)
        }
        if saved.refinement == nil { saved.refinement = RefinementOCRPolicy.defaultDelayMilliseconds }
        guard let delay = saved.refinement, RefinementOCRPolicy.delayMillisecondsRange.contains(delay) else { return nil }
        return saved
    }

    var preset: RefreshPreset {
        RefreshPreset.allCases.first { $0.timing == self } ?? .custom
    }

    func save(to defaults: UserDefaults) {
        hybrid?.save(to: defaults)
        defaults.set(refinement, forKey: RefinementOCRPolicy.delayMillisecondsKey)
        defaults.set(fps, forKey: CapturePolicy.targetFPSKey)
        defaults.set(axFull, forKey: CapturePolicy.axRefreshIntervalMillisecondsKey)
        defaults.set(axPartial, forKey: AXPartialPreference.intervalKey)
        defaults.set(axSettle, forKey: CapturePolicy.axSettleMillisecondsKey)
        defaults.set(visionFull, forKey: OCRProviderSettings.intervalKey(for: .vision))
        defaults.set(visionPartial, forKey: OCRProviderSettings.visionPartialIntervalKey)
        defaults.set(yomiFull, forKey: OCRProviderSettings.intervalKey(for: .yomi))
        defaults.set(yomiPartial, forKey: OCRProviderSettings.partialIntervalKey)
    }
}

enum RefreshPreset: CaseIterable {
    case efficient, balanced, responsive, custom

    var title: String {
        switch self {
        case .efficient: L10n.text("CPU 절약")
        case .balanced: L10n.text("균형")
        case .responsive: L10n.text("반응 속도 우선")
        case .custom: L10n.text("사용자 지정")
        }
    }

    var timing: RefreshTiming? {
        switch self {
        case .efficient:
            .init(fps: 6, axFull: 500, axPartial: 150, axSettle: 500,
                  visionFull: 500, visionPartial: 150, yomiFull: 500, yomiPartial: 150, hybrid: .efficient, refinement: 650)
        case .balanced:
            .init(fps: AppDefaults.captureTargetFPS, axFull: AppDefaults.axRefreshIntervalMilliseconds,
                  axPartial: AXPartialPreference.defaultIntervalMilliseconds, axSettle: CapturePolicy.defaultAXSettleMilliseconds,
                  visionFull: AppDefaults.realtimeOCRIntervalMilliseconds,
                  visionPartial: OCRProviderSettings.defaultVisionPartialIntervalMilliseconds,
                  yomiFull: OCRProviderSettings.defaultYomiIntervalMilliseconds,
                  yomiPartial: OCRProviderSettings.defaultPartialIntervalMilliseconds)
        case .responsive:
            .init(fps: 20, axFull: 150, axPartial: 33, axSettle: 100,
                  visionFull: 200, visionPartial: 33, yomiFull: 150, yomiPartial: 33, hybrid: .responsive, refinement: 250)
        case .custom: nil
        }
    }

    func apply(to defaults: UserDefaults = .standard) {
        let current = RefreshTiming.load(from: defaults)
        guard current.preset != self else { return }
        guard let timing else {
            RefreshTiming.savedCustom(in: defaults)?.save(to: defaults)
            return
        }
        if current.preset == .custom, let data = try? PropertyListEncoder().encode(current) {
            defaults.set(data, forKey: RefreshTiming.customKey)
        }
        timing.save(to: defaults)
    }
}

extension ChangeSensitivity {
    var title: String {
        switch self {
        case .low: L10n.text("낮음")
        case .normal: L10n.text("보통")
        case .high: L10n.text("높음")
        }
    }
}
