import Foundation
import ApplicationServices

// All offsets are UTF-16. Never split surrogate pairs or accept stalled/out-of-bounds ranges.
package enum TextRangeSafety {
    // A successful marker query can return the entire window for one line.
    // Compare heights in AX points against the unclipped owner. Horizontal
    // overflow alone is legitimate for ellipsized titles and table cells.
    package static func oversizedLine(_ line: CGRect, owner: CGRect) -> Bool {
        !owner.isEmpty && line.height > max(80, owner.height * 3)
    }

    static func acceptsReplacement(_ box: CGRect, owner: CGRect) -> Bool {
        box.width > 0 && box.height > 0 && owner.intersects(box)
            && owner.insetBy(dx: -4, dy: -4).contains(box)
    }

    static func advances(_ range: CFRange, from offset: Int, in text: String) -> Bool {
        valid(range, in: text) && range.location == offset && range.location + range.length > offset
    }
    static func retreats(_ range: CFRange, before offset: Int, in text: String) -> Bool {
        valid(range, in: text) && range.location < offset && range.location + range.length == offset
    }
    // A native visual line may start in the preceding emoji/formatted node.
    // Restrict only when that line contains the exact remaining source prefix.
    // We then re-query AX with this node's original start; never clip a rectangle.
    static func lineCrossesNodeStart(_ line: String, before offset: Int, in text: String) -> Bool {
        guard valid(CFRange(location: 0, length: offset), in: text) else { return false }
        let units = Array(line.utf16)
        return units.count > offset && units.suffix(offset).elementsEqual(text.utf16.prefix(offset))
    }
    static func visibility(_ box: CGRect, in clip: CGRect) -> String {
        guard !box.isNull, !box.isInfinite, box.width > 0, box.height > 0 else { return "invalid_bounds" }
        if !clip.intersects(box) { return "outside" }
        return clip.contains(box) ? "inside_unverified" : "partial_unknown"
    }

    static func valid(_ range: CFRange, in text: String) -> Bool {
        let units = Array(text.utf16)
        guard range.location >= 0, range.length > 0, range.location <= units.count,
              range.length <= units.count - range.location else { return false }
        func boundary(_ i: Int) -> Bool {
            !(i > 0 && i < units.count && (0xD800...0xDBFF).contains(units[i-1]) && (0xDC00...0xDFFF).contains(units[i]))
        }
        return boundary(range.location) && boundary(range.location + range.length)
    }
    static func uniqueOffset(_ child: String, in parent: String) -> Int? {
        guard !child.isEmpty else { return nil }
        let source = parent as NSString
        let first = source.range(of: child)
        guard first.location != NSNotFound else { return nil }
        let next = first.location + 1
        if next < source.length && source.range(of: child, range: NSRange(location: next, length: source.length-next)).location != NSNotFound { return nil }
        return first.location
    }
    static func characters(_ text: String, limit: Int = 256) -> [CFRange] {
        var offset = 0
        var result: [CFRange] = []
        for scalar in text.unicodeScalars {
            let length = scalar.value > 0xFFFF ? 2 : 1
            guard offset + length <= limit else { break }
            result.append(CFRange(location: offset, length: length)); offset += length
        }
        return result
    }
}

