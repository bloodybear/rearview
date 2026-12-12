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
        let category = try XCTUnwrap(buttons(root).first { $0.title == "OCR" })
        category.performClick(nil)
        let popup = try XCTUnwrap(popups(root).first { $0.itemTitles == OCRProviderChoice.allCases.map(\.title) })
        XCTAssertEqual(popup.titleOfSelectedItem,"Vision")
        var selected: OCRProvider?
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
        XCTAssertEqual(selected, .vision)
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
        let keys = [OCRProvider.defaultsKey, OCRProviderSettings.visionPartialIntervalKey, OCRProviderSettings.partialIntervalKey, OCRPartialPreference.key,
                    OCRProviderSettings.intervalKey(for:.vision), OCRProviderSettings.intervalKey(for:.yomi)]
        let saved = keys.map {defaults.object(forKey:$0)}
        defer {for (key,value) in zip(keys,saved) {if let value {defaults.set(value,forKey:key)} else {defaults.removeObject(forKey:key)}}}
        OCRProvider.yomi.save(); defaults.set(true,forKey:OCRPartialPreference.key)
        defaults.set(600,forKey:OCRProviderSettings.intervalKey(for:.yomi))
        let controller = SettingsWindowController()
        let root = try XCTUnwrap(controller.window?.contentView)
        func views(_ view:NSView) -> [NSView] {[view]+view.subviews.flatMap(views)}
        var all = views(root)
        let category = try XCTUnwrap(all.compactMap {$0 as? NSButton}.first {$0.title == "OCR"})
        category.performClick(nil)
        all = views(root)
        func row(_ title:String) throws -> NSView {
            try XCTUnwrap(all.compactMap {$0 as? NSTextField}.first {$0.stringValue == L10n.text(title)}?.superview?.superview)
        }
        let partialRow = try row("부분 OCR 최소 간격")
        let field = try XCTUnwrap(views(partialRow).compactMap {$0 as? NSTextField}.first {$0.isEditable})
        XCTAssertTrue(field.isEnabled)
        field.integerValue = 0
        controller.controlTextDidEndEditing(Notification(name:NSControl.textDidEndEditingNotification,object:field))
        XCTAssertEqual(OCRProviderSettings.partialInterval(),0)
        XCTAssertEqual(OCRProviderSettings.load(provider:.yomi).minimumIntervalMilliseconds,600)
        let popup = try XCTUnwrap(all.compactMap {$0 as? NSPopUpButton}.first {$0.itemTitles == OCRProviderChoice.allCases.map(\.title)})
        popup.selectItem(at:0);_ = popup.sendAction(popup.action!,to:popup.target)
        XCTAssertFalse(partialRow.isHidden)
        field.integerValue = 350
        controller.controlTextDidEndEditing(Notification(name:NSControl.textDidEndEditingNotification,object:field))
        XCTAssertEqual(OCRProviderSettings.partialInterval(provider: .vision),350)
        popup.selectItem(at:1);_ = popup.sendAction(popup.action!,to:popup.target)
        XCTAssertFalse(partialRow.isHidden);XCTAssertEqual(field.integerValue,0)
        let toggle = try XCTUnwrap(views(try row("변경 영역만 갱신")).compactMap {$0 as? NSSwitch}.first)
        toggle.state = .off;_ = toggle.sendAction(toggle.action!,to:toggle.target)
        XCTAssertFalse(field.isEnabled)
        toggle.state = .on;_ = toggle.sendAction(toggle.action!,to:toggle.target)
        controller.refresh()
        XCTAssertTrue(field.isEnabled);XCTAssertEqual(field.integerValue,0)
        root.layoutSubtreeIfNeeded();field.scrollToVisible(field.bounds.insetBy(dx:0,dy:-100));root.layoutSubtreeIfNeeded()
        if let bitmap = root.bitmapImageRepForCachingDisplay(in:root.bounds) {
            root.cacheDisplay(in:root.bounds,to:bitmap)
            let directory = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".local/ocr-yomi-schedule")
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            try bitmap.representation(using:.png,properties:[:])?.write(to:directory.appendingPathComponent("settings-yomi.png"))
        }
        XCTAssertTrue(controller.layoutContractViolationsForSelfTest().isEmpty)
    }

}
#endif
