import Foundation
import CoreGraphics
import NotionAXCore

/// Derives the alignment scope solely from already collected values.
/// IDs are snapshot-local. No AX objects or cross-process queries are retained.
struct AXYomiBody {
    let document: String
    let viewport: CGRect
    let exclusions: [CGRect]
    let paragraphIDs: Set<Int>

    init?(snapshot: AXExtractionSnapshot) {
        guard snapshot.status != .failed, !snapshot.imageViewerActive,
              snapshot.documentSurfaces.count == 1,
              let document = snapshot.documentSurfaces.first, document.dialogBoxes.isEmpty,
              let url = document.url,
              let rows = try? JSONSerialization.jsonObject(with: snapshot.nodes) as? [[String: Any]] else { return nil }
        let nodes = Dictionary(uniqueKeysWithValues: rows.compactMap { row in
            (row["id"] as? Int).map { ($0, row) }
        })
        func classes(_ id: Int) -> [String] { nodes[id]?["domClasses"] as? [String] ?? [] }
        func box(_ id: Int) -> CGRect? {
            guard let value = nodes[id]?["frame"] as? [String: Double],
                  let x = value["x"], let y = value["y"], let w = value["width"], let h = value["height"],
                  [x,y,w,h].allSatisfy(\.isFinite), w > 1, h > 1 else { return nil }
            return CGRect(x:x,y:y,width:w,height:h)
        }
        func chain(_ id: Int) -> [Int] {
            var result: [Int] = [], seen = Set<Int>(), current: Int? = id
            while let id = current, seen.insert(id).inserted {
                result.append(id); current = nodes[id]?["parent"] as? Int
            }
            return result
        }
        func scroller(_ id: Int) -> Int? {
            chain(id).first { classes($0).contains("notion-scroller") && classes($0).contains("vertical") }
        }
        let bodyNodes = Set(document.bodyNodes)
        let fixed = rows.compactMap { row -> Int? in
            guard let id = row["id"] as? Int else { return nil }
            let c = classes(id)
            return c.contains("notion-topbar") || c.contains("notion-sidebar") ||
                c.contains("notion-peek-renderer") || c.contains("sticky-portal-target") ||
                c.contains("notion-text-action-menu") ||
                (row["role"] as? String == "AXWebArea" && row["title"] as? String == "Tab Bar") ? id : nil
        }
        let eligible = snapshot.paragraphUnits.filter { paragraph in
            let ancestry = chain(paragraph.node)
            guard ancestry.contains(where:bodyNodes.contains), !ancestry.contains(where:fixed.contains) else { return false }
            return !ancestry.contains { id in
                let c = classes(id)
                return nodes[id]?["role"] as? String == "AXCell" || c.contains(where: {
                    $0.hasPrefix("notion-collection") || $0.hasPrefix("notion-table") || $0.hasPrefix("notion-simple-table")
                })
            }
        }
        // The outer body scroller must be unambiguous; independent nested
        // scrollers are omitted rather than inheriting another region's shift.
        let roots = Set(document.bodyNodes.compactMap(scroller))
        guard roots.count == 1, let root = roots.first, let viewport = box(root) else { return nil }
        // Chromium retains collapsed sticky portals as 0/1pt frames.
        // They are known empty geometry, not an unknown obstruction.
        var fixedBoxes: [CGRect] = []
        for id in fixed {
            guard let raw = nodes[id]?["frame"] as? [String:Double],
                  let x=raw["x"],let y=raw["y"],let w=raw["width"],let h=raw["height"],
                  [x,y,w,h].allSatisfy(\.isFinite), w>=0,h>=0 else {return nil}
            if w>1 && h>1 {fixedBoxes.append(CGRect(x:x,y:y,width:w,height:h))}
        }
        for id in fixed where classes(id).contains("notion-peek-renderer") {
            guard let peek = box(id), peek.minX >= viewport.midX,
                  !peek.contains(CGPoint(x:viewport.midX,y:viewport.midY)) else { return nil }
        }
        let paragraphs = Set(eligible.filter { scroller($0.node) == root }.map(\.node))
        guard !paragraphs.isEmpty else { return nil }
        self.document = url; self.viewport = viewport
        exclusions = fixedBoxes; paragraphIDs = paragraphs
    }
}
