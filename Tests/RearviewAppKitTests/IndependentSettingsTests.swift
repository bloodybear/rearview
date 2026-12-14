import AppKit
import XCTest
@testable import Rearview

@MainActor private func descendants(_ root: NSView) -> [NSView] {
    [root] + root.subviews.flatMap { descendants($0) }
}

@MainActor func control<T: NSControl>(_ type: T.Type, _ key: String, in root: NSView) throws -> T {
    try XCTUnwrap(descendants(root).compactMap { $0 as? T }.first { $0.identifier?.rawValue == key }, key)
}

@MainActor func send(_ sender: NSControl) throws {
    XCTAssertTrue(sender.sendAction(try XCTUnwrap(sender.action), to: sender.target))
}

@MainActor func openPage(_ title: String, in root: NSView) throws {
    let button = try XCTUnwrap(descendants(root).compactMap { $0 as? NSButton }.first { $0.title == L10n.text(title) }, title)
    try send(button)
    root.layoutSubtreeIfNeeded()
}

@MainActor func revealTiming(_ root: NSView) throws {
    try openPage("갱신 및 성능", in: root)
    let button = try control(NSButton.self, "performance.advanced", in: root)
    button.state = .on
    try send(button)
    root.layoutSubtreeIfNeeded()
}

final class IndependentSettingsTests: XCTestCase {
    func testRecommendedDefaultsAndExplicitEngineChoices() throws {
        let name = "Recommended.\(UUID())"
        let d = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { d.removePersistentDomain(forName: name) }

        func checkDefaults() {
            XCTAssertEqual(OCRProviderChoice.load(from: d), .hybrid)
            XCTAssertEqual(MirrorUpdateStyle.load(from: d), .progressive)
            XCTAssertEqual(RefreshTiming.load(from: d).preset, .balanced)
            XCTAssertEqual(ChangeSensitivity.load(from: d), .normal)
            XCTAssertTrue(OCRPartialPreference.enabled(in: d))
            XCTAssertTrue(OCRScrollPreference.enabled(in: d))
            XCTAssertTrue(AXPartialPreference.enabled(in: d))
            XCTAssertTrue(AXScrollPreference.enabled(in: d))
            XCTAssertTrue(AXCoordinateCorrection.load(from: d))
        }

        checkDefaults()
        for choice in OCRProviderChoice.allCases {
            choice.save(to: d)
            OCRProfile.migrate(in: d)
            XCTAssertEqual(OCRProviderChoice.load(from: d), choice)
            AppSettings.reset(to: d)
            checkDefaults()
        }
    }