package final class RangeInvestigator {
    let deadline: Date
    var calls = 0
    var elapsed: Double = 0
    var limitReached = false
    var lineContext: [String:String] = [:]
    var lineNodeBoxes: [Int:CGRect] = [:]
    var lineViewport: CGRect = .zero
    let maxCalls = 2048
    let cancellation: AXCancellation
    init(deadline: Date, cancellation: AXCancellation = AXCancellation()) { self.deadline = deadline; self.cancellation = cancellation }

    func inspect(_ element: AXUIElement, text: String, sourceNode: Int, viewport: CGRect) -> [String: Any] {
        let started = Date()
        defer { elapsed += Date().timeIntervalSince(started) }
        var trace: [[String: Any]] = []
        var lastQueryError: AXError?
        var blocked: String?
        func query(_ key: String, _ input: CFTypeRef? = nil) -> CFTypeRef? {
            guard !cancellation.isCancelled, Date() < deadline, calls < maxCalls else {
                limitReached = true
                blocked = cancellation.isCancelled ? "cancelled" : Date() >= deadline ? "deadline" : "query_limit"
                lastQueryError = nil; return nil
            }
            blocked = nil
            calls += 1
            var output: CFTypeRef?
            let error: AXError
            if let input { error = timedAXParameter(element, key as CFString, input, &output) }
            else { error = timedAXAttribute(element, key as CFString, &output) }
            lastQueryError = error
            recordAXResult(key,error)
            return error == .success ? output : nil
        }
        // Walk from the node's valid original end, not a possibly invalid
        // NextLineEnd marker generated by ellipsis. Each native line must match
        // the remaining UTF-16 suffix exactly; never guess from glyph height.
        // Reuse each line start as the preceding line's end (no character skip).
        // See notion-fixtures/AX_LINE_DIRECTION_COMPARISON.md.
        var result: [String: Any] = ["sourceNode": sourceNode, "lineMethod": "markers-local-reverse"]
        var lines: [[String: Any]] = []
        let scope=lineFailureRecorder?.beginScope() ?? 0
        var discovered=0
        let context=["path":lineContext["fallback"] == "true" ? "leaf_fallback" : "single",
                     "sourceNode":String(sourceNode),"totalUTF16Length":String((text as NSString).length),
                     "boundsOrder":"reverse"]
        lineViewport=viewport
        var discoveryComplete=false
        defer { lineFailureRecorder?.finish(scope:scope,lines:lines.count,
            covered:lines.reduce(0){$0+($1["rangeLength"] as? Int ?? 0)},discovered:discovered,
            pending:max(0,discovered-lines.count),discoveryComplete:discoveryComplete) }

        func readBounds(_ r: CFRange, _ string: String, _ pair: AXTextMarkerRange) -> String? {
            let value=query("AXBoundsForTextMarkerRange", pair)
            let observation=AXLineBoundsObservation.decode(error:lastQueryError,value:value,blocked:blocked)
            if !observation.valid { lineFailure(observation,code:lastQueryError?.rawValue,text:string,start:r.location,scope:scope,context:context) }
            // Preserve existing public statuses, including wrong-type and API errors.
            guard let value, CFGetTypeID(value)==AXValueGetTypeID() else { return "marker_bounds_unavailable" }
            guard observation.valid, var box=observation.box else { return "marker_empty_bounds" }
            var kind = "marker_reverse_line"
            if let owner = lineNodeBoxes[sourceNode], TextRangeSafety.oversizedLine(box, owner: owner) {
                trace.append(["reason":"implausible_line_bounds", "rangeStart":r.location,
                              "markerBox":rect(box), "ownerBox":rect(owner)])
                // Only on an anomalous native line. Use the same leaf, verified
                // UTF-16 offsets, cancellation, deadline and call budget.
                var local = r
                guard let argument = AXValueCreate(.cfRange, &local) else { return "implausible_line_bounds" }
                let alternative = query("AXBoundsForRange", argument)
                let decoded = AXLineBoundsObservation.decode(error:lastQueryError, value:alternative, blocked:blocked)
                guard decoded.valid, let replacement = decoded.box,
                      TextRangeSafety.acceptsReplacement(replacement, owner:owner) else {
                    return "implausible_line_bounds"
                }
                box = replacement
                kind = "leaf_range_recovery"
            }
            lines.append(["rangeStart": r.location, "rangeLength": r.length, "text": string,
                          "box": rect(box), "boxKind": kind, "sourceNode": sourceNode,
                          "visibility": TextRangeSafety.visibility(box, in: viewport)])
            if let timing=AXCoordinateTracking.current?.last { lines[lines.count-1]["boxObservation"]=timing.json }
            return nil
        }
        let total = (text as NSString).length
        var offset = total
        var status = "marker_range_unavailable"
        if let whole = query("AXTextMarkerRangeForUIElement", element),
           CFGetTypeID(whole) == AXTextMarkerRangeGetTypeID() {
            var end = AXTextMarkerRangeCopyEndMarker(whole as! AXTextMarkerRange)
            while offset > 0 && lines.count < 128 && !limitReached {
                guard let boundary = query("AXPreviousLineStartTextMarkerForTextMarker", end),
                      CFGetTypeID(boundary) == AXTextMarkerGetTypeID() else {
                    status = "marker_line_start_unavailable"; break
                }
                var start = boundary as! AXTextMarker
                var pair = AXTextMarkerRangeCreate(nil, start, end)
                guard var string = query("AXStringForTextMarkerRange", pair) as? String, !string.isEmpty else {
                    status = "marker_empty_or_stalled_range"; break
                }
                if TextRangeSafety.lineCrossesNodeStart(string, before: offset, in: text) {
                    start = AXTextMarkerRangeCopyStartMarker(whole as! AXTextMarkerRange)
                    pair = AXTextMarkerRangeCreate(nil, start, end)
                    let expected = (text as NSString).substring(to: offset)
                    guard let bounded = query("AXStringForTextMarkerRange", pair) as? String,
                          bounded.utf16.elementsEqual(expected.utf16) else {
                        status = "marker_string_mismatch"; break
                    }
                    string = bounded
                }
                let length = (string as NSString).length
                let r = CFRange(location: offset - length, length: length)
                guard TextRangeSafety.retreats(r, before: offset, in: text),
                      (text as NSString).substring(with: NSRange(location: r.location, length: length)) == string else {
                    status = "marker_string_mismatch"; break
                }
                discovered += 1
                if let failure = readBounds(r, string, pair) { status = failure; break }
                offset = r.location
                end = start
            }
        }
        discoveryComplete = offset == 0
        if lines.count == 128 && offset > 0 { status = "line_limit_reached" }
        result["lineRanges"] = lines.sorted { ($0["rangeStart"] as! Int) < ($1["rangeStart"] as! Int) }
        result["coveredUTF16Length"] = total - offset
        result["totalUTF16Length"] = total
        result["lineRangeStatus"] = offset == 0 ? "complete_unverified" : (limitReached ? "query_limit_reached" : status)
        result["trace"] = trace
        return result
    }
}
