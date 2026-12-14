import Foundation

/// Independent of content payload retention. Only numeric values, UUIDs and fixed labels cross this boundary.
struct DiagnosticPerformance: Codable, Sendable {
    var schemaVersion = 1
    var maximumFrames = 512
    var maximumEstimatedBytes = 8*1024*1024
    var maximumAgeSeconds = 300
    var axAPIBucketUpperMilliseconds: [Double?] = [0.1,0.5,1,5,20,100,350,nil]
    var droppedRecords = 0
    var records: [DiagnosticEvent] = []
    var coverageStart: Date? { records.first?.date }
    var coverageEnd: Date? { records.last?.date }
}

struct DiagnosticPerformanceHistory {
    static let maximumFrames = 512, maximumBytes = 8*1024*1024
    private var entries: [(DiagnosticEvent,Int,String)?] = []
    private var head = 0, bytes = 0, dropped = 0
    private var groups: [String:Int] = [:]
    static let labels: Set<String> = ["single","multi","leaf_fallback","forward","reverse","empty","newlines","whitespace","whitespace_newlines","text","api_error","missing_value","wrong_type","conversion_failed","nonfinite","nonpositive","query_limit","deadline","tree_metadata","not_executed","missing_or_wrong_type","invalid_geometry","stale_or_cancelled","stale_ocr","unretained_failure","superseded_request","queue","translating","structure","ax","ocr","realtime","refinement","pending","completed","cancelled","failed","partial","complete","translated","recognizing","preparing","foreground","prefetch","followup","initial","cache","inflight","true","false","unknown","unavailable","other","geometry","reused","title","request","initialization","window_mapping","tree","visibility","paragraph_lines","occlusion","foreground_style","code_ranges","image_regions","document_surfaces","metadata","serialization","provider_serialization","readiness_wait","finished","no_retryable_missing_data","final_attempt_exhausted"]
    static let apiNames: Set<String> = ["AXAttributedStringForRange","AXAttributedStringForTextMarkerRange","AXBoundsForRange","AXBoundsForTextMarkerRange","AXChildren","AXDOMClassList","AXLineTextMarkerRangeForTextMarker","AXManualAccessibility","AXManualAccessibilitySet","AXMultipleAttributes","AXNextLineEndTextMarkerForTextMarker","AXNextTextMarkerForTextMarker","AXParent","AXPosition","AXPreviousLineStartTextMarkerForTextMarker","AXPreviousTextMarkerForTextMarker","AXRole","AXSetMessagingTimeout","AXSize","AXStringForTextMarkerRange","AXSubrole","AXTextMarkerNodeDebugDescription","AXTextMarkerRangeForUIElement","AXTitle","AXUIElementForTextMarker","AXUIElementsForSearchPredicate","AXURL","AXValue","AXWindows"]
    private static let detectorReasons: Set<String> = [
        "initial", "size", "grid", "subcell", "identical", "caret_candidate", "caret_blink",
        "caret_return", "persistent_bar", "grid_only", "grid_unavailable",
        "sample_equal", "sample_quiet", "sample_change", "small_area", "isolated_samples",
        "local_detail", "grid_quiet", "diffuse_noise"
    ]
    private static let refreshChoices: [String:Set<String>] = [
        "trigger": ["ax_settle", "refinement", "user", "hybrid_confirmation", "automatic"],
        "style": ["progressive", "atomic"], "mode": ["ax", "ocr"],
        "provider": ["vision", "yomi", "hybrid"]
    ]
    static func sanitized(_ event:DiagnosticEvent) -> DiagnosticEvent? {
        let prefixes = ["ax.","translation.","render.","display.","processing.","capture.","frame.","change.","result.","ocr.","failure"]
        guard event.name == "refresh.request" || prefixes.contains(where:{event.name.hasPrefix($0)}), safeKey(event.name) else { return nil }
        let fields = event.fields.filter { key,value in
            guard safeKey(key),value.count <= 128 else { return false }
            if event.name == "ax.settle.started", key == "input" { return value == "stream" || value == "still" }
            if event.name == "refresh.request" { return (key == "frameID" && UInt64(value) != nil) || refreshChoices[key]?.contains(value) == true }
            if event.name == "change.analyzed" {
                if key == "reason" { return detectorReasons.contains(value) }
                if key == "sensitivity" { return ChangeSensitivity(rawValue: value) != nil }
                if key == "kind" { return ["initial","unchanged","localOrScroll","scroll","sceneChange"].contains(value) }
            }
            return (Double(value).map { $0.isFinite } ?? false) || UUID(uuidString:value) != nil || labels.contains(value) || key.hasSuffix(".api") && apiNames.contains(value)
        }
        return DiagnosticEvent(sequence:event.sequence,date:event.date,uptime:event.uptime,name:event.name,frame:event.frame,fields:fields)
    }
    private static func safeKey(_ key:String) -> Bool {
        !key.isEmpty && key.utf8.count < 160 && key.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [46,95,43].contains($0) }
    }
    mutating func append(_ original:DiagnosticEvent) {
        guard let event=Self.sanitized(original) else { return }
        let size=512+event.name.utf8.count+event.fields.reduce(0){$0+$1.key.utf8.count+$1.value.utf8.count+128}
        let group=event.frame?.uuidString ?? event.fields["frameID"].map { "capture-"+$0 } ?? "session"
        entries.append((event,size,group));bytes += size;groups[group,default:0] += 1
        trim(now:event.date)
    }
    private mutating func trim(now:Date) {
        while head < entries.count && (bytes > Self.maximumBytes || groups.count > Self.maximumFrames || entries[head]!.0.date < now.addingTimeInterval(-300)) {
            let entry=entries[head]!;entries[head]=nil;head += 1;bytes -= entry.1;dropped += 1
            groups[entry.2,default:1] -= 1
            if groups[entry.2]==0 { groups.removeValue(forKey:entry.2) }
        }
        if head > 1024 && head > entries.count/2 { entries.removeFirst(head);head=0 }
    }
    mutating func snapshot(now:Date) -> DiagnosticPerformance {
        trim(now:now)
        return .init(droppedRecords:dropped,records:entries.dropFirst(head).compactMap { $0?.0 })
    }
}