    func testLegacyValuesCopyOnlyOnceIncludingDisabledTogglesAndReset() throws {
        let name = "Legacy.\(UUID())"
        let d = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { d.removePersistentDomain(forName: name) }
        let v = OCRProfile(.vision), y = OCRProfile(.yomi)
        d.set(false, forKey: OCRProfile.oldPartial)
        d.set(false, forKey: OCRProfile.oldScroll)
        d.set(732, forKey: v.fullKey)
        d.set(37, forKey: y.partialKey)
        d.set(121, forKey: y.fontKey)
        d.set(0.33, forKey: v.confidenceKey)
        d.set(0.77, forKey: y.confidenceKey)
        d.set("japaneseFirst", forKey: v.languageKey)
        d.set(2.1, forKey: "ocr.\(OCRMode.realtime.rawValue).imageScale")
        MirrorUpdateStyle.atomic.save(to: d)
        OCRProviderChoice.hybrid.save(to: d)
        OCRProfile.migrate(in: d)
        XCTAssertEqual(MirrorUpdateStyle.load(from: d), .atomic)
        XCTAssertEqual(OCRSettings.load(mode: .realtime, from: d).imageScale, 2.1)
        XCTAssertEqual(CapturePolicy.load(from: d).realtimeOCRIntervalMilliseconds, 732)
        XCTAssertEqual(OCRProfile.preview.partial(in: d), 37)
        XCTAssertEqual(OCRProfile.preview.font(in: d), 121)
        XCTAssertEqual(OCRProfile.confirmation.language(in: d), .japaneseFirst)
        for choice in OCRProviderChoice.allCases {
            XCTAssertFalse(OCRProfile(choice).partialEnabled(in: d))
            XCTAssertFalse(OCRProfile(choice).scrollSelected(in: d))
        }
        d.set(183, forKey: v.fullKey)
        d.set(44, forKey: y.partialKey)
        d.set(0.97, forKey: y.confidenceKey)
        d.set(0.91, forKey: v.confidenceKey)
        d.set(true, forKey: OCRProfile.confirmation.partialEnabledKey)
        d.set(true, forKey: OCRProfile.confirmation.scrollEnabledKey)
        OCRProfile.migrate(in: d)
        XCTAssertEqual(OCRProfile.confirmation.full(in: d), 732)
        XCTAssertEqual(OCRProfile.preview.partial(in: d), 37)
        XCTAssertTrue(OCRScrollPreference.enabled(in: d))
        XCTAssertFalse(v.partialEnabled(in: d))
        XCTAssertFalse(y.scrollSelected(in: d))
        for (profile, confidence) in [(OCRProfile.confirmation, Float(0.33)), (.preview, Float(0.77))] {
            let request = OCRRequestContext(profile: profile, defaults: d)
            XCTAssertEqual(request.minimumConfidence, confidence)
            XCTAssertEqual(request.choice, .hybrid)
            XCTAssertEqual(request.provider, profile.provider)
            let standalone = OCRRequestContext(profile: .standalone(profile.provider), defaults: d)
            XCTAssertNotEqual(standalone.cacheIdentity, request.cacheIdentity)
        }
        CapturePolicy(realtimeOCRIntervalMilliseconds: 428).save(to: d)
        XCTAssertEqual(OCRProfile.confirmation.full(in: d), 428)
        XCTAssertEqual(v.full(in: d), 183)
        AppSettings.reset(to: d)
        d.set(850, forKey: v.fullKey)
        OCRProfile.migrate(in: d)
        XCTAssertEqual(OCRProfile.confirmation.full(in: d), 500)
        d.removeObject(forKey: v.fullKey)
        XCTAssertEqual(MirrorUpdateStyle.load(from: d), .progressive)
        XCTAssertEqual(RefreshTiming.load(from: d).preset, .balanced)
        XCTAssertEqual(HybridTiming.load(from: d), .balanced)
        XCTAssertEqual(OCRProfile.preview.font(in: d), OCRFontCorrection.defaultPercent(.yomi))
        XCTAssertTrue(OCRScrollPreference.enabled(in: d))
    }

    func testCustomAndLegacyIntervalsRoundTrip() throws {
        let name = "Custom.\(UUID())"
        let d = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { d.removePersistentDomain(forName: name) }
        let legacy = ["fps": 16, "axFull": 701, "axPartial": 0, "axSettle": 350, "visionFull": 530,
                      "visionPartial": 67, "yomiFull": 370, "yomiPartial": 99]
        d.set(try PropertyListEncoder().encode(legacy), forKey: RefreshTiming.customKey)
        RefreshPreset.custom.apply(to: d)
        XCTAssertEqual(HybridTiming.load(from: d).full, 530)
        XCTAssertEqual(HybridTiming.load(from: d).previewPartial, 99)
        d.set(275, forKey: HybridTiming.motionKey)
        d.set(620, forKey: RefinementOCRPolicy.delayMillisecondsKey)
        let saved = RefreshTiming.load(from: d)
        for preset in [RefreshPreset.responsive, .balanced, .efficient] {
            preset.apply(to: d)
            XCTAssertEqual(RefreshTiming.load(from: d), preset.timing)
            XCTAssertEqual(HybridTiming.load(from: d), preset.timing?.hybrid)
        }
        RefreshPreset.custom.apply(to: d)
        XCTAssertEqual(RefreshTiming.load(from: d), saved)
    }

