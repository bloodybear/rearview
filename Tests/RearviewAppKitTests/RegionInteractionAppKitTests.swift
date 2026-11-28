#if DEBUG
import AppKit
import XCTest
@testable import Rearview

@MainActor
final class RegionInteractionAppKitTests: XCTestCase {
    func testBorderAvailabilityAndOpacityUseSameState() throws {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let keys = [RegionInteractionPreference.modeKey, RegionInteractionPreference.modifiersKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.set(true, forKey: keys[0])
        defaults.set(Int(NSEvent.ModifierFlags.option.rawValue), forKey: keys[1])
        let screen = try XCTUnwrap(NSScreen.main)
        let border = RegionBorderController(selection: CGRect(x: 100,y: 100,width: 400,height: 240), screen: screen, opacity: 0.96)
        defer { border.close() }
        border.setOpacities(active: 0.72, inactive: 0.23)
        XCTAssertFalse(border.interactionStateForTesting(flags: []).edges)
        XCTAssertEqual(border.opacityForTesting, 0.23)
        XCTAssertTrue(border.interactionStateForTesting(flags: .option).edges)
        XCTAssertEqual(border.opacityForTesting, 0.72)
        XCTAssertTrue(border.interactionStateForTesting(flags: [], appActive: true).edges)
        XCTAssertEqual(border.opacityForTesting, 0.72)
        XCTAssertTrue(border.interactionStateForTesting(flags: [], pressedButtons: 1, dragging: true).edges)
        XCTAssertEqual(border.opacityForTesting, 0.72)
        border.setInteractionsEnabled(false)
        XCTAssertFalse(border.interactionStateForTesting(flags: .option, appActive: true).edges)
        XCTAssertEqual(border.opacityForTesting, 0.23)
        border.setInteractionsEnabled(true)
        border.setWorkspaceVisible(false)
        XCTAssertFalse(border.interactionStateForTesting(flags: .option, appActive: true).edges)
        border.setWorkspaceVisible(true)
        _ = border.interactionStateForTesting(flags: [], appActive: true)
        border.setOpacities(active: 0, inactive: 0)
        border.hoverForTesting(.bottomRight)
        XCTAssertEqual(border.opacityForTesting, 0)
        let url = URL(fileURLWithPath: "/tmp/rearview-zero-opacity.png")
        try border.renderBorderForTesting(to: url)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
        XCTAssertTrue((0..<bitmap.pixelsHigh).allSatisfy { y in
            (0..<bitmap.pixelsWide).allSatisfy { x in bitmap.colorAt(x: x,y: y)?.alphaComponent == 0 }
        }, "Hover must not force opacity above zero")
        border.setOpacities(active: 0.1, inactive: 0.1)
        try border.renderBorderForTesting(to: url)
        let lowBitmap = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
        XCTAssertTrue((0..<lowBitmap.pixelsHigh).allSatisfy { y in
            (0..<lowBitmap.pixelsWide).allSatisfy { x in
                (lowBitmap.colorAt(x: x,y: y)?.alphaComponent ?? 1) <= 0.1 + 1.0 / 255
            }
        }, "Overlapping border effects must respect the configured group opacity")
    }

    func testOverlaySelectionExceptionAndHoverRouting() {
        _ = NSApplication.shared
        let panel = TranslationOverlayPanel(selection: CGRect(x: 100, y: 100, width: 320, height: 180),
                                            opacity: 1, ignoresMouseEvents: true)
        defer { panel.setSessionActive(false); panel.close() }
        panel.refreshInteractionState()
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.translationView.fullTextHoverEnabled)
        panel.setSelectionModeEnabled(true)
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.translationView.fullTextHoverEnabled)
        panel.setSelectionModeEnabled(false)
        XCTAssertTrue(panel.ignoresMouseEvents)
        panel.setIgnoresSelectionMouseEvents(false)
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.translationView.fullTextHoverEnabled)
    }

    func testOverlayModifierLifecycleAndReuse() throws {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let old = defaults.object(forKey: RegionInteractionPreference.modifiersKey)
        defer {
            if let old { defaults.set(old, forKey: RegionInteractionPreference.modifiersKey) }
            else { defaults.removeObject(forKey: RegionInteractionPreference.modifiersKey) }
        }
        defaults.set(Int(NSEvent.ModifierFlags([.option, .shift]).rawValue), forKey: RegionInteractionPreference.modifiersKey)
        let panel = TranslationOverlayPanel(selection: CGRect(x: 100, y: 100, width: 320, height: 180),
                                            opacity: 1, ignoresMouseEvents: true)
        defer { panel.close() }
        panel.translationView.setRenderingActive(true)
        panel.orderFrontRegardless()
        panel.refreshInteractionState()
        XCTAssertTrue(panel.observesInputForTesting)
        panel.refreshInteractionForTesting(flags: .option)
        XCTAssertTrue(panel.ignoresMouseEvents)
        panel.refreshInteractionForTesting(flags: [.option, .shift], pressedButtons: 1)
        XCTAssertTrue(panel.ignoresMouseEvents, "Do not steal an underlying drag")
        panel.refreshInteractionForTesting(flags: [.option, .shift])
        XCTAssertFalse(panel.ignoresMouseEvents)
        panel.setInteractionsEnabled(false)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.observesInputForTesting)
        panel.setInteractionsEnabled(true)
        panel.refreshInteractionForTesting(flags: [.option, .shift])
        XCTAssertFalse(panel.ignoresMouseEvents)
        panel.setWorkspaceVisible(false)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.observesInputForTesting)
        panel.setWorkspaceVisible(true)
        panel.refreshInteractionForTesting(flags: [.option, .shift])
        XCTAssertFalse(panel.ignoresMouseEvents)
        panel.orderOut(nil)
        XCTAssertFalse(panel.observesInputForTesting)
        panel.orderFrontRegardless()
        panel.setSessionActive(false)
        panel.refreshInteractionForTesting(flags: [.option, .shift])
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.observesInputForTesting)
        panel.setSessionActive(true)
        panel.refreshInteractionForTesting(flags: [.option, .shift])
        XCTAssertFalse(panel.ignoresMouseEvents)
        panel.setIgnoresSelectionMouseEvents(false)
        XCTAssertFalse(panel.observesInputForTesting)
        XCTAssertFalse(panel.ignoresMouseEvents)
    }

    func testOverlayInputPolicy() {
        XCTAssertFalse(overlayAcceptsMouseEvents(selectionModeEnabled: false, ignoresMouseEvents: true, modifiersMatch: false))
        XCTAssertTrue(overlayAcceptsMouseEvents(selectionModeEnabled: false, ignoresMouseEvents: true, modifiersMatch: true))
        XCTAssertTrue(overlayAcceptsMouseEvents(selectionModeEnabled: false, ignoresMouseEvents: false, modifiersMatch: false))
        XCTAssertTrue(overlayAcceptsMouseEvents(selectionModeEnabled: true, ignoresMouseEvents: true, modifiersMatch: false))
    }

    func testModifierGatingDragLifetimeLayoutAndReuse() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let defaults = UserDefaults.standard
        let keys = [RegionInteractionPreference.modeKey, RegionInteractionPreference.modifiersKey]
        let old = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, old) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.removeObject(forKey: RegionInteractionPreference.modeKey)
        defaults.removeObject(forKey: RegionInteractionPreference.modifiersKey)
        XCTAssertFalse(RegionInteractionPreference.requiresModifiers)
        XCTAssertEqual(RegionInteractionPreference.modifiers, .option)
        let rect = CGRect(x: screen.frame.minX + 100, y: screen.frame.minY + 100, width: 400, height: 240)
        let border = RegionBorderController(selection: rect, screen: screen, opacity: 0.15)
        defer { border.close() }
        var state = border.interactionStateForTesting(flags: [])
        XCTAssertTrue(state.edges)
        XCTAssertTrue(state.move)
        XCTAssertFalse(state.monitoring)
        defaults.set(true, forKey: RegionInteractionPreference.modeKey)
        defaults.set(Int(NSEvent.ModifierFlags([.option, .shift]).rawValue), forKey: RegionInteractionPreference.modifiersKey)
        state = border.interactionStateForTesting(flags: .option)
        XCTAssertFalse(state.edges)
        XCTAssertFalse(state.move)
        let pointerViews = NSApp.windows.filter(\.isVisible).compactMap(\.contentView).filter {
            let name = String(describing: type(of: $0))
            return name == "RegionEdgeView" || name == "RegionMoveHandleView"
        }
        XCTAssertEqual(pointerViews.count, 9)
        let pointerEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        NSCursor.iBeam.set()
        for view in pointerViews {
            view.updateTrackingAreas()
            XCTAssertTrue(view.trackingAreas.isEmpty, "Inactive borders must remove cursor tracking")
            view.cursorUpdate(with: pointerEvent)
            view.mouseMoved(with: pointerEvent)
            XCTAssertEqual(NSCursor.current, NSCursor.iBeam, "Queued events must preserve the underlying cursor")
        }
        border.setSelection(rect.offsetBy(dx: 20, dy: 10))
        state = border.interactionStateForTesting(flags: [])
        XCTAssertFalse(state.edges, "Layout must not bypass modifier gating")
        state = border.interactionStateForTesting(flags: [.option, .shift], pressedButtons: 1)
        XCTAssertFalse(state.edges, "Do not steal a drag started in the underlying app")
        state = border.interactionStateForTesting(flags: [.option, .shift, .command])
        XCTAssertTrue(state.edges)
        XCTAssertTrue(state.move)
        XCTAssertTrue(state.emphasized)
        for view in pointerViews {
            XCTAssertFalse(view.trackingAreas.isEmpty, "Arming must restore cursor tracking")
        }
        let artifact = URL(fileURLWithPath: "/tmp/rearview-region-armed.png")
        try border.renderBorderForTesting(to: artifact)
        state = border.interactionStateForTesting(flags: [], pressedButtons: 1, dragging: true)
        XCTAssertTrue(state.edges, "Releasing modifiers must not interrupt our drag")
        state = border.interactionStateForTesting(flags: [])
        XCTAssertFalse(state.edges)
        border.setInteractionsEnabled(false)
        state = border.interactionStateForTesting(flags: [.option, .shift])
        XCTAssertFalse(state.edges)
        border.setSessionActive(false)
        border.setInteractionsEnabled(true)
        state = border.interactionStateForTesting(flags: [.option, .shift])
        XCTAssertFalse(state.edges)
        XCTAssertFalse(state.monitoring)
        border.setSessionActive(true)
        border.setChromeVisible(true)
        state = border.interactionStateForTesting(flags: [.option, .shift])
        XCTAssertTrue(state.edges)
        XCTAssertTrue(state.monitoring)
        border.setWorkspaceVisible(false)
        state = border.interactionStateForTesting(flags: [.option, .shift])
        XCTAssertFalse(state.edges)
        XCTAssertFalse(state.monitoring)
        border.setWorkspaceVisible(true)
        state = border.interactionStateForTesting(flags: [.option, .shift])
        XCTAssertTrue(state.edges)
        XCTAssertTrue(state.monitoring)
        defaults.set(false, forKey: RegionInteractionPreference.modeKey)
        border.setInteractionsEnabled(true)
        state = border.interactionStateForTesting(flags: [])
        XCTAssertTrue(state.edges)
        XCTAssertTrue(state.move)
        XCTAssertFalse(state.monitoring)
        XCTAssertEqual(RegionInteractionPreference.modifiers, [.option, .shift])
    }
}
#endif
