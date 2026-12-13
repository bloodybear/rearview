import AppKit
import XCTest
@testable import Rearview

final class RefreshTimingTests: XCTestCase {
    @MainActor func testCaptureMenusFitAllDisplayLanguages() {
        let defaults = UserDefaults.standard
        let original = defaults.object(forKey: AppDisplayLanguage.defaultsKey)
        defer { defaults.set(original, forKey: AppDisplayLanguage.defaultsKey) }
        for language in AppDisplayLanguage.allCases {
            language.save()
            let window = SettingsWindowController()
            defer { window.close() }
            let errors = window.layoutContractViolationsForSelfTest()
            XCTAssertTrue(errors.isEmpty, "\(language) \(errors)")
            let choices = RefreshPreset.allCases.map(\.title) + ChangeSensitivity.allCases.map(\.title)
            XCTAssertEqual(Set(choices).count, choices.count)
            if language != .korean {
                for label in choices + [L10n.text("갱신 성능"), L10n.text("변화 감지 민감도")] {
                    XCTAssertFalse(label.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) }, label)
                }
            }
        }
    }

    func testPresetsRespectIndependentPreferencesAndRestoreBothProviders() throws {
        let name = "RefreshTiming.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(RefreshTiming.load(from: defaults).preset, .balanced)
        XCTAssertEqual(ChangeSensitivity.load(from: defaults), .normal)
        defaults.set("invalid", forKey: ChangeSensitivity.key)
        XCTAssertEqual(ChangeSensitivity.load(from: defaults), .normal)
        defaults.set(ChangeSensitivity.low.rawValue, forKey: ChangeSensitivity.key)
        defaults.set(false, forKey: AXPartialPreference.key)
        defaults.set(false, forKey: OCRPartialPreference.key)
        defaults.set(true, forKey: AXScrollPreference.key)
        defaults.set(true, forKey: OCRScrollPreference.key)
        OCRProviderChoice.hybrid.save(to: defaults)
        defaults.set(812, forKey: OCRProviderSettings.intervalKey(for: .vision))
        defaults.set(374, forKey: OCRProviderSettings.intervalKey(for: .yomi))
        defaults.set(0, forKey: OCRProviderSettings.visionPartialIntervalKey)
        defaults.set(138, forKey: OCRProviderSettings.partialIntervalKey)
        defaults.set(18, forKey: CapturePolicy.targetFPSKey)
        let original = RefreshTiming.load(from: defaults)
        XCTAssertEqual(original.preset, .custom)
        for preset in RefreshPreset.allCases {
            preset.apply(to: defaults)
            let current = RefreshTiming.load(from: defaults)
            XCTAssertEqual(current, preset.timing ?? original)
            XCTAssertEqual(current.preset, preset)
            XCTAssertEqual(ChangeSensitivity.load(from: defaults), .low)
            XCTAssertEqual(OCRProviderChoice.load(from: defaults), .hybrid)
            XCTAssertFalse(AXPartialPreference.enabled(in: defaults))
            XCTAssertFalse(OCRPartialPreference.enabled(in: defaults))
            XCTAssertFalse(AXScrollPreference.enabled(in: defaults))
            XCTAssertFalse(OCRScrollPreference.enabled(in: defaults))
            XCTAssertTrue(AXScrollPreference.load(from: defaults))
            XCTAssertTrue(OCRScrollPreference.load(from: defaults))
        }
        XCTAssertEqual(RefreshTiming.load(from: defaults), original)
        AppSettings.reset(to: defaults)
        XCTAssertNil(RefreshTiming.savedCustom(in: defaults))
        XCTAssertEqual(RefreshTiming.load(from: defaults).preset, .balanced)
        XCTAssertEqual(ChangeSensitivity.load(from: defaults), .normal)
    }

    @MainActor func testControlsReflectManualChangesAndPublishOnePolicy() throws {
        let defaults = UserDefaults.standard
        let keys = [ChangeSensitivity.key, RefreshTiming.customKey, CapturePolicy.targetFPSKey,
                    CapturePolicy.axRefreshIntervalMillisecondsKey, AXPartialPreference.intervalKey,
                    CapturePolicy.axSettleMillisecondsKey, OCRProviderSettings.visionPartialIntervalKey,
                    OCRProviderSettings.partialIntervalKey, OCRProviderSettings.intervalKey(for: .vision),
                    OCRProviderSettings.intervalKey(for: .yomi)]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key,value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        keys.forEach { defaults.removeObject(forKey: $0) }
        let window = SettingsWindowController()
        defer { window.close() }
        let root = try XCTUnwrap(window.window?.contentView)
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        try XCTUnwrap(views(root).compactMap { $0 as? NSButton }.first { $0.title == L10n.text("캡처") }).performClick(nil)
        func popup(_ name: String) throws -> NSPopUpButton {
            try XCTUnwrap(views(root).compactMap { $0 as? NSPopUpButton }.first { $0.action.map(NSStringFromSelector) == name })
        }
        let preset = try popup("refreshPresetChanged:")
        let sensitivity = try popup("sensitivityChanged:")
        XCTAssertEqual(preset.titleOfSelectedItem, RefreshPreset.balanced.title)
        XCTAssertFalse(try XCTUnwrap(preset.item(withTitle: RefreshPreset.custom.title)).isEnabled)
        var updates = [CapturePolicy]()
        window.onCapturePolicyChange = { updates.append($0) }
        sensitivity.selectItem(withTitle: ChangeSensitivity.high.title)
        XCTAssertTrue(sensitivity.sendAction(try XCTUnwrap(sensitivity.action), to: sensitivity.target))
        XCTAssertEqual(updates.last?.sensitivity, .high)
        XCTAssertEqual(preset.titleOfSelectedItem, RefreshPreset.balanced.title)
        let fps = try XCTUnwrap(views(root).compactMap { $0 as? NSTextField }.first {
            $0.isEditable && $0.action.map(NSStringFromSelector) == "capturePolicyChanged:"
        })
        fps.integerValue = 19
        XCTAssertTrue(fps.sendAction(try XCTUnwrap(fps.action), to: fps.target))
        XCTAssertEqual(preset.titleOfSelectedItem, RefreshPreset.custom.title)
        for selection in [RefreshPreset.efficient, .responsive, .custom] {
            preset.selectItem(withTitle: selection.title)
            let count = updates.count
            XCTAssertTrue(preset.sendAction(try XCTUnwrap(preset.action), to: preset.target))
            XCTAssertEqual(updates.count, count+1)
            XCTAssertEqual(updates.last, CapturePolicy.load())
            XCTAssertEqual(updates.last?.sensitivity, .high)
            XCTAssertEqual(fps.integerValue, selection.timing?.fps ?? 19)
        }
        XCTAssertTrue(window.layoutContractViolationsForSelfTest().isEmpty)
    }
}
