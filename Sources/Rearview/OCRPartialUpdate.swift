import AppKit

enum OCRPartialPreference {
    static var key: String { OCRProfile.active().partialEnabledKey }
    static func enabled(in defaults: UserDefaults = .standard) -> Bool { OCRProfile.active(in: defaults).partialEnabled(in: defaults) }
}

struct OCRPartialSnapshot {
    let batch: OCRService.RecognitionBatch
    let key: String
    let frameID: UInt64
    let size: CGSize
    let grid: OCRBoxGrid
    let characterCount: Int
    var translations: [UUID: String]

    init(batch: OCRService.RecognitionBatch, key: String, frameID: UInt64,
         size: CGSize, scale: Double, translations: [UUID: String], previous: OCRPartialSnapshot? = nil) {
        self.batch = batch; self.key = key; self.frameID = frameID; self.size = size
        self.translations = translations
        characterCount = batch.lines.reduce(0) { $0 + $1.sourceText.count }
        let boxes = batch.lines.map { Self.pixels($0.normalizedRect, size: size) }
        if let previous, previous.size == size, previous.grid.cellSize == 64 * scale {
            let oldIDs = Dictionary(uniqueKeysWithValues: previous.batch.lines.enumerated().map { ($0.element.id, $0.offset) })
            let retained = Dictionary(uniqueKeysWithValues: batch.lines.enumerated().compactMap { index, line in
                oldIDs[line.id].map { ($0, index) }
            })
            grid = previous.grid.updating(boxes: boxes, retained: retained)
        } else { grid = OCRBoxGrid(boxes: boxes, cellSize: 64 * scale) }
    }

    static func pixels(_ rect: CGRect, size: CGSize) -> CGRect {
        CGRect(x: rect.minX * size.width, y: (1 - rect.maxY) * size.height,
               width: rect.width * size.width, height: rect.height * size.height)
    }
    static func normalized(_ rect: CGRect, size: CGSize) -> CGRect {
        CGRect(x: rect.minX / size.width, y: 1 - rect.maxY / size.height,
               width: rect.width / size.width, height: rect.height / size.height)
    }
}

enum OCRPartialError: Error { case boundary, emptyRecognition }

/// Cost coefficients are measured with the production paths, not pixel-diff heuristics.
enum OCRRegionCost {
    static func estimate(_ region: CGRect, snapshot: OCRPartialSnapshot, provider: OCRProvider) -> Double {
        let count: Int
        let characters: Int
        if region == CGRect(origin: .zero, size: snapshot.size) {
            count = snapshot.batch.lines.count
            characters = snapshot.characterCount
        } else {
            let ids = snapshot.grid.intersecting(region)
            count = ids.count
            characters = ids.reduce(0) { $0 + snapshot.batch.lines[$1].sourceText.count }
        }
        let areaMP = Double(region.width * region.height) / 1e6
        let coefficients: (Double, Double, Double, Double) = provider == .vision
            ? (40.2988, 0, 0, 0.6225) : (1.9847, 4.5789, 0.4484, 0.03545)
        return coefficients.0 + coefficients.1 * areaMP + coefficients.2 * Double(count) + coefficients.3 * Double(characters)
    }

    static func plan(dirty: [CGRect], snapshot: OCRPartialSnapshot, provider: OCRProvider,
                     settings: OCRSettings, scale: Double) -> OCRRegionPlan? {
        let deadline = DispatchTime.now().uptimeNanoseconds + 200_000
        guard dirty.count <= 64 else { return nil }
        // Custom Vision profiles have not been calibrated. Yomi ignores Vision settings.
        guard provider == .yomi || settings == OCRSettings.defaultProfile(for: .realtime) else { return nil }
        let bounds = CGRect(origin: .zero, size: snapshot.size)
        let padding = 8 * scale
        guard var plan = OCRRegionPlanner.plan(dirty: dirty, grid: snapshot.grid, bounds: bounds,
            padding: padding, verticalPadding: 4 * scale, maximumRegions: 16) else { return nil }
        func total(_ plan: OCRRegionPlan) -> Double {
            plan.regions.reduce(0) { $0 + estimate($1, snapshot: snapshot, provider: provider) }
        }
        if plan.regions.count > 8 {
            let merged = plan.regions.reduce(CGRect.null) { $0.union($1) }
            let cells = (ceil(merged.width / snapshot.grid.cellSize) + 1) * (ceil(merged.height / snapshot.grid.cellSize) + 1)
            guard cells <= 256, merged.width * merged.height < bounds.width * bounds.height * 0.5,
                  let candidate = OCRRegionPlanner.plan(dirty: [merged], grid: snapshot.grid,
                    bounds: bounds, padding: padding, verticalPadding: 4 * scale, seedPadding: 0) else { return nil }
            plan = candidate
        }
        optimization: while plan.regions.count > 1 {
            var best: OCRRegionPlan?
            var bestCost = total(plan)
            for a in plan.regions.indices {
                for b in plan.regions.indices where b > a {
                    if DispatchTime.now().uptimeNanoseconds >= deadline { break optimization }
                    let merged = plan.regions[a].union(plan.regions[b])
                    // Avoid scanning a huge mostly empty rectangle just to consider a merge.
                    let cellCount = (ceil(merged.width / snapshot.grid.cellSize) + 1) * (ceil(merged.height / snapshot.grid.cellSize) + 1)
                    guard cellCount <= 256 else { continue }
                    var seeds = plan.regions.enumerated().filter { $0.offset != a && $0.offset != b }.map(\.element)
                    seeds.append(plan.regions[a].union(plan.regions[b]))
                    if let candidate = OCRRegionPlanner.plan(dirty: seeds, grid: snapshot.grid,
                        bounds: bounds, padding: padding, verticalPadding: 4 * scale, seedPadding: 0, maximumRegions: 16) {
                        let cost = total(candidate)
                        if cost < bestCost { best = candidate; bestCost = cost }
                    }
                }
            }
            guard let best else { break }
            plan = best
        }
        guard plan.regions.count <= 8,
              total(plan) < estimate(bounds, snapshot: snapshot, provider: provider) * 0.8 else { return nil }
        return plan
    }
}

/// Shared by runtime and benchmarks; rejected crops incur the real full-frame fallback cost.
enum OCRRegionBoundary {
    static func accepts(_ lines: [RecognizedLine], region: CGRect, size: CGSize) -> Bool {
        let tolerance: CGFloat = 1
        return lines.allSatisfy { line in
            let rect = OCRPartialSnapshot.pixels(line.normalizedRect, size: size)
            return region.insetBy(dx: -tolerance, dy: -tolerance).contains(rect)
                && (region.minX <= 0 || rect.minX > region.minX + tolerance)
                && (region.minY <= 0 || rect.minY > region.minY + tolerance)
                && (region.maxX >= size.width || rect.maxX < region.maxX - tolerance)
                && (region.maxY >= size.height || rect.maxY < region.maxY - tolerance)
        }
    }
}
