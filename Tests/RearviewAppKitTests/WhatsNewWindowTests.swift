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

        let items = (1...4).map {
            WhatsNewItem(title: "Feature \($0)", body: "How to use feature \($0).")
        }
        let controller = WhatsNewWindow(version: "26.11.0", items: items, preview: true)
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        let card = try XCTUnwrap(content.subviews.compactMap { $0 as? NSBox }.first)
        let scroll = try XCTUnwrap(card.contentView as? NSScrollView)
        let stack = try XCTUnwrap(scroll.documentView?.subviews.first as? NSStackView)
        let labels = stack.arrangedSubviews.compactMap { $0 as? NSTextField }
        let footer = try XCTUnwrap(content.subviews.last as? NSStackView)
        XCTAssertEqual(footer.arrangedSubviews.count, 3)
        let previous = try XCTUnwrap(footer.arrangedSubviews.first as? NSButton)
        let next = try XCTUnwrap(footer.arrangedSubviews.last as? NSButton)
        let pagination = try XCTUnwrap(footer.arrangedSubviews.dropFirst().first as? NSStackView)
        let progress = try XCTUnwrap(pagination.arrangedSubviews.first as? NSProgressIndicator)
        let position = try XCTUnwrap(pagination.arrangedSubviews.last as? NSTextField)

        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(labels.map(\.stringValue), [items[0].title, items[0].body])
        XCTAssertTrue(labels.allSatisfy { $0.frame.width > 0 && $0.frame.height > 0 })
        XCTAssertGreaterThan(card.frame.height, 300)
        XCTAssertEqual(position.stringValue, "1 / 4")
        XCTAssertFalse(previous.isEnabled)
        XCTAssertEqual(footer.frame.midX, content.bounds.midX, accuracy: 1)
        XCTAssertEqual(pagination.frame.midX, footer.bounds.midX, accuracy: 1)
        XCTAssertGreaterThan(progress.frame.width, 0)
        XCTAssertLessThan(previous.frame.midX, pagination.frame.midX)
        XCTAssertGreaterThan(next.frame.midX, pagination.frame.midX)
        XCTAssertTrue([previous, next].allSatisfy { $0.title.isEmpty && $0.image != nil })

        for index in 1..<items.count {
            next.performClick(nil)
            XCTAssertEqual(labels.map(\.stringValue), [items[index].title, items[index].body])
            XCTAssertEqual(position.stringValue, "\(index + 1) / 4")
        }
        XCTAssertTrue(previous.isEnabled)
        XCTAssertEqual(next.accessibilityLabel(), L10n.text("확인"))
        previous.performClick(nil)
        XCTAssertEqual(labels.first?.stringValue, items[2].title)
        XCTAssertEqual(position.stringValue, "3 / 4")
        XCTAssertEqual(next.accessibilityLabel(), L10n.text("다음"))

        let rightArrow = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: rightArrow, charactersIgnoringModifiers: rightArrow,
            isARepeat: false, keyCode: 124
        ))
        XCTAssertTrue(window.performKeyEquivalent(with: event))
        XCTAssertEqual(position.stringValue, "4 / 4")
        XCTAssertTrue(window.performKeyEquivalent(with: event))
        XCTAssertEqual(position.stringValue, "4 / 4")
    }
}
#endif
