import AppKit
import ApplicationServices

// Resolve native text before line extraction. Each instance lives for one capture.
package class ControlTextResolver: AXTextAccess {
    package override init() { super.init() }

    struct Text {
        let element: AXUIElement
        let parent: AXUIElement?
        let value: String
        let title: String
        let source: String
        let frame: CGRect
        let method: String
        let parentFrames: [Entry]
        let frameObservation: Any?
    }
    struct Result {
        var texts: [Text] = []
        var status = "text_unavailable"
        var emptyRange = false
        var internalTextAttempted = false
        var complete = true
        var diagnostics: Entry = [:]
        var titleRetry: Entry?
        // Only native control titles require coverage, including when retried
        // via the internal tree. SVG/sidebar action names are diagnostic only.
        var titleCovered: Bool?
    }

    private var verifyTextParents = false
    private var parentValidationCalls = 0
    private var parentValidationSeconds = 0.0
    private var groupChildren: [AXUIElement: [AXUIElement]] = [:]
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
        // A direct match is the control we just queried, not another text
        // wrapper. Ownership is still verified below with the same AX handle.
        if !internalOwnership, let parent = asElement(data["AXParent"] as CFTypeRef?),
           !CFEqual(parent, owner) {
            let parentData = observation(parent)
            if parentData["AXRole"] as? String == "AXStaticText" {
                element = parent
                data = parentData
            }
        }
        let parent = asElement(data["AXParent"] as CFTypeRef?)
        var parentFrames: [Entry] = []
        if !internalOwnership {
            var ancestor = parent
            var belongsToOwner = false
            for _ in 0..<16 {
                guard let current = ancestor else { break }
                if CFEqual(current, owner) { belongsToOwner = true; break }
                let info = observation(current)
                // Retain frames already read for ownership and paragraph geometry.
                // Ignored AX parents may be absent from the exported child tree.
                if let role = info["AXRole"] as? String,
                   let f = asRect(info["AXFrame"] as CFTypeRef?) {
                    var saved: Entry = ["role":role,"frame":rect(f)]
                    saved["frameObservation"]=info["frameObservation"]
                    if role == "AXGroup", verifyTextParents {
                        if groupChildren[current] == nil {
                            let started = Date()
                            groupChildren[current] = get(current,"AXChildren") as? [AXUIElement] ?? []
                            parentValidationCalls += 1
                            parentValidationSeconds += Date().timeIntervalSince(started)
                        }
                        let children = groupChildren[current] ?? []
                        groupChildren[current] = children
                        saved["singleTextOwnerVerified"] = children.count == 1 && CFEqual(children[0],element)
                    }
                    parentFrames.append(saved)
                }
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
                    source: source, frame: frame, method: method, parentFrames: parentFrames, frameObservation:data["frameObservation"])
    }

    private func fromMarker(_ raw: CFTypeRef?, owner: AXUIElement, method: String) -> Text? {
        for (_, marker) in endpoints(raw) {
            if let anchor = asElement(param(owner, "AXUIElementForTextMarker", marker)),
               let found = text(anchor, owner: owner, method: method) { return found }
        }
        return nil
    }

    private func internalTexts(_ element: AXUIElement, start: AXTextMarker,
                               deadline: Date, nodeLimit: Int, forTitle: Bool) -> Result {
        var result = Result(internalTextAttempted: true)
        guard Date() < deadline,
              let description = param(element, "AXTextMarkerNodeDebugDescription", start) as? String else {
            result.status = "internal_text_description_unavailable"
            result.complete = false
            return result
        }
        var texts: [Text] = []
        var missingText = false
        let tree = internalTree(element, start, description, nodeLimit: nodeLimit,
                                orderedDescendantsOnly: forTitle, deadline: deadline) { anchor in
            guard Date() < deadline,
                  let found = self.text(anchor, owner: element, method: "internal_child_text",
                                        internalOwnership: !forTitle) else {
                missingText = true
                return [:]
            }
            if !texts.contains(where: { CFEqual($0.element, found.element) }) {
                texts.append(found)
            }
            return [:]
        }
        let deadlineExceeded = Date() >= deadline
        result.diagnostics = tree.diagnostics
        result.diagnostics["deadlineExceeded"] = deadlineExceeded
        var reasons = tree.diagnostics["reasons"] as? [String] ?? []
        if deadlineExceeded { reasons.append("deadline_exceeded") }
        if forTitle && missingText { reasons.append("unverified_static_text") }
        result.diagnostics["reasons"] = reasons
        result.diagnostics["recoveredTexts"] = texts.map(verificationRecord)
        result.complete = tree.complete && reasons.isEmpty
        result.texts = texts
        result.status = result.complete ? "internal_text_resolved" : "internal_text_incomplete"
        return result
    }

    private func verificationRecord(_ text: Text) -> Entry {
        ["text":text.source, "frame":rect(text.frame), "method":text.method]
    }

    private func returnedText(_ element: AXUIElement, endpoint: AXTextMarker,
                              fromEnd: Bool, deadline: Date) -> Text? {
        let previous = "AXPreviousTextMarkerForTextMarker", next = "AXNextTextMarkerForTextMarker"
        guard Date() < deadline, var position = param(element, fromEnd ? next : previous, endpoint) else { return nil }
        for _ in 0..<2 {
            guard Date() < deadline, let moved = param(element, fromEnd ? previous : next, position) else { break }
            position = moved
            if let found = fromMarker(position, owner: element, method: "character_return") { return found }
        }
        return nil
    }

    private func completeTitle(_ title: String, result: inout Result, owner: AXUIElement,
                               ownerFrame: CGRect, filterTiny: Bool, range: AXTextMarkerRange,
                               triedEnd: Bool, deadline: Date) {
        guard let first = result.texts.first else { return }
        result.titleCovered = AXTextRecoveryPolicy.coversTitle(title, recovered: [first.source])
        guard result.titleCovered == false, !result.emptyRange, Date() < deadline,
              AXTextRecoveryPolicy.isTitleFragment(first.source, of: title) else { return }
        let before = queryCount
        result.status = "control_title_not_covered"
        var observed = [first]
        defer {
            result.titleRetry = ["calls":queryCount-before, "nativeTexts":observed.map(verificationRecord)]
        }
        func usable(_ text: Text) -> Bool {
            text.frame.intersects(ownerFrame) && (!filterTiny || (text.frame.width > 1 && text.frame.height > 1))
        }
        // Reuse the native range. Never repeat an end probe if it was the
        // original path, or use the same AX handle twice for a repeated word.
        if !triedEnd, let last = returnedText(owner, endpoint: AXTextMarkerRangeCopyEndMarker(range),
                                             fromEnd: true, deadline: deadline),
           !CFEqual(first.element, last.element) {
            observed.append(last)
            if usable(first), usable(last), Date() < deadline,
               AXTextRecoveryPolicy.matchesSplitTitle(title, recovered: observed.map(\.source)) {
                result.texts = observed
                result.titleCovered = true
                result.status = "native_endpoints_resolved"
                return
            }
        }
        // An accessible action name may contain non-visible instructions.
        // Only walk a small subtree when the native range confirms the label.
        guard Date() < deadline,
              let whole = param(owner, "AXStringForTextMarkerRange", range) as? String,
              AXTextRecoveryPolicy.matchesSplitTitle(title, recovered: [whole]) else { return }
        let tree = internalTexts(owner, start: AXTextMarkerRangeCopyStartMarker(range),
                                 deadline: deadline, nodeLimit: 16, forTitle: true)
        result.internalTextAttempted = true
        result.diagnostics = tree.diagnostics
        result.complete = tree.complete
        guard tree.complete, tree.texts.allSatisfy(usable),
              AXTextRecoveryPolicy.matchesSplitTitle(title, recovered: tree.texts.map(\.source)) else {
            if !tree.complete { result.status = tree.status }
            return
        }
        result.texts = tree.texts
        result.titleCovered = true
        result.status = "internal_title_resolved"
    }

    private func resolve(_ element: AXUIElement, title: String, ownerFrame: CGRect, filterTiny: Bool,
                         header: Bool, internalText: Bool,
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
            return internalTexts(element, start: start, deadline: deadline,
                                 nodeLimit: diagram ? 128 : 64, forTitle: false)
        }

        var triedEnd = false
        if header, let found = fromMarker(
            param(element, "AXLineTextMarkerRangeForTextMarker", start),
            owner: element, method: "header_line_start") {
            result.texts = [found]
        }
        if result.texts.isEmpty && !empty {
            if let first = returnedText(element, endpoint: start, fromEnd: false, deadline: deadline) {
                result.texts = [first]
            } else {
                triedEnd = true
                if let last = returnedText(element, endpoint: end, fromEnd: true, deadline: deadline) {
                    result.texts = [last]
                }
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
        completeTitle(title, result: &result, owner: element, ownerFrame: ownerFrame,
                      filterTiny: filterTiny, range: range, triedEnd: triedEnd, deadline: deadline)
        return result
    }
}

extension ControlTextResolver {
    package func apply(rows: inout [Entry], elements: inout [AXUIElement], candidates: inout [Entry],
                       deadline: Date, filterTiny: Bool) -> Entry {
        let started = Date()
        var ids = Dictionary(elements.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let controls = rows.indices.filter { ["AXButton", "AXPopUpButton", "AXRadioButton"].contains(rows[$0]["role"] as? String ?? "") }
        func frame(_ entry: Entry) -> CGRect? {
            guard let f = entry["frame"] as? [String: Double], let x=f["x"], let y=f["y"], let w=f["width"], let h=f["height"] else { return nil }
            return CGRect(x:x,y:y,width:w,height:h)
        }
        func box(_ f: CGRect) -> [String:Double] { ["x":f.minX,"y":f.minY,"width":f.width,"height":f.height] }
        var output: [Entry] = []
        var resolved = 0
        for candidate in candidates {
            guard candidate["textSource"] as? String == "AXTitle" else { output.append(candidate); continue }
            let owner = candidate["node"] as! Int
            var ancestors: [Int] = [], p: Int? = owner
            while let id = p { ancestors.append(id); p = rows[id]["parent"] as? Int }
            let classes = ancestors.flatMap { rows[$0]["domClasses"] as? [String] ?? [] }
            let diagram = rows[owner]["role"] as? String == "AXButton" && classes.contains("notion-code-block")
            let internalText = (rows[owner]["surfaceKind"] as? String == "sidebar" && rows[owner]["role"] as? String == "AXRadioButton") || diagram
            verifyTextParents = classes.contains("notion-table-view-cell")
            // These roles/classes are already collected. Do not query classes
            // on every control or infer document tabs from screen coordinates.
            let documentTab = rows[owner]["role"] as? String == "AXRadioButton"
                && ancestors.dropFirst().contains { rows[$0]["role"] as? String == "AXTabGroup" }
                && classes.contains("notion-desktop-drag-area")
            let ownerFrame = frame(rows[owner])!
            let neighbors = rows[owner]["surfaceKind"] as? String == "tabbar" ? controls.filter { $0 != owner && frame(rows[$0]).map { ownerFrame.contains($0) } == true }.map { elements[$0] } : []
            let before = queryCount
            let title = candidate["text"] as? String ?? ""
            let found = resolve(elements[owner], title: title, ownerFrame: ownerFrame, filterTiny: filterTiny,
                                header: classes.contains("notion-table-view-header-row"), internalText: internalText,
                                neighbors: neighbors, deadline: deadline, documentTab: documentTab, diagram: diagram)
            var resolution: Entry = ["status":found.status,"complete":found.complete,"calls":queryCount-before,
                "textCount":found.texts.count,"chromiumInternalPath":found.internalTextAttempted,
                "internalTraversal":found.diagnostics]
            resolution["titleRetry"] = found.titleRetry
            resolution["titleCovered"] = found.titleCovered
            resolution["requiresTitleCoverage"] = found.titleCovered != nil
            if found.titleCovered == nil && found.complete && !found.texts.isEmpty {
                // Existing SVG/sidebar titles describe actions rather than content.
                resolution["titleCovered"] = AXTextRecoveryPolicy.coversTitle(title, recovered:found.texts.map(\.source))
            }
            rows[owner]["controlTextResolution"] = resolution
            // Never replace a whole control with a partial private-tree walk.
            guard found.complete, !found.texts.isEmpty else {
                if found.status == "empty_native_text_range" {
                    rows[owner]["decision"] = "excluded"
                    rows[owner]["decisionReason"] = "empty_native_text_range"
                } else { output.append(candidate) }
                continue
            }
            if found.titleCovered == false {
                output.append(candidate)
                continue
            }
            resolved += 1
            rows[owner]["decision"] = "excluded"
            rows[owner]["decisionReason"] = "represented_by_recovered_static_text"
            for text in found.texts {
                if let existing = ids[text.element], output.contains(where: { $0["node"] as? Int == existing }) || candidates.contains(where: { $0["node"] as? Int == existing && $0["textSource"] as? String != "AXTitle" }) { continue }
                let id = ids[text.element] ?? rows.count
                var row: Entry = ["id":id,"role":"AXStaticText","value":text.value,"title":text.title,"frame":box(text.frame),"controlTextOwner":owner,"textDiscovery":text.method,"recoveredText":text.source]
                row["ownershipParentFrames"] = text.parentFrames
                row["frameObservation"] = text.frameObservation
                if let parent=text.parent, let parentID=ids[parent] { row["parent"] = parentID }
                for key in ["surfaceKind","surfaceViewport","onscreenSelection"] { row[key] = rows[owner][key] }
                let reason = filterTiny && (text.frame.width <= 1 || text.frame.height <= 1) ? "text_extent_at_most_1pt" : (!text.frame.intersects(ownerFrame) ? "text_outside_owning_control" : "selected_recovered_static_text")
                row["decision"] = reason.hasPrefix("selected_") ? "selected" : "excluded"
                row["decisionReason"] = reason
                if id == rows.count { rows.append(row); elements.append(text.element); ids[text.element] = id } else { rows[id].merge(row, uniquingKeysWith: { _, new in new }) }
                guard reason.hasPrefix("selected_") else { continue }
                output.append(["node":id,"text":text.source,"box":box(text.frame),"textSource":text.value.isEmpty ? "AXStringForTextMarkerRange" : "AXValue","controlTextOwner":owner,"boxKind":"node_frame","selectionReason":reason,"uncertainty":"Native StaticText frame; glyph visibility unverified"])
            }
        }
        candidates = output
        return ["resolvedControls":resolved,"calls":queryCount,"elapsed":Date().timeIntervalSince(started),"parentValidationCalls":parentValidationCalls,"parentValidationSeconds":parentValidationSeconds]
    }
}
