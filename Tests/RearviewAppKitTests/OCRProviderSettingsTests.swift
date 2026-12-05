#if DEBUG
import AppKit
import XCTest
@testable import Rearview

@MainActor final class OCRProviderSettingsTests: XCTestCase {
    func testPartialRefreshDefaultsUseUserSelectedIntervals() throws {
        let suite = "partial-refresh-defaults-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(OCRProviderSettings.partialInterval(provider: .vision, from: defaults), 100)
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
        let popup = try XCTUnwrap(popups(root).first { $0.itemTitles == ["Vision","Yomi"] })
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
}
#endif
