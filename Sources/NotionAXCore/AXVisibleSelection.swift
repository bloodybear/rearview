import ApplicationServices

// Search results are compared by AX object identity, never by text or traversal ID.
// Keep broad raw observations for research; this set filters selected inputs only.
package struct AXElementMembership {
    private var buckets: [CFHashCode: [AXUIElement]] = [:]
    init(_ elements: [AXUIElement]) {
        for element in elements { buckets[CFHash(element), default: []].append(element) }
    }
    func contains(_ element: AXUIElement) -> Bool {
        buckets[CFHash(element)]?.contains(where: { CFEqual($0, element) }) == true
    }
}

package enum AXVisibleSelection {
    // Absence from the visible search is meaningful only if the same search
    // without AXVisibleOnly can discover that exact element. Native chrome and
    // unsearchable elements are not silently classified as offscreen.
    static func excludes(discovered: Bool, visible: Bool) -> Bool {
        discovered && !visible
    }
}

/// One WebArea in one traversal. A visible match can never be excluded.
/// Only a miss needs the unfiltered search, which can span the whole document.
final class AXVisibilityIndex {
    struct Match {
        let visible: Bool
        let discovered: Bool?

        var excluded: Bool {
            AXVisibleSelection.excludes(discovered: discovered == true, visible: visible)
        }
    }

    private let visible: AXElementMembership
    private var all: AXElementMembership?

    init(visible: [AXUIElement], all: [AXUIElement]? = nil) {
        self.visible = AXElementMembership(visible)
        self.all = all.map(AXElementMembership.init)
    }

    func match(_ element: AXUIElement, searchAll: () throws -> [AXUIElement]) rethrows -> Match {
        let onscreen = visible.contains(element)
        if !onscreen, all == nil {
            all = AXElementMembership(try searchAll())
        }
        return Match(visible: onscreen, discovered: all?.contains(element))
    }
}