    @MainActor func testRegionModifiersAvailableWithAlwaysActiveAndPassThrough() throws {
        let d = UserDefaults.standard
        let keys = [RegionInteractionPreference.modeKey, RegionInteractionPreference.modifiersKey, OverlayIgnoresMouseEvents.defaultsKey]
        let saved = keys.map { d.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { d.set(value, forKey: key) } }
        let window = SettingsWindowController()
        defer { window.close() }
        let root = try XCTUnwrap(window.window?.contentView)
        try openPage("영역 및 조작", in: root)
        let option = try XCTUnwrap(descendants(root).compactMap { $0 as? NSButton }.first { $0.title == "⌥ Option" })
        for requires in [true, false] {
            for pass in [true, false] {
                d.set(requires, forKey: RegionInteractionPreference.modeKey)
                d.set(Int(NSEvent.ModifierFlags.option.rawValue), forKey: RegionInteractionPreference.modifiersKey)
                OverlayIgnoresMouseEvents.save(pass)
                window.refresh()
                XCTAssertEqual(option.isEnabled, requires || pass)
                for flags in [NSEvent.ModifierFlags.option, []] {
                    XCTAssertEqual(overlayAcceptsMouseEvents(selectionModeEnabled: false, ignoresMouseEvents: pass,
                        modifiersMatch: RegionInteractionPreference.matches(flags)), !pass || flags == .option)
                }
            }
        }
    }

    @MainActor func testIndependentControlsAndPerformanceReset() throws {
        let d = UserDefaults.standard
        let keys = Array(Set(AppSettings.defaultsKeys))
        let saved = keys.map { d.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { d.set(value, forKey: key) } }
        let settings = SettingsWindowController()
        defer { settings.close() }
        let root = try XCTUnwrap(settings.window?.contentView)
        try openPage("번역 및 인식", in: root)
        for (i, choice) in OCRProviderChoice.allCases.enumerated() {
            settings.ocrProviderPopup.selectItem(at: i)
            try send(settings.ocrProviderPopup)
            XCTAssertEqual(OCRProviderChoice.load(), choice)
            settings.fontCorrectionField.integerValue = 88 + i
            try send(settings.fontCorrectionField)
            settings.ocrFilterConfidenceField.doubleValue = 0.12 + Double(i) * 0.1
            try send(settings.ocrFilterConfidenceField)
            if choice != .yomi {
                settings.recognitionLanguagesPopup.selectItem(at: i)
                try send(settings.recognitionLanguagesPopup)
                settings.ocrScaleFields[.realtime]?.stringValue = i == 0 ? "1.2" : "1.7"
                try send(try XCTUnwrap(settings.ocrScaleFields[.realtime]))
            }
        }
        settings.previewFont.integerValue = 144
        try send(settings.previewFont)
        settings.previewConfidence.doubleValue = 0.67
        try send(settings.previewConfidence)
        XCTAssertEqual(OCRProfile.preview.font(), 144)
        XCTAssertEqual(OCRProfile.preview.confidence(), 0.67)
        for (i, choice) in OCRProviderChoice.allCases.enumerated() {
            settings.ocrProviderPopup.selectItem(at: i)
            try send(settings.ocrProviderPopup)
            XCTAssertEqual(settings.fontCorrectionField.integerValue, 88 + i)
            XCTAssertEqual(OCRRecognitionPolicy.load(), 0.12 + Float(i) * 0.1, accuracy: 0.001)
            if choice != .yomi {
                XCTAssertEqual(OCRRecognitionLanguageChoice.load(), OCRRecognitionLanguageChoice.allCases[i])
                XCTAssertEqual(OCRSettings.load(mode: .realtime).imageScale, i == 0 ? 1.2 : 1.7)
            }
        }
        MirrorUpdateStyle.atomic.save()
        try revealTiming(root)
        let toggle = try control(NSSwitch.self, OCRProfile.preview.partialEnabledKey, in: root)
        toggle.state = .off
        try send(toggle)
        XCTAssertFalse(try control(NSTextField.self, OCRProfile.preview.partialKey, in: root).isEnabled)
        XCTAssertFalse(try control(NSTextField.self, OCRProfile.confirmation.partialKey, in: root).isEnabled)
        let delay = try control(NSTextField.self, HybridTiming.localKey, in: root)
        delay.integerValue = 1700
        try send(delay)
        try openPage("성능 기본값 복원", in: root)
        XCTAssertEqual(RefreshTiming.load().preset, .balanced)
        XCTAssertTrue(OCRPartialPreference.enabled())
        XCTAssertEqual(MirrorUpdateStyle.load(), .atomic)
        XCTAssertEqual(OCRProviderChoice.load(), .hybrid)
        XCTAssertEqual(OCRProfile.preview.font(), 144)
        XCTAssertEqual(RefreshTiming.savedCustom()?.hybrid?.localDelay, 1700)
    }

