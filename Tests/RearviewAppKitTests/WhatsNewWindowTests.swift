#if DEBUG
import AppKit
import XCTest
@testable import Rearview

final class WhatsNewWindowTests: XCTestCase {
    @MainActor
    func testDevelopmentPreviewMenuAndAnnouncementLayout() throws {
        _ = NSApplication.shared
        let menu = AppDelegate().statusMenuForTesting()
        XCTAssertTrue(menu.items.contains { $0.action == NSSelectorFromString("previewWhatsNew") })

        let controller = WhatsNewWindow(
            version: "26.11.0",
            items: [WhatsNewItem(title: "New feature", body: "How to use it.", videoAsset: nil)],
            preview: true
        )
        let content = try XCTUnwrap(controller.window?.contentView)
        content.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(content.subviews.compactMap { $0 as? NSScrollView }.first)
        let stack = try XCTUnwrap(scroll.documentView?.subviews.first as? NSStackView)
        let labels = stack.arrangedSubviews.compactMap { $0 as? NSTextField }
        XCTAssertEqual(labels.map(\.stringValue), ["New feature", "How to use it."])
        XCTAssertTrue(labels.allSatisfy { $0.frame.width > 0 && $0.frame.height > 0 })
        XCTAssertTrue(content.subviews.contains { $0 is NSButton })
    }
}
#endif
