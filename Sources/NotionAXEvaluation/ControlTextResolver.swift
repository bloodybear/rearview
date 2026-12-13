// Only the standalone historical marker probes compile this copy. The
// evaluation executable and Rearview use NotionAXCore.ControlTextResolver.
#if !SWIFT_PACKAGE
import AppKit
import ApplicationServices

// Resolve native text before line extraction. Each instance lives for one capture.
final class ControlTextResolver: AXTextAccess {
    struct Text {
        let element: AXUIElement
        let parent: AXUIElement?
        let value: String
        let title: String
        let source: String
        let frame: CGRect
        let method: String
    }
    struct Result {
        var texts: [Text] = []
        var status = "text_unavailable"
        var emptyRange = false
        var internalTextAttempted = false
        var complete = true
        var diagnostics: Entry = [:]
    }

    private var observations: [AXUIElement: Entry] = [:]

    private func observation(_ element: AXUIElement) -> Entry {
        if let cached = observations[element] { return cached }
        let data = many(element, ["AXRole", "AXValue", "AXTitle", "AXFrame", "AXParent"])
        observations[element] = data
        return data
    }

    private func text(_ anchor: AXUIElement, owner: AXUIElement,
                      method: String, internalOwnership: Bool = false) -> Text? {
        guard !CFEqual(anchor, owner) else { return nil }
        var element = anchor
        var data = observation(element)
        guard data["AXRole"] as? String == "AXStaticText" else { return nil }
        // Marker anchors can be inlineTextBox wrappers. Their StaticText parent
        // provides the full native string across its visual lines.
        if !internalOwnership, let parent = asElement(data["AXParent"] as CFTypeRef?) {
            let parentData = observation(parent)
            if parentData["AXRole"] as? String == "AXStaticText" {
                element = parent
                data = parentData
            }
        }
        let parent = asElement(data["AXParent"] as CFTypeRef?)
        if !internalOwnership {
            var ancestor = parent
            var belongsToOwner = false
            for _ in 0..<16 {
                guard let current = ancestor else { break }
                if CFEqual(current, owner) { belongsToOwner = true; break }
                let info = observation(current)
                if ["AXButton", "AXPopUpButton", "AXRadioButton", "AXWebArea", "AXWindow"]
                    .contains(info["AXRole"] as? String ?? "") { break }
                ancestor = asElement(info["AXParent"] as CFTypeRef?)
            }
            guard belongsToOwner else { return nil }
        }
        let value = data["AXValue"] as? String ?? ""
        let title = data["AXTitle"] as? String ?? ""
        var source = value
        if source.isEmpty,
           let whole = param(element, "AXTextMarkerRangeForUIElement", element),
           let native = param(element, "AXStringForTextMarkerRange", whole) as? String {
            source = native
        }
        guard !source.isEmpty, let frame = asRect(data["AXFrame"] as CFTypeRef?),
              !rectArray(frame).isEmpty else { return nil }
        return Text(element: element, parent: parent, value: value, title: title,
                    source: source, frame: frame, method: method)
    }

    private func fromMarker(_ raw: CFTypeRef?, owner: AXUIElement, method: String) -> Text? {
        for (_, marker) in endpoints(raw) {
            if let anchor = asElement(param(owner, "AXUIElementForTextMarker", marker)),
               let found = text(anchor, owner: owner, method: method) { return found }
        }
        return nil
    }

