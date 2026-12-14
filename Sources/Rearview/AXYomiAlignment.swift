import AppKit
import NotionAXCore

/// Capture-local matching policy. No image-template cache, historical reference,
/// AX handles, or nearby-box search. Evidence is taken from this capture.
enum AXYomiMatching {
    struct Source { let node, line: Int; let text: String; let y, height: Double }
    struct Match: Codable, Equatable { let detection, node, line: Int; let dy: Double; var startsSourceLine: Bool? = nil }
    static func normalized(_ text: String) -> String { text.filter { !$0.isWhitespace } }
    static func matches(sources: [Source], lines: [(Int,YomiOCRResult.Line)], originY: Double) -> [Match] {
        let native=sources.map { ($0,normalized($0.text)) }
        return lines.compactMap { index,line in
            let words=line.Words
            let texts=[normalized(words.map(\.Text).joined())] + words.map { normalized($0.Text) }.sorted { $0.count > $1.count }
            for text in texts where text.count >= 8 {
                let hits=native.filter { $0.1.contains(text) }
                guard hits.count == 1, let hit=hits.first,
                      hit.1.components(separatedBy:text).count == 2 else {continue}
                // AX includes line leading. Use the fitted ink, not the padded
                // detector crop. Both measurements are already in points.
                let ink = line.textBox
                guard ink.Max.Y > ink.Min.Y, hit.0.height > 0 else { continue }
                let inkCenter = (Double(ink.Min.Y) + Double(ink.Max.Y)) * 0.5
                let dy = originY + inkCenter - (hit.0.y + hit.0.height * 0.5)
                guard dy.isFinite else { continue }
                return Match(detection:index,node:hit.0.node,line:hit.0.line,dy:dy,startsSourceLine:hit.1.hasPrefix(text))
            }
            return nil
        }
    }
    static func displacement(_ matches: [Match]) -> Double? { solution(matches)?.dy }
    static func solution(_ matches: [Match]) -> (dy:Double,matches:[Match])? {
        var clusters: [[Match]] = []
        for p in matches {
            let c=matches.filter { abs($0.dy-p.dy)<=4 }
            let detections=Set(c.map { $0.detection }).count
            let identities=Set(c.map { "\($0.node):\($0.line)" }).count
            if detections>=3 && identities>=3 && Double(c.count)>=Double(matches.count)*0.75 {clusters.append(c)}
        }
        func median(_ values:[Double])->Double { let s=values.sorted();return (s[(s.count-1)/2]+s[s.count/2])/2 }
        let medians=clusters.map { median($0.map(\.dy)) }
        guard let lo=medians.min(),let hi=medians.max(),hi-lo<=4,
              let best=clusters.max(by:{$0.count<$1.count}) else {return nil}
        return (median(best.map(\.dy)),best)
    }

}

final class AXYomiAlignment: @unchecked Sendable {
    struct Result: @unchecked Sendable {
        var snapshot: AXExtractionSnapshot?
        var reason: String
        var dy: Double? = nil
        var selected = 0, matches: [AXYomiMatching.Match] = []
        var inliers: [AXYomiMatching.Match] = []
        var wallMs = 0.0
        var correctionMs = 0.0
        var recognitionStrategy = "full"
        var recognitionFallback = ""
        var recognizedRegions: [CGRect] = []
        var reusedLines = 0
        var recognitionCalls = 0
        var recognitionReference: UInt64?
        var corrections: [AXYomiTemporalCorrection.Record] = []
        var fields: [String:String] { ["alignment":"ink_center","recognitionStrategy":recognitionStrategy,"recognitionReferenceFrameID":recognitionReference.map(String.init) ?? "","newLines":String(selected-reusedLines),"recognitionFallback":recognitionFallback,"reusedLines":String(reusedLines),"recognitionCalls":String(recognitionCalls),"recognitionArea":String(recognizedRegions.reduce(0){$0+$1.width*$1.height}),"reason":reason,"dy":dy.map(String.init(describing:)) ?? "", "selected":String(selected),"matches":String(matches.count),"wallMs":String(wallMs),"correctionMs":String(correctionMs),"individualCoordinates":String(corrections.count)] }
    }
    struct Prepared: @unchecked Sendable {
        var result: Result
        var lines: [(Int,YomiOCRResult.Line)] = []
        var recognition: AXYomiRecognition.Output?
    }
    // A separate instance avoids waiting behind supplemental image OCR work.
    private let recognition: AXYomiRecognition
    init(ocr: YomiOCR = YomiOCR()) {
        recognition=AXYomiRecognition { image,scale in try await ocr.recognize(image,scale:scale).lines ?? [] }
    }
    func clearRecognition() {recognition.clear()}
    func commitRecognition(_ prepared: Prepared) {if let output=prepared.recognition {recognition.commit(output)}}
    /// Capture edges are independently rounded to pixels, so their size may
    /// differ from logical size * scale by up to one pixel on either axis.
    /// Keep the capture engine's scale rather than inferring it from that size.
    static func recognitionScale(pixels: CGSize, selection: CGSize, captureScale: Double) -> Double? {
        guard [pixels.width,pixels.height,selection.width,selection.height].allSatisfy({ $0.isFinite && $0 > 0 }),
              captureScale.isFinite, captureScale >= 1,
              abs(Double(pixels.width)-Double(selection.width)*captureScale) <= 1.000001,
              abs(Double(pixels.height)-Double(selection.height)*captureScale) <= 1.000001 else { return nil }
        return captureScale
    }
    func prepare(image: CGImage, selection: CGRect, captureScale: Double, reuseKey: String? = nil, frameID: UInt64 = 0, plan: AXYomiRecognition.Plan? = nil) async -> Prepared {
        let start = CFAbsoluteTimeGetCurrent()
        guard selection.width > 0, selection.height > 0 else { return Prepared(result: Result(reason:"invalid_selection")) }
        guard let scale = Self.recognitionScale(pixels:CGSize(width:image.width,height:image.height),
            selection:selection.size,captureScale:captureScale) else {
            return Prepared(result:Result(reason:"scale_mismatch"))
        }
        do {
            let output=try await recognition.prepare(image:image,scale:scale,key:reuseKey.map {"\($0):\(selection)"},frame:frameID,plan:plan)
            var result=Result(reason:"prepared")
            result.selected=output.lines.count
            result.recognitionStrategy=output.strategy
            result.recognitionFallback=output.fallback
            result.recognizedRegions=output.regions
            result.reusedLines=output.reused
            result.recognitionCalls=output.calls
            result.recognitionReference=output.reference
            result.wallMs=(CFAbsoluteTimeGetCurrent()-start)*1000
            return Prepared(result:result,lines:Array(output.lines.enumerated()),recognition:output)
        } catch {return Prepared(result:Result(reason:Task.isCancelled ? "cancelled":"ocr_unavailable"))}
    }

