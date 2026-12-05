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
    }
    var reads: [Key: CFTypeRef] = [:]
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
            roots[id]=Boundary(element:elements[id],role:role,frame:frame,children:list,footprint:frame,elements:[])
        }
        for row in rows {
            guard let id=row["id"] as? Int, elements.indices.contains(id), let root=owner[id] else { continue }
            roots[root]?.elements.insert(Object(value:elements[id]))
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
    private(set) var hits=0
    private(set) var retainedContainers=0
    private(set) var checkedContainers=0
    private(set) var reason="full_requested"
    var lastReadWasCached=false
    var reusedParagraphs=0
    var refreshedParagraphs=0
    var nativeReads=0
    var nativeFailures=0
    var requiresFullRetry=false

    init(previous: AXPartialReadStore?) { self.previous=previous }

    func prepare(dirty: [CGRect], validate: (AXPartialReadStore.Boundary) -> Bool = AXPartialReads.validate) throws {
        guard let previous else { return }
        reason="no_reusable_containers"
        for boundary in previous.boundaries {
            try (Thread.current.threadDictionary["rearview.ax.cancellation"] as? AXCancellation)?.check()
            guard !dirty.contains(where: { $0.intersects(boundary.footprint) }) else { continue }
            checkedContainers += 1
            if validate(boundary) {
                reusable.formUnion(boundary.elements)
                retainedContainers += 1
            }
        }
        if !reusable.isEmpty { reason="unchanged_containers" }
    }
    private static func validate(_ boundary: AXPartialReadStore.Boundary) -> Bool {
        // Called before installation: never served from the previous native reads.
        let role=get(boundary.element,"AXRole") as? String
        let currentFrame=frame(boundary.element)
        let children=get(boundary.element,"AXChildren") as? [AXUIElement]
        return role == boundary.role && currentFrame == boundary.frame && children.map {
            $0.count == boundary.children.count && zip($0,boundary.children).allSatisfy { CFEqual($0,$1) }
        } == true
    }

    func read(_ element: AXUIElement, name: String, argument: CFTypeRef?, load: () -> (AXError, CFTypeRef?)) -> (AXError, CFTypeRef?) {
        lastReadWasCached=false
        // Visibility and root membership must always reflect the current tree.
        let cacheable = name != "AXUIElementsForSearchPredicate"
        let key=AXPartialReadStore.Key(element:.init(value:element),name:name,argument:argument.map { .init(value:$0) })
        if cacheable, reusable.contains(key.element), let value=previous?.reads[key] {
            hits += 1; lastReadWasCached=true
            // Call sites account a query before entering the native wrapper.
            let count=Thread.current.threadDictionary["rearview.ax.queryCount"] as? Int ?? 0
            Thread.current.threadDictionary["rearview.ax.queryCount"]=max(0,count-1)
            output.reads[key]=value
            return (.success,value)
        }
        let result=load()
        if name == "AXURL", let old=previous?.reads[key], let new=result.1, !CFEqual(old,new) {
            reusable.removeAll(); reason="document_changed"
        }
        nativeReads += 1
        if result.0 != .success {
            nativeFailures += 1
            if result.0 == .invalidUIElement || result.0 == .cannotComplete { requiresFullRetry=true }
        }
        if cacheable, result.0 == .success, let value=result.1, output.reads.count<30000 { output.reads[key]=value }
        return result
    }
    var diagnostics: [String:Any] {
        ["strategy": hits>0 ? "partial":"full", "reason":reason,
         "reusedReads":hits,"nativeReads":nativeReads,"nativeFailures":nativeFailures,
         "checkedContainers":checkedContainers,"reusedContainers":retainedContainers,
         "cachedReads":output.reads.count,"reusedParagraphs":reusedParagraphs,"refreshedParagraphs":refreshedParagraphs]
    }
}
