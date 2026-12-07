import AppKit
import ApplicationServices

/// Queue-confined native read cache. Serialized node IDs never identify live AX objects.
/// Replaying native reads rebuilds the normal dense IDs and all derived clipping each time.
package final class AXPartialReadStore {
    struct Object: Hashable {
        let value: CFTypeRef
        static func == (a: Self, b: Self) -> Bool { CFEqual(a.value, b.value) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(value)) }
    }
    struct Key: Hashable {
        let element: Object
        let name: String
        let argument: Object?
    }
    struct Boundary {
        let element: AXUIElement
        let role: String
        let frame: CGRect
        let children: [AXUIElement]
        var footprint: CGRect
        var elements: Set<Object>
        var movesWithBody = false
    }
    var reads: [Key: CFTypeRef] = [:]
    var coordinateObservations: [Key: AXCoordinateObservation] = [:]
    var boundaries: [Boundary] = []

    func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        reads[Key(element: Object(value: element), name: name, argument: nil)]
    }
    func finish(rows: [[String: Any]], elements: [AXUIElement], paragraphs: [[String: Any]]) {
        var children: [Int: [Int]] = [:]
        for row in rows {
            if let parent = row["parent"] as? Int, let id = row["id"] as? Int { children[parent, default: []].append(id) }
        }
        func box(_ value: Any?) -> CGRect? {
            guard let v = value as? [String: Double], let x=v["x"], let y=v["y"], let w=v["width"], let h=v["height"],
                  [x,y,w,h].allSatisfy(\.isFinite), w>0, h>0 else { return nil }
            return CGRect(x:x,y:y,width:w,height:h)
        }
        // Only semantic blocks/text owners; never cache a document, floating surface,
        // or generic group as an opaque subtree. Unknown structures remain freshly read.
        let blocks: Set<String> = ["notion-text-block", "notion-header-block", "notion-sub_header-block",
            "notion-sub_sub_header-block", "notion-bulleted_list-block", "notion-numbered_list-block",
            "notion-to_do-block", "notion-callout-block", "notion-code-block", "notion-table-view-cell"]
        let paragraphOwners=Set(paragraphs.compactMap { $0["node"] as? Int })
        var owner: [Int: Int] = [:]
        var roots: [Int: Boundary] = [:]
        for row in rows {
            guard let id=row["id"] as? Int, elements.indices.contains(id) else { continue }
            if let parent=row["parent"] as? Int, let root=owner[parent] { owner[id]=root; continue }
            let role=row["role"] as? String ?? ""
            let classes=Set(row["domClasses"] as? [String] ?? [])
            let textOwner = paragraphOwners.contains(id) && role == "AXTextArea" && !(children[id] ?? []).isEmpty &&
                !(children[id] ?? []).contains { rows[$0]["role"] as? String == "AXTextArea" }
            guard !blocks.isDisjoint(with:classes) || textOwner || role == "AXCell",
                  let frame=box(row["frame"]),
                  let list=value(elements[id], "AXChildren") as? [AXUIElement] else { continue }
            // A text owner containing other text owners is an editor, not a paragraph.
            if textOwner {
                var stack=children[id] ?? [], nested=false
                while let n=stack.popLast() {
                    if rows[n]["role"] as? String == "AXTextArea" { nested=true; break }
                    stack += children[n] ?? []
                }
                if nested { continue }
            }
            owner[id]=id
            var cursor: Int? = id, body = false, excluded = false
            while let n = cursor {
                let classes = Set(rows[n]["domClasses"] as? [String] ?? [])
                body = body || classes.contains("notion-selectable")
                excluded = excluded || !classes.isDisjoint(with:["notion-sidebar", "notion-topbar", "notion-peek-renderer", "notion-overlay-container", "sticky-portal-target", "notion-table-view-header-row"]) ||
                    rows[n]["subrole"] as? String == "AXApplicationDialog" || rows[n]["surfaceKind"] != nil
                cursor = rows[n]["parent"] as? Int
            }
            roots[id]=Boundary(element:elements[id],role:role,frame:frame,children:list,footprint:frame,elements:[],movesWithBody:body && !excluded)
        }
        for row in rows {
            guard let id=row["id"] as? Int, elements.indices.contains(id), let root=owner[id] else { continue }
            // Chromium clamps invisible descendants to zero/edge boxes. Their
            // AX position is not a document coordinate that can be translated.
            // Keep traversing the cached parent but read these elements fresh.
            let rawFrame=row["frame"] as? [String:Double]
            if rawFrame == nil || (rawFrame?["width"] ?? 0) > 1 && (rawFrame?["height"] ?? 0) > 1 {
                roots[root]?.elements.insert(Object(value:elements[id]))
            }
            if let f=box(row["frame"]) { var b=roots[root]!; b.footprint=b.footprint.union(f); roots[root]=b }
        }
        for paragraph in paragraphs {
            guard let id=paragraph["node"] as? Int else { continue }
            let members=(paragraph["members"] as? [Int] ?? []) + [id]
            let affected=Set(members.compactMap { owner[$0] })
            // Cross-boundary paragraphs must be invalidated together.
            var footprint=box(paragraph["originalBox"] ?? paragraph["box"]) ?? .null
            if let right=paragraph["layoutExpansionRight"] as? Double, right.isFinite, !footprint.isNull {
                footprint.size.width=max(footprint.width,right-footprint.minX)
            }
            for key in ["lineRanges", "visibleBoxes", "displayBoxes", "occlusionBoxes"] {
                for item in paragraph[key] as? [[String:Any]] ?? [] {
                    if let f=box(item["box"] ?? item) { footprint=footprint.union(f) }
                }
            }
            for root in affected { var b=roots[root]!; b.footprint=b.footprint.union(footprint); roots[root]=b }
        }
        boundaries=roots.keys.sorted().compactMap { roots[$0] }
    }
}

