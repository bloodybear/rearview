import AppKit
import XCTest
@testable import Rearview

final class AXPartialSettingsTests: XCTestCase {
    func testPolicyPersistsSeparateIntervals() {
        let name = "AXPolicy.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        CapturePolicy(axRefreshIntervalMilliseconds: 350, axPartialIntervalMilliseconds: 50).save(to: defaults)
        let restored = CapturePolicy.load(from: defaults)
        XCTAssertEqual(restored.axRefreshIntervalMilliseconds, 350)
        XCTAssertEqual(restored.axPartialIntervalMilliseconds, 50)
    }
    func testDefaultsPersistenceAndBounds() {
        let name = "AXPartialSettingsTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertFalse(AXScrollPreference.enabled(in: defaults))
        defaults.set(true,forKey:AXScrollPreference.key)
        XCTAssertTrue(AXScrollPreference.enabled(in: defaults))
        defaults.set(false,forKey:AXPartialPreference.key)
        XCTAssertFalse(AXScrollPreference.enabled(in: defaults))
        defaults.removeObject(forKey:AXPartialPreference.key)
        XCTAssertTrue(AXPartialPreference.enabled(in: defaults))
        XCTAssertEqual(AXPartialPreference.interval(in: defaults), 100)
        defaults.set(false, forKey: AXPartialPreference.key)
        XCTAssertFalse(AXPartialPreference.enabled(in: defaults))
        defaults.set(-1, forKey: AXPartialPreference.intervalKey)
        XCTAssertEqual(AXPartialPreference.interval(in: defaults), 0)
        defaults.set(3000, forKey: AXPartialPreference.intervalKey)
        XCTAssertEqual(AXPartialPreference.interval(in: defaults), 2000)
        defaults.set(50, forKey: AXPartialPreference.intervalKey)
        XCTAssertEqual(AXPartialPreference.interval(in: defaults), 50)
        AppSettings.reset(to:defaults)
        XCTAssertNil(defaults.object(forKey:AXScrollPreference.key))
        XCTAssertFalse(AXScrollPreference.enabled(in:defaults))
    }
    @MainActor func testAXSettingsControlsSaveAndDisablePartialInterval() throws {
        let defaults = UserDefaults.standard
        let keys = [AXPartialPreference.key, AXPartialPreference.intervalKey, AXScrollPreference.key]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key,value) in zip(keys,saved) { if let value { defaults.set(value,forKey:key) } else { defaults.removeObject(forKey:key) } } }
        defaults.removeObject(forKey: AXPartialPreference.key)
        defaults.removeObject(forKey: AXPartialPreference.intervalKey)
        let controller = SettingsWindowController()
        defer { controller.close() }
        func views(_ view:NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let root = try XCTUnwrap(controller.window?.contentView)
        let category = try XCTUnwrap(views(root).compactMap { $0 as? NSButton }.first { $0.title == "AX" })
        category.performClick(nil)
        func row(_ title:String) throws -> NSView {
            let label = try XCTUnwrap(views(root).compactMap { $0 as? NSTextField }.first { $0.stringValue == L10n.text(title) })
            return try XCTUnwrap(label.superview?.superview)
        }
        let partialRow = try row("부분 AX 최소 간격")
        let field = try XCTUnwrap(views(partialRow).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        XCTAssertEqual(field.integerValue,100)
        field.integerValue = 0
        XCTAssertTrue(field.sendAction(try XCTUnwrap(field.action),to:field.target))
        XCTAssertEqual(AXPartialPreference.interval(),0)
        let scroll = try XCTUnwrap(views(try row("스크롤 시 기존 결과 재사용")).compactMap { $0 as? NSSwitch }.first)
        scroll.state = .on
        XCTAssertTrue(scroll.sendAction(try XCTUnwrap(scroll.action),to:scroll.target))
        XCTAssertTrue(AXScrollPreference.enabled())
        let toggle = try XCTUnwrap(views(try row("변경 영역만 갱신")).compactMap { $0 as? NSSwitch }.first)
        toggle.state = .off
        XCTAssertTrue(toggle.sendAction(try XCTUnwrap(toggle.action),to:toggle.target))
        XCTAssertFalse(AXPartialPreference.enabled())
        XCTAssertFalse(field.isEnabled)
        XCTAssertFalse(scroll.isEnabled)
        XCTAssertTrue(defaults.bool(forKey:AXScrollPreference.key),"Keep the saved setting when partial updates are disabled")
        controller.refresh()
        _ = try row("전체 AX 최소 간격")
        XCTAssertEqual(AXPartialPreference.interval(),0)
    }
}