    /// Require actual reuse of unchanged AX containers. An unconfirmed
    /// scroll, a failed comparison or a fallback to full AX is not evidence.
    static func isLocalReuse(strategy: String?, scroll: AXScrollReuse?, changes: [CGRect], selection: CGRect) -> Bool {
        guard strategy == "partial", scroll == nil, !changes.isEmpty else { return false }
        let limit = selection.width * selection.height * 0.25
        var area: CGFloat = 0
        for rect in changes {
            area += rect.width * rect.height
            if area > limit { return false }
        }
        return area > 0
    }

    func complete(_ prepared: Prepared, snapshot: AXExtractionSnapshot, selection: CGRect, localReuse: Bool = false) async -> Result {
        await Task.detached(priority:.userInitiated) { self.finish(prepared,snapshot:snapshot,selection:selection,localReuse:localReuse) }.value
    }
    func finish(_ prepared: Prepared, snapshot: AXExtractionSnapshot, selection: CGRect, localReuse: Bool = false) -> Result {
        var r=prepared.result
        guard r.reason=="prepared" else {return r}
        guard let body=AXYomiBody(snapshot:snapshot) else {r.reason="body_unavailable";return r}
        let start=CFAbsoluteTimeGetCurrent()
        let sources=snapshot.paragraphUnits.filter {body.paragraphIDs.contains($0.node)}.flatMap { p in p.lineRanges.enumerated().map { i,l in AXYomiMatching.Source(node:p.node,line:i,text:l.text,y:l.box.y,height:l.box.height) } }
        r.matches=AXYomiMatching.matches(sources:sources,lines:prepared.lines,originY:selection.minY)
        do {
            let plan=AXYomiTemporalCorrection(snapshot:snapshot,body:body,matches:r.matches)
            if localReuse && plan.agreesWithNativeGeometry(matches: r.matches) {
                // Keep the exact native snapshot, including its clips. This
                // also avoids rebuilding the geometry on small local edits.
                r.reason = "stationary_native"
                r.inliers = r.matches
            } else if plan.hasObservations {
                if !plan.direct.isEmpty {
                    r.snapshot=try AXYomiGeometry.applying(0,body:body,to:snapshot,plan:plan,record:{r.corrections.append($0)})
                }
                r.inliers=r.matches.filter {plan.direct[.init(node:$0.node,line:$0.line)] != nil}
                r.reason=plan.direct.isEmpty ? "no_individual_evidence":"matched_individual"
            } else if let solution = AXYomiMatching.solution(r.matches) {
                r.dy = solution.dy
                r.inliers = solution.matches
                r.snapshot = try AXYomiGeometry.applying(solution.dy, body: body, to: snapshot)
                r.reason = "matched"
            }
            else {r.reason="insufficient_or_conflicting_evidence"}
        } catch {r.reason="error:\(error)"}
        r.correctionMs=(CFAbsoluteTimeGetCurrent()-start)*1000
        r.wallMs+=r.correctionMs
        return r
    }
}