/// Installed only around one collector invocation on the native serial queue.
package final class AXPartialReads {
    static let threadKey = "rearview.ax.partialReads"
    static var current: AXPartialReads? { Thread.current.threadDictionary[threadKey] as? AXPartialReads }
    let output = AXPartialReadStore()
    let previous: AXPartialReadStore?
    var reusable = Set<AXPartialReadStore.Object>()
    let scroll: AXScrollReuse?
    private var offsets: [AXPartialReadStore.Object: CGFloat] = [:]
    private(set) var movedContainers = 0
    private(set) var hits=0
    private(set) var retainedContainers=0
    private(set) var checkedContainers=0
    private(set) var reason="full_requested"
    var lastReadWasCached=false
    var reusedParagraphs=0
    var refreshedParagraphs=0
    private var sameCollectionDuplicates: [String:Int] = [:]
    private var sameCollectionDuplicateSeconds: [String:Double] = [:]
    var nativeReads=0
    var nativeFailures=0
    var requiresFullRetry=false
    // Bounded, content-free evidence from existing calls; never query AX to diagnose a failure.
    private var nativeFailureSamples: [[String:Any]] = []
    private var retryTriggerCount = 0
    private var failureCounts: [String:Int] = [:]
    private let tracing: Bool
    private var traceNodes: [[String:Any]] = []
    private var traceContainers: [[String:Any]] = []
    private var traceElements: [Set<AXPartialReadStore.Object>] = []
    private var traceNative: [AXPartialReadStore.Object:Int] = [:]
    private var traceHits: [AXPartialReadStore.Object:Int] = [:]

    init(previous: AXPartialReadStore?, scroll: AXScrollReuse? = nil, tracing: Bool = false) {
        self.previous=previous; self.scroll=scroll; self.tracing=tracing
    }

    func prepare(dirty: [CGRect]) throws {
        guard let previous else { return }
        reason="no_reusable_containers"
        // Group once, rather than scanning the entire read store per boundary.
        let entries = scroll == nil ? [:] : Dictionary(grouping: previous.reads, by: { $0.key.element })
        for boundary in previous.boundaries {
            try (Thread.current.threadDictionary["rearview.ax.cancellation"] as? AXCancellation)?.check()
            var footprint = boundary.footprint
            var dy: CGFloat = 0
            var retained = false
            let original = footprint
            var decision = "stationary_reuse"
            defer {
                if tracing {
                    let projected=scroll.map { boundary.movesWithBody && $0.isValid ? original.offsetBy(dx:0,dy:$0.deltaY) : original } ?? original
                    traceContainers.append(["index":traceContainers.count,"rect":[footprint.minX,footprint.minY,footprint.width,footprint.height],"sourceRect":[original.minX,original.minY,original.width,original.height],"projectedRect":[projected.minX,projected.minY,projected.width,projected.height],"kind":retained ? "reused":"invalidated","deltaY":dy,"reason":decision,"movesWithBody":boundary.movesWithBody])
                    traceElements.append(boundary.elements)
                }
            }
            if let scroll {
                decision = "invalid_scroll"
                guard scroll.isValid else { continue }
                if footprint.intersects(scroll.body) {
                    decision = "outside_observed_motion"
                    guard footprint.maxX > scroll.body.minX, footprint.minX < scroll.body.maxX else { continue }
                    decision = "not_moving_body"
                    guard boundary.movesWithBody else { continue }
                    // body is the image-validated motion region, not an AX clipping
                    // viewport. Horizontal overflow is harmless for vertical motion.
                    // Preserve the entire footprint and both vertical edge guards.
                    let top=scroll.body.minY+1, bottom=scroll.body.maxY-1
                    decision = "vertical_source_edge"
                    guard footprint.minY >= top, footprint.maxY <= bottom else { continue }
                    dy = scroll.deltaY
                    footprint = footprint.offsetBy(dx:0,dy:dy)
                    decision = "vertical_destination_edge"
                    guard footprint.minY >= top, footprint.maxY <= bottom else { continue }
                    decision = "unknown_coordinate"
                    guard boundary.elements.allSatisfy({ element in
                        (entries[element] ?? []).allSatisfy { Self.moved($0.value,key:$0.key,dy:dy) != nil }
                    }) else { continue }
                    decision = "scroll_reuse"
                } else if boundary.movesWithBody {
                    // Outside the observed motion region cannot be called stationary
                    // merely because we have no pixels there to validate its motion.
                    decision = "outside_observed_motion"
                    continue
                }
            }
            if dirty.contains(where: { $0.intersects(footprint) }) {
                decision = "dirty_overlap"
                continue
            }
            checkedContainers += 1 // In-memory candidate checks; no live boundary queries.
            reusable.formUnion(boundary.elements)
            if dy != 0 {
                movedContainers += 1
                for element in boundary.elements { offsets[element] = dy }
            }
            retainedContainers += 1
            retained = true
        }
        if !reusable.isEmpty { reason=scroll == nil ? "unchanged_containers" : "scroll_reuse" }
    }

    private static func moved(_ value:CFTypeRef, key:AXPartialReadStore.Key, dy:CGFloat) -> CFTypeRef? {
        if key.name.hasPrefix("multiple:"), let names=key.argument?.value as? [String], let values=value as? [Any], names.count == values.count {
            var output:[Any] = []
            for (name,v) in zip(names,values) {
                let entry=AXPartialReadStore.Key(element:key.element,name:name,argument:nil)
                guard let adjusted=moved(v as CFTypeRef,key:entry,dy:dy) else { return nil }
                output.append(adjusted)
            }
            return output as CFArray
        }
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return value }
        let ax=value as! AXValue
        switch AXValueGetType(ax) {
        case .cgPoint:
            guard key.name == "AXPosition" else { return nil }
            var p=CGPoint.zero
            guard AXValueGetValue(ax,.cgPoint,&p) else { return nil }
            p.y += dy
            return AXValueCreate(.cgPoint,&p)
        case .cgRect:
            guard ["AXFrame","AXBoundsForRange","AXBoundsForTextMarkerRange"].contains(key.name) else { return nil }
            var r=CGRect.zero
            guard AXValueGetValue(ax,.cgRect,&r) else { return nil }
            r.origin.y += dy
            return AXValueCreate(.cgRect,&r)
        default: return value // Sizes, ranges and errors are not screen positions.
        }
    }

    func coordinateDisplacement(for element: AXPartialReadStore.Object) -> CGFloat {offsets[element] ?? 0}

    func read(_ element: AXUIElement, name: String, argument: CFTypeRef?, load: () -> (AXError, CFTypeRef?)) -> (AXError, CFTypeRef?) {
        lastReadWasCached=false
        // Visibility and root membership must always reflect the current tree.
        let cacheable = name != "AXUIElementsForSearchPredicate"
        let key=AXPartialReadStore.Key(element:.init(value:element),name:name,argument:argument.map { .init(value:$0) })
        if cacheable, reusable.contains(key.element), let original=previous?.reads[key],
           let value = offsets[key.element].flatMap({ Self.moved(original,key:key,dy:$0) }) ?? (offsets[key.element] == nil ? original : nil) {
            if tracing { traceHits[key.element,default:0] += 1 }
            hits += 1; lastReadWasCached=true
            // Call sites account a query before entering the native wrapper.
            let count=Thread.current.threadDictionary["rearview.ax.queryCount"] as? Int ?? 0
            Thread.current.threadDictionary["rearview.ax.queryCount"]=max(0,count-1)
            output.reads[key]=value
            return (.success,value)
        }
        let duplicate = argument == nil && ["AXRole", "AXSubrole", "AXDOMClassList"].contains(name) && output.reads[key] != nil
        let duplicateStarted = duplicate ? DispatchTime.now().uptimeNanoseconds : 0
        let result=load()
        if duplicate {
            sameCollectionDuplicates[name, default:0] += 1
            sameCollectionDuplicateSeconds[name, default:0] += Double(DispatchTime.now().uptimeNanoseconds-duplicateStarted)/1_000_000_000
        }
        if name == "AXURL", let old=previous?.reads[key], let new=result.1, !CFEqual(old,new) {
            reusable.removeAll(); reason="document_changed"
        }
        if tracing { traceNative[key.element,default:0] += 1 }
        nativeReads += 1
        if result.0 != .success {
            nativeFailures += 1
            let triggersRetry = result.0 == .invalidUIElement || result.0 == .cannotComplete
            if triggersRetry { requiresFullRetry=true; retryTriggerCount += 1 }
            let context = reusable.contains(key.element) ? "reuse_candidate" : "fresh_element"
            let category = "\(name):\(result.0.rawValue):\(context)"
            failureCounts[category, default:0] += 1
            if nativeFailureSamples.count < 24 {
                nativeFailureSamples.append(["attribute":name,"errorCode":result.0.rawValue,
                    "nativeReadOrdinal":nativeReads,"context":context,
                    "hadCachedValue":previous?.reads[key] != nil,"parameterized":argument != nil,
                    "triggersFullRetry":triggersRetry])
            }
        }
        if cacheable, result.0 == .success, let value=result.1, output.reads.count<30000 { output.reads[key]=value }
        return result
    }
    func observeNodes(rows:[[String:Any]],elements:[AXUIElement]) {
        guard tracing else { return }
        traceNodes = rows.compactMap { row in
            guard let id=row["id"] as? Int,elements.indices.contains(id),let frame=row["frame"] as? [String:Double] else { return nil }
            let key=AXPartialReadStore.Object(value:elements[id])
            let native=traceNative[key] ?? 0, hits=traceHits[key] ?? 0
            return ["node":id,"frame":frame,"nativeReads":native,"hits":hits]
        }
    }
    /// Preserve this before replacing the read store for a full retry. Deliberately
    /// excludes tree/geometry/text arrays, even when refresh tracing is enabled.
    func fallbackEvidence(status: AXCollectionStatus?, metadata: Data? = nil, elapsedSeconds: Double,
                          error: NSError? = nil) -> [String:Any] {
        let incomplete = status.map { $0 != .complete } ?? false
        var triggers: [String] = []
        if error != nil { triggers.append("collection_error") }
        if requiresFullRetry { triggers.append("native_query_error") }
        if incomplete { triggers.append("incomplete_snapshot") }
        var value: [String:Any] = ["schemaVersion":1,"triggers":triggers,
            "status":status?.rawValue ?? "not_returned","elapsedSeconds":elapsedSeconds,
            "requiresFullRetry":requiresFullRetry,"retryTriggerCount":retryTriggerCount,
            "nativeFailureCounts":failureCounts,"nativeFailureSamples":nativeFailureSamples,
            "omittedNativeFailures":max(0,nativeFailures-nativeFailureSamples.count)]
        value["collection"] = diagnostics.filter { !["traceContainers","traceNodes"].contains($0.key) }
        if let metadata, let fields = (try? JSONSerialization.jsonObject(with:metadata)) as? [String:Any] {
            for key in ["collectionStopReasons","rangeLimitReached","truncated","activationReadinessReasons"] {
                value[key] = fields[key]
            }
        }
        if let error { value["errorDomain"]=error.domain; value["errorCode"]=error.code }
        return value
    }
    static func appendFallback(_ evidence: [String:Any], to fields: inout [String:String]) {
        var attempts = fields["partialFallbackAttempts"].flatMap { $0.data(using:.utf8) }
            .flatMap { try? JSONSerialization.jsonObject(with:$0) as? [[String:Any]] } ?? []
        attempts.append(evidence)
        if let data = try? JSONSerialization.data(withJSONObject:attempts,options:[.sortedKeys]),
           let json = String(data:data,encoding:.utf8) { fields["partialFallbackAttempts"]=json }
        // Flatten only fixed labels and numeric/boolean counters as well: these
        // survive the performance-only export's content-free allowlist.
        let prefix = "partialFallback.\(attempts.count)."
        fields["partialFallbackCount"]=String(attempts.count)
        fields[prefix+"status"]=evidence["status"] as? String ?? "unknown"
        for key in ["elapsedSeconds","requiresFullRetry","retryTriggerCount","omittedNativeFailures"] {
            if let value=evidence[key] as? NSNumber { fields[prefix+key]=value.stringValue }
        }
        let triggers=evidence["triggers"] as? [String] ?? []
        for key in ["collection_error","native_query_error","incomplete_snapshot"] {
            fields[prefix+key]=String(triggers.contains(key))
        }
        if let counters=evidence["collection"] as? [String:Any] {
            for (key,value) in counters {
                if let number=value as? NSNumber { fields[prefix+key]=number.stringValue }
            }
        }
        if let stops=evidence["collectionStopReasons"] as? [String:Any] {
            for (key,value) in stops {
                if let number=value as? NSNumber { fields[prefix+"stop."+key]=number.stringValue }
            }
        }
        for (index,sample) in (evidence["nativeFailureSamples"] as? [[String:Any]] ?? []).enumerated() {
            let key=prefix+"failure.\(index)."
            fields[key+"api"]=sample["attribute"] as? String
            fields[key+"reuseCandidate"]=String(sample["context"] as? String == "reuse_candidate")
            for name in ["errorCode","nativeReadOrdinal","hadCachedValue","parameterized","triggersFullRetry"] {
                if let value=sample[name] as? NSNumber { fields[key+name]=value.stringValue }
            }
        }
    }
    var diagnostics: [String:Any] {
        var result: [String:Any] = ["strategy": hits>0 ? (scroll == nil ? "partial":"scroll"):"full", "reason":reason,
         "movedContainers":movedContainers,"scrollDeltaY":scroll?.deltaY ?? 0,
         "reusedReads":hits,"nativeReads":nativeReads,"nativeFailures":nativeFailures,
         "checkedContainers":checkedContainers,"reusedContainers":retainedContainers,
         "cachedReads":output.reads.count,"reusedParagraphs":reusedParagraphs,"refreshedParagraphs":refreshedParagraphs]
        result["sameCollectionDuplicateReads"] = sameCollectionDuplicates
        result["sameCollectionDuplicateSeconds"] = sameCollectionDuplicateSeconds
        if tracing {
            result["reuseDecisions"] = Dictionary(grouping:traceContainers,by:{$0["reason"] as? String ?? "unknown"}).mapValues(\.count)
            result["traceNodes"] = traceNodes
            result["traceContainers"] = traceContainers.enumerated().map { index, item in
                var item=item
                item["nativeReads"]=traceElements[index].reduce(0) { $0+(traceNative[$1] ?? 0) }
                item["hits"]=traceElements[index].reduce(0) { $0+(traceHits[$1] ?? 0) }
                return item
            }
        }
        return result
    }
}
