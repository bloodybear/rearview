#if !LST_EXCLUDE_DEBUG_FEATURES
import AppKit
import ImageIO

/// Offline benchmark: same pixels and production OCR paths, no translation service.
@MainActor enum OCRPartialVerificationRunner {
    static func runPlanner() -> Int32 {
        do {
            let args = CommandLine.arguments
            guard let index = args.firstIndex(of: "--verify-partial-planner"), index + 1 < args.count else { return 2 }
            let output = URL(fileURLWithPath: args[index + 1])
            var rows: [[String: Any]] = []
            for count in [1000, 5000] {
                let size = CGSize(width: 6000, height: CGFloat((count + 9) / 10) * 40)
                let lines = (0..<count).map { id in
                    RecognizedLine(sourceText: "設定を保存して次のページへ進みます", normalizedRect:
                        OCRPartialSnapshot.normalized(CGRect(x: (id % 10) * 600 + 20, y: (id / 10) * 40 + 5, width: 500, height: 25), size: size),
                        confidence: 1, background: .lightBackground, foreground: .darkText)
                }
                let batch = OCRService.RecognitionBatch(lines: lines, debugItems: [], rawObservationCount: count, missingCandidateCount: 0, confidenceRejected: [])
                let snapshot = OCRPartialSnapshot(batch: batch, key: "bench", frameID: 1, size: size, scale: 2, translations: [:])
                for regions in [1, 2, 10] {
                    for iteration in 0..<120 {
                        let dirty = (0..<regions).map { i -> CGRect in
                            let box = snapshot.grid.boxes[(iteration * 17 + i * 83) % count]
                            return CGRect(x: box.midX, y: box.midY, width: 4, height: 4)
                        }
                        let start = DispatchTime.now().uptimeNanoseconds
                        let plan = OCRRegionCost.plan(dirty: dirty, snapshot: snapshot, provider: .vision, settings: .defaultProfile(for: .realtime), scale: 2)
                        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
                        rows.append(["boxes": count, "regions": regions, "ms": elapsed, "partial": plan != nil])
                    }
                }
            }
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["rows": rows], options: [.prettyPrinted, .sortedKeys]).write(to: output)
            return 0
        } catch { return 1 }
    }

    static func run() async -> Int32 {
        do {
            let args = CommandLine.arguments
            guard let index = args.firstIndex(of: "--verify-partial-ocr"), index + 1 < args.count else { return 2 }
            let destination = URL(fileURLWithPath: args[index + 1])
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let service = OCRService()
            var rows: [[String: Any]] = []
            let repeats = args.contains("--quick") ? 3 : 12
            func ms(_ start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 }
            for columns in [1, 2, 4] {
                let size = CGSize(width: 2400, height: 1600)
                let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.setFillColor(NSColor.white.cgColor); ctx.fill(CGRect(origin: .zero, size: size))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
                for column in 0..<columns {
                    for row in 0..<12 {
                        let text = columns == 4 ? "設定を保存します \(row)" : "設定を保存して次のページへ進みます \(row)"
                        (text as NSString).draw(at: CGPoint(x: 40 + column * (2400 / columns), y: 100 + row * 115),
                            withAttributes: [.font: NSFont.systemFont(ofSize: columns == 4 ? 28 : 32), .foregroundColor: NSColor.black])
                    }
                }
                NSGraphicsContext.restoreGraphicsState()
                let image = ctx.makeImage()!
                let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
                try png.write(to: destination.appendingPathComponent("document-\(columns).png"))
                for provider in OCRProvider.allCases {
                    let context = OCRRequestContext(provider: provider, captureScale: 2)
                    let settings = OCRSettings.defaultProfile(for: .realtime)
                    let baseline = try await service.recognize(image: image, mode: .realtime, settings: settings,
                        direction: .japaneseToKorean, context: context)
                    let snapshot = OCRPartialSnapshot(batch: baseline, key: "benchmark", frameID: 0, size: size, scale: 2, translations: [:])
                    guard !baseline.lines.isEmpty else { throw CocoaError(.coderValueNotFound) }
                    var cases: [(String, [CGRect]?)] = [("full", nil)]
                    let boxes = snapshot.grid.boxes.sorted { $0.minY == $1.minY ? $0.minX < $1.minX : $0.minY < $1.minY }
                    for count in [1, 2, 4, 8, 16] where count <= boxes.count {
                        let chosen = (0..<count).map { boxes[$0 * max(1, boxes.count / count)] }
                        let dirty = chosen.map { CGRect(x: $0.midX, y: $0.midY, width: 4, height: 4) }
                        if let plan = OCRRegionPlanner.plan(dirty: dirty, grid: snapshot.grid, bounds: CGRect(origin: .zero, size: size), padding: 8, maximumRegions: 32, maximumAreaFraction: 1) {
                            cases.append(("separate-\(count)", plan.regions))
                            cases.append(("merged-\(count)", [plan.regions.reduce(CGRect.null) { $0.union($1) }]))
                        }
                    }
                    // Alternate case order to reduce systematic thermal/cache bias.
                    for repeatIndex in 0...repeats {
                        for (name, regions) in repeatIndex.isMultiple(of: 2) ? cases : cases.reversed() {
                            let start = DispatchTime.now().uptimeNanoseconds
                            var results: [RecognizedLine] = []
                            for region in regions ?? [CGRect(origin: .zero, size: size)] {
                                let batch = try await service.recognize(image: image, mode: .realtime,
                                    regionOfInterest: regions == nil ? nil : OCRPartialSnapshot.normalized(region, size: size),
                                    settings: settings, direction: .japaneseToKorean, context: context)
                                results.append(contentsOf: batch.lines)
                            }
                            let elapsed = ms(start)
                            if repeatIndex == 0 { continue }
                            let selected = regions.map { areas in baseline.lines.filter { line in
                                areas.contains { $0.intersects(OCRPartialSnapshot.pixels(line.normalizedRect, size: size)) }
                            }} ?? baseline.lines
                            rows.append(["provider": provider.rawValue, "columns": columns, "case": name,
                                "repeat": repeatIndex, "ms": elapsed, "calls": regions?.count ?? 1,
                                "areaMP": (regions ?? [CGRect(origin: .zero, size: size)]).reduce(0.0) { $0 + Double($1.width * $1.height) / 1e6 },
                                "oldLines": selected.count, "oldCharacters": selected.reduce(0) { $0 + $1.sourceText.count },
                                "expectedTexts": selected.map(\.sourceText), "actualTexts": results.map(\.sourceText), "outputLines": results.count,
                                "textMatchesFull": selected.map(\.sourceText).sorted() == results.map(\.sourceText).sorted()])
                        }
                    }
                }
            }
            try JSONSerialization.data(withJSONObject: ["rows": rows, "repeats": repeats,
                "scope": "Offline generated document pixels; production OCR; excludes capture/translation; warm-up excluded"], options: [.prettyPrinted, .sortedKeys])
                .write(to: destination.appendingPathComponent("benchmark.json"), options: .atomic)
            print(destination.path)
            return 0
        } catch { fputs("Partial OCR benchmark failed: \(error)\n", stderr); return 1 }
    }
}
#endif
