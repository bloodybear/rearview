#if DEBUG
import AppKit
import XCTest
@testable import Rearview

@MainActor final class OCRProviderSettingsTests: XCTestCase {
    func testPartialRefreshDefaultsUseUserSelectedIntervals() throws {
        let suite = "partial-refresh-defaults-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(OCRProviderSettings.partialInterval(provider: .vision, from: defaults), 50)
        XCTAssertEqual(OCRProviderSettings.partialInterval(provider: .yomi, from: defaults), 50)
        defaults.set(250, forKey: OCRProviderSettings.partialIntervalKey(for: .vision))
        defaults.set(350, forKey: OCRProviderSettings.partialIntervalKey(for: .yomi))
        XCTAssertEqual(OCRProviderSettings.partialInterval(provider: .vision, from: defaults), 250)
        XCTAssertEqual(OCRProviderSettings.partialInterval(provider: .yomi, from: defaults), 350)
    }

    func testSelectionPersistsAndRestoresWithoutChangingVisionProfile() throws {
        let before = UserDefaults.standard.object(forKey: OCRProvider.defaultsKey)
        defer { UserDefaults.standard.set(before, forKey: OCRProvider.defaultsKey) }
        OCRProvider.vision.save()
        let profile = OCRSettings.load(mode:.realtime)
        let controller = SettingsWindowController()
        func popups(_ view:NSView) -> [NSPopUpButton] {
            (view as? NSPopUpButton).map { [$0] } ?? view.subviews.flatMap(popups)
        }
        let root = try XCTUnwrap(controller.window?.contentView)
        func buttons(_ view:NSView) -> [NSButton] {
            (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons)
        }
        let category = try XCTUnwrap(buttons(root).first { $0.title == L10n.text("번역 및 인식") })
        category.performClick(nil)
        let popup = try XCTUnwrap(popups(root).first { $0.itemTitles == OCRProviderChoice.allCases.map(\.title) })
        XCTAssertEqual(popup.titleOfSelectedItem,"Vision")
        var selected: OCRProviderChoice?
        controller.onOCRProviderChange = { selected = $0 }
        popup.selectItem(at:1)
        XCTAssertTrue(popup.sendAction(popup.action!,to:popup.target))
        XCTAssertEqual(selected,.yomi)
        XCTAssertEqual(OCRProvider.load(),.yomi)
        XCTAssertEqual(OCRSettings.load(mode:.realtime),profile)
        let languages = try XCTUnwrap(popups(root).first { $0.itemTitles == OCRRecognitionLanguageChoice.allCases.map(\.title) })
        XCTAssertFalse(languages.isEnabled)
        XCTAssertEqual(popup.numberOfItems, 3)
        popup.selectItem(at: 2)
        XCTAssertTrue(popup.sendAction(popup.action!, to: popup.target))
        XCTAssertEqual(OCRProviderChoice.load(), .hybrid)
        XCTAssertEqual(OCRProvider.load(), .vision)
        XCTAssertEqual(selected, .hybrid)
        XCTAssertTrue(languages.isEnabled)
        XCTAssertEqual(OCRSettings.load(mode: .realtime), profile)
        XCTAssertTrue(controller.layoutContractViolationsForSelfTest().isEmpty)
        controller.refresh()
        XCTAssertEqual(popup.indexOfSelectedItem, 2)
        popup.selectItem(at:0)
        _ = popup.sendAction(popup.action!,to:popup.target)
        XCTAssertTrue(languages.isEnabled)
        popup.selectItem(at:1)
        _ = popup.sendAction(popup.action!,to:popup.target)
        controller.refresh()
        XCTAssertEqual(popup.titleOfSelectedItem,"Yomi")
        root.layoutSubtreeIfNeeded()
        popup.scrollToVisible(popup.bounds.insetBy(dx:0,dy:-140))
        root.layoutSubtreeIfNeeded()
        root.display()
        controller.window?.displayIfNeeded()
        if let bitmap = root.bitmapImageRepForCachingDisplay(in:root.bounds) {
            root.cacheDisplay(in:root.bounds,to:bitmap)
            let directory = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".local/yomi/integration")
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            try bitmap.representation(using:.png,properties:[:])?.write(to:directory.appendingPathComponent("settings-yomi.png"))
        }
        XCTAssertTrue(controller.layoutContractViolationsForSelfTest().isEmpty)
    }
    func testPartialIntervalUIIsIndependentForBothEngines() throws {
        let defaults = UserDefaults.standard
        let keys = OCRProfile.resetKeys + [OCRProvider.defaultsKey, OCRProviderSettings.visionPartialIntervalKey,
            OCRProviderSettings.partialIntervalKey, OCRProviderSettings.intervalKey(for: .vision), OCRProviderSettings.intervalKey(for: .yomi)]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        keys.forEach { defaults.removeObject(forKey: $0) }
        OCRProvider.yomi.save()
        let controller = SettingsWindowController()
        defer { controller.close() }
        let root = try XCTUnwrap(controller.window?.contentView)
        try revealTiming(root)
        let profiles = [OCRProfile(.vision), OCRProfile(.yomi), .confirmation, .preview]
        for (index, profile) in profiles.enumerated() {
            let field = try control(NSTextField.self, profile.partialKey, in: root)
            let full = try control(NSTextField.self, profile.fullKey, in: root)
            field.integerValue = index * 100
            field.delegate?.controlTextDidEndEditing?(Notification(name: NSControl.textDidEndEditingNotification, object: field))
            full.integerValue = 600 + index
            try send(full)
            let toggle = try control(NSSwitch.self, profile.partialEnabledKey, in: root)
            toggle.state = .off
            try send(toggle)
            XCTAssertFalse(field.isEnabled)
            XCTAssertFalse(try control(NSSwitch.self, profile.scrollEnabledKey, in: root).isEnabled)
            toggle.state = .on
            try send(toggle)
            XCTAssertTrue(field.isEnabled)
            XCTAssertEqual(OCRProviderChoice.load(), .yomi)
        }
        controller.refresh()
        for (index, profile) in profiles.enumerated() {
            XCTAssertEqual(profile.partial(), index * 100)
            XCTAssertEqual(profile.full(), 600 + index)
            XCTAssertEqual(try control(NSTextField.self, profile.partialKey, in: root).integerValue, index * 100)
        }
        XCTAssertTrue(controller.layoutContractViolationsForSelfTest().isEmpty)
    }
}
#endif