    func resolve(_ element: AXUIElement, header: Bool, internalText: Bool,
                 neighbors: [AXUIElement], deadline: Date, documentTab: Bool = false, diagram: Bool = false) -> Result {
        guard Date() < deadline,
              let raw = param(element, "AXTextMarkerRangeForUIElement", element),
              CFGetTypeID(raw) == AXTextMarkerRangeGetTypeID() else { return Result() }
        let range = raw as! AXTextMarkerRange
        let start = AXTextMarkerRangeCopyStartMarker(range)
        let end = AXTextMarkerRangeCopyEndMarker(range)
        let empty = sameMarkerBytes(start, end)
        var result = Result(emptyRange: empty)

        // Document tabs can expose a title while their native range is empty.
        // Restrict this fallback to their observed semantic ancestry; other
        // empty controls retain the existing no-extra-query path.
        if internalText || (documentTab && empty) {
            result.internalTextAttempted = true
            // Sidebar/document tab text can be absent from text navigation.
            // SVG can contain multiple labels; enumerate real StaticText children.
            // Chromium 156's serialization is checked by internalTree before
            // constructing any child marker. Unsupported formats stay unresolved.
            guard let description = param(element, "AXTextMarkerNodeDebugDescription", start) as? String else {
                result.status = "internal_text_description_unavailable"
                return result
            }
            var texts: [Text] = []
            let tree = internalTree(element, start, description, nodeLimit: diagram ? 128 : 64) { anchor in
                if Date() < deadline,
                   let found = self.text(anchor, owner: element,
                                         method: "internal_child_text", internalOwnership: true),
                   !texts.contains(where: { CFEqual($0.element, found.element) }) {
                    texts.append(found)
                }
                return [:]
            }
            let deadlineExceeded = Date() >= deadline
            result.diagnostics = tree.diagnostics
            result.diagnostics["deadlineExceeded"] = deadlineExceeded
            if deadlineExceeded {
                result.diagnostics["reasons"] = (result.diagnostics["reasons"] as? [String] ?? []) + ["deadline_exceeded"]
            }
            result.diagnostics["recoveredTexts"] = texts.map { ["text":$0.source,"frame":rect($0.frame),"method":$0.method] as Entry }
            result.complete = tree.complete && !deadlineExceeded
            result.texts = texts
            result.status = result.complete ? "internal_text_resolved" : "internal_text_incomplete"
            return result
        }

        if header, let found = fromMarker(
            param(element, "AXLineTextMarkerRangeForTextMarker", start),
            owner: element, method: "header_line_start") {
            result.texts = [found]
        }
        if result.texts.isEmpty && !empty {
            for (endpoint, outward, inward) in [
                (start, "AXPreviousTextMarkerForTextMarker", "AXNextTextMarkerForTextMarker"),
                (end, "AXNextTextMarkerForTextMarker", "AXPreviousTextMarkerForTextMarker")
            ] {
                guard Date() < deadline, var position = param(element, outward, endpoint) else { continue }
                for _ in 0..<2 {
                    guard let moved = param(element, inward, position) else { break }
                    position = moved
                    if let found = fromMarker(position, owner: element, method: "character_return") {
                        result.texts = [found]
                        break
                    }
                }
                if !result.texts.isEmpty { break }
            }
            if result.texts.isEmpty,
               let found = fromMarker(param(element, "AXLineTextMarkerRangeForTextMarker", start),
                                      owner: element, method: "native_line_start") {
                result.texts = [found]
            }
            if result.texts.isEmpty,
               let found = fromMarker(param(element, "AXNextLineEndTextMarkerForTextMarker", start),
                                      owner: element, method: "native_line_end") {
                result.texts = [found]
            }
        }
        if result.texts.isEmpty {
            for neighbor in neighbors.prefix(3) {
                guard Date() < deadline,
                      let range = param(neighbor, "AXTextMarkerRangeForUIElement", neighbor) else { continue }
                for (_, marker) in endpoints(range) {
                    for key in ["AXPreviousTextMarkerForTextMarker", "AXPreviousLineStartTextMarkerForTextMarker"] {
                        if let found = fromMarker(param(element, key, marker), owner: element,
                                                  method: "neighbor_control_marker") {
                            result.texts = [found]
                            break
                        }
                    }
                    if !result.texts.isEmpty { break }
                }
                if !result.texts.isEmpty { break }
            }
        }
        result.status = result.texts.isEmpty
            ? (empty ? "empty_native_text_range" : "text_unavailable")
            : "native_text_resolved"
        return result
    }
}
#endif
