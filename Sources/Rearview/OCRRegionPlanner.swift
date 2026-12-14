import CoreGraphics

/// Pixel-space spatial lookup. Boxes spanning cells are registered in every cell.
struct OCRBoxGrid {
    private struct Cell: Hashable { let x: Int; let y: Int }
    private var cells: [Cell: Set<Int>] = [:]
    private(set) var boxes: [CGRect]
    let cellSize: CGFloat

    init(boxes: [CGRect], cellSize: CGFloat = 64) {
        self.boxes = boxes
        self.cellSize = max(1, cellSize)
        for (id, box) in boxes.enumerated() {
            for cell in keys(box) { cells[cell, default: []].insert(id) }
        }
    }

    /// Preserve cell memberships of retained geometry; only new boxes need spatial registration.
    func updating(boxes newBoxes: [CGRect], retained: [Int: Int]) -> OCRBoxGrid {
        var result = OCRBoxGrid(boxes: [], cellSize: cellSize)
        result.boxes = newBoxes
        for (cell, ids) in cells {
            let mapped = Set(ids.compactMap { retained[$0] })
            if !mapped.isEmpty { result.cells[cell] = mapped }
        }
        let retainedNew = Set(retained.values)
        for id in newBoxes.indices where !retainedNew.contains(id) {
            for cell in result.keys(newBoxes[id]) { result.cells[cell, default: []].insert(id) }
        }
        return result
    }

    private func keys(_ rect: CGRect) -> [Cell] {
        guard !rect.isNull, !rect.isEmpty, rect.minX.isFinite, rect.maxX.isFinite,
              rect.minY.isFinite, rect.maxY.isFinite else { return [] }
        let x0 = Int(floor(rect.minX / cellSize)), x1 = Int(ceil(rect.maxX / cellSize)) - 1
        let y0 = Int(floor(rect.minY / cellSize)), y1 = Int(ceil(rect.maxY / cellSize)) - 1
        guard x0 <= x1, y0 <= y1 else { return [] }
        return (y0...y1).flatMap { y in (x0...x1).map { Cell(x: $0, y: y) } }
    }

    func intersecting(_ rect: CGRect) -> Set<Int> {
        var candidates = Set<Int>()
        for cell in keys(rect) { candidates.formUnion(cells[cell] ?? []) }
        return Set(candidates.filter { boxes[$0].intersects(rect) })
    }
}

struct OCRRegionPlan {
    let regions: [CGRect]
    let replaced: Set<Int>
}

enum OCRRegionPlanner {
    /// Computes closure: no retained old box may straddle a replacement region.
    /// nil means the bounded partial plan became too expensive; use whole-frame OCR.
    static func plan(dirty: [CGRect], grid: OCRBoxGrid, bounds: CGRect,
                     padding: CGFloat = 4, verticalPadding: CGFloat? = nil, seedPadding: CGFloat? = nil, maximumRegions: Int = 8,
                     maximumAreaFraction: CGFloat = 0.5) -> OCRRegionPlan? {
        var regions = dirty.compactMap { rect -> CGRect? in
            guard rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite,
                  rect.maxY.isFinite, !rect.isEmpty else { return nil }
            let clipped = rect.insetBy(dx: -(seedPadding ?? padding), dy: -(seedPadding ?? verticalPadding ?? padding)).integral.intersection(bounds)
            return clipped.isNull || clipped.isEmpty ? nil : clipped
        }
        guard regions.count <= 64 else { return nil }
        // A single broad seed is already enough to choose whole-frame OCR.
        if regions.contains(where: { $0.width * $0.height > bounds.width * bounds.height * maximumAreaFraction }) { return nil }
        var replaced = Set<Int>()
        var changed = true
        while changed {
            changed = false
            for index in regions.indices {
                let ids = grid.intersecting(regions[index])
                replaced.formUnion(ids)
                let expanded = ids.reduce(regions[index]) { $0.union(grid.boxes[$1].insetBy(dx: -padding, dy: -(verticalPadding ?? padding)).integral) }.intersection(bounds)
                if expanded != regions[index] { regions[index] = expanded; changed = true }
            }
            var merged: [CGRect] = []
            for var region in regions {
                var index = 0
                while index < merged.count {
                    if merged[index].intersects(region) {
                        region = region.union(merged.remove(at: index))
                        changed = true
                        index = 0
                    } else { index += 1 }
                }
                merged.append(region)
            }
            regions = merged
            let area = regions.reduce(CGFloat.zero) { $0 + $1.width * $1.height }
            if area > bounds.width * bounds.height * maximumAreaFraction { return nil }
        }
        guard regions.count <= maximumRegions else { return nil }
        return OCRRegionPlan(regions: regions, replaced: replaced)
    }
}