    @MainActor func testPagesAndExpandedLayouts() throws {
        let d = UserDefaults.standard
        let keys = [AppDisplayLanguage.defaultsKey, OCRProvider.defaultsKey]
        let saved = keys.map { d.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { d.set(value, forKey: key) } }
        for language in AppDisplayLanguage.allCases {
            language.save()
            OCRProviderChoice.hybrid.save()
            let controller = SettingsWindowController()
            defer { controller.close() }
            let window = try XCTUnwrap(controller.window)
            let root = try XCTUnwrap(window.contentView)
            window.setContentSize(CGSize(width: 900, height: 600))
            func check(_ page: String) throws {
                root.layoutSubtreeIfNeeded()
                let scroll = try XCTUnwrap(descendants(root).compactMap { $0 as? NSScrollView }.first)
                let document = try XCTUnwrap(scroll.documentView)
                document.layoutSubtreeIfNeeded()
                for view in descendants(document) where !view.isHiddenOrHasHiddenAncestor {
                    if view is NSControl || view is NSGridView {
                        let frame = view.convert(view.bounds, to: document)
                        XCTAssertLessThanOrEqual(frame.maxX, document.bounds.width+1, "\(language) \(page) \(view)")
                        XCTAssertGreaterThanOrEqual(frame.minX, -1, "\(language) \(page) \(view)")
                    }
                    if language != .korean, let field = view as? NSTextField, !field.isEditable {
                        let text = field.stringValue
                        XCTAssertFalse(text.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) }, text)
                    }
                }
                if let path = ProcessInfo.processInfo.environment["REARVIEW_SETTINGS_SCREENSHOTS"],
                   let image = document.bitmapImageRepForCachingDisplay(in: document.bounds) {
                    document.cacheDisplay(in: document.bounds, to: image)
                    try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path).appendingPathComponent("\(language.rawValue)-\(page).png"))
                }
            }
            try openPage("클립보드 번역", in: root)
            try check("clipboard")
            let advanced = try control(NSButton.self, "clipboard.advanced", in: root)
            advanced.state = .on
            try send(advanced)
            for provider in OCRProvider.allCases {
                var prefs = ClipboardTranslationPreferences()
                prefs.ocr.provider = provider
                prefs.ocr.strategy = .realtimeThenRefinement
                controller.clipboardSettings.refresh(prefs)
                try check("clipboard-\(provider.rawValue)")
            }
            for page in ["일반", "화면 표시", "영역 및 조작", "단축키", "갱신 및 성능", "번역 및 인식"] {
                try openPage(page, in: root)
                try check(page)
            }
            let disclosure = try XCTUnwrap(descendants(root).compactMap { $0 as? NSButton }.first { $0.title == L10n.text("고급 OCR") })
            disclosure.state = .on
            try send(disclosure)
            for choice in OCRProviderChoice.allCases {
                choice.save()
                controller.refresh()
                try check(choice.rawValue)
            }
            try revealTiming(root)
            try check("timing")
            XCTAssertTrue(controller.layoutContractViolationsForSelfTest().isEmpty)
        }
    }
}
