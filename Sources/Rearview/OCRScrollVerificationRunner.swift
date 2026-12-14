#if !LST_EXCLUDE_DEBUG_FEATURES
import AppKit
import Vision
import Darwin

enum OCRScrollVerificationRunner {
    static func cpuMilliseconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000 +
            Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1000
    }
    static func milliseconds(_ start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    }
    @MainActor static func run() async -> Int32 {
        do {
            guard let index = CommandLine.arguments.firstIndex(of: "--verify-scroll-ocr"),
                  index + 1 < CommandLine.arguments.count else { return 2 }
            let destination = URL(fileURLWithPath: CommandLine.arguments[index+1])
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            var rows: [[String: Any]] = []
            // Four sequences only: small/reverse, fast/large, ambiguous repeated
            // rows, and fixed chrome with a simultaneous text edit.
            let cases: [(String, Int, Bool, Bool)] = [
                ("small-reverse", -43, false, false), ("fast", 300, false, false),
                ("repeated", 180, true, false), ("fixed-edit", 73, false, true)]
            for (name, offset, repeated, changed) in cases {
                let old = OCRScrollFixture.image(offset: 240, repeated: repeated)
                let image = OCRScrollFixture.image(offset: 240+offset, repeated: repeated, changed: changed)
                let rawOld = FrameComparisonImage.make(old, frameID: 1, divisor: 1)!
                let coarseOld = FrameComparisonImage.make(old, frameID: 1, divisor: FrameComparisonProfile.divisor)!
                let coarseNew = FrameComparisonImage.make(image, frameID: 2, divisor: FrameComparisonProfile.divisor)!
                for iteration in 0...3 {
                    for apple in [false, true] {
                        let cpu = cpuMilliseconds(), start = DispatchTime.now().uptimeNanoseconds
                        var delta: Int?, accepted = false
                        var proposal: Int?
                        if apple {
                            let request = VNTranslationalImageRegistrationRequest(targetedCGImage: old)
                            try VNImageRequestHandler(cgImage: image).perform([request])
                            if let transform = request.results?.first?.alignmentTransform {
                                // Vision uses bottom-left coordinates; this maps
                                // the previous image into current capture coordinates.
                                let proposed = Int((-transform.ty).rounded())
                                proposal = proposed
                                let raw = FrameComparisonImage.make(image, frameID: 2, divisor: 1)!
                                let verified = OCRScrollPlan.make(previous: rawOld, current: raw,
                                    coarsePrevious: coarseOld, coarseCurrent: coarseNew, registrationHint: proposed)
                                delta = verified?.geometry.deltaY; accepted = delta == proposed && verified != nil
                            }
                        } else {
                            let raw = FrameComparisonImage.make(image, frameID: 2, divisor: 1)!
                            let plan = OCRScrollPlan.make(previous: rawOld, current: raw,
                                coarsePrevious: coarseOld, coarseCurrent: coarseNew)
                            delta = plan?.geometry.deltaY; accepted = plan != nil
                        }
                        if iteration > 0 {
                            rows.append(["case": name, "stage": "estimate", "method": apple ? "apple" : "pixel",
                                "iteration": iteration, "wallMS": milliseconds(start), "cpuMS": cpuMilliseconds()-cpu,
                                "accepted": accepted, "delta": delta as Any? ?? NSNull(), "expected": -offset,
                                "proposal": proposal as Any? ?? NSNull(), "wrongApproval": accepted && delta != -offset])
                        }
                    }
                }
                if !CommandLine.arguments.contains("--estimate-only") {
                    for provider in OCRProvider.allCases {
                        let service = OCRService(), context = OCRRequestContext(provider: provider, captureScale: 2)
                        let settings = OCRSettings.defaultProfile(for: .realtime)
                        let baseline = try await service.recognize(image: old, mode: .realtime, settings: settings,
                            direction: .japaneseToKorean, context: context)
                        let snapshot = OCRPartialSnapshot(batch: baseline, key: "verification", frameID: 1,
                            size: OCRScrollFixture.size, scale: 2, translations: [:])
                        if CommandLine.arguments.contains("--plan-only") {
                            let raw = FrameComparisonImage.make(image, frameID: 2, divisor: 1)!
                            if let scroll = OCRScrollPlan.make(previous: rawOld, current: raw,
                                coarsePrevious: coarseOld, coarseCurrent: coarseNew) {
                                let (projected, dirty) = scroll.project(snapshot, scale: 2)
                                let expanded = OCRRegionPlanner.plan(dirty: dirty, grid: projected.grid,
                                    bounds: CGRect(origin: .zero,size: snapshot.size),padding: 16,verticalPadding: 8,
                                    maximumRegions: 64,maximumAreaFraction: 1)
                                rows.append(["stage":"plan","case":name,"provider":provider.rawValue,
                                    "body":[scroll.geometry.body.minX,scroll.geometry.body.minY,scroll.geometry.body.width,scroll.geometry.body.height],
                                    "dirtyCount":dirty.count,"projected":projected.batch.lines.count,
                                    "dirty":dirty.map {[$0.minX,$0.minY,$0.width,$0.height]},
                                    "expanded":expanded?.regions.map {[$0.minX,$0.minY,$0.width,$0.height]} ?? [],
                                    "planned": OCRRegionCost.plan(dirty:dirty,snapshot:projected,provider:provider,settings:settings,scale:2) != nil])
                            }
                            continue
                        }
                        for iteration in 0...3 {
                            for enabled in [false, true] {
                                let cpu = cpuMilliseconds(), start = DispatchTime.now().uptimeNanoseconds
                                var partial = false, retained = 0, regions: [CGRect] = []
                                let raw = enabled ? FrameComparisonImage.make(image, frameID: 2, divisor: 1) : nil
                                if let raw, let scroll = OCRScrollPlan.make(previous: rawOld, current: raw,
                                    coarsePrevious: coarseOld, coarseCurrent: coarseNew) {
                                    let (projected, dirty) = scroll.project(snapshot, scale: 2)
                                    if let plan = OCRRegionCost.plan(dirty: dirty, snapshot: projected,
                                        provider: provider, settings: settings, scale: 2) {
                                        do {
                                            for region in plan.regions {
                                                let fresh = try await service.recognize(image: image, mode: .realtime,
                                                    regionOfInterest: OCRPartialSnapshot.normalized(region, size: snapshot.size),
                                                    settings: settings, direction: .japaneseToKorean, context: context)
                                                if fresh.lines.isEmpty && plan.replaced.contains(where: {
                                                    region.intersects(projected.grid.boxes[$0])
                                                }) { throw OCRPartialError.emptyRecognition }
                                                guard OCRRegionBoundary.accepts(fresh.lines, region: region, size: snapshot.size)
                                                    else { throw OCRPartialError.boundary }
                                            }
                                            partial = true; regions = plan.regions
                                            retained = projected.batch.lines.count - plan.replaced.count
                                        } catch { /* Include real fallback cost below. */ }
                                    }
                                }
                                if !partial {
                                    _ = try await service.recognize(image: image, mode: .realtime, settings: settings,
                                        direction: .japaneseToKorean, context: context)
                                }
                                if iteration > 0 {
                                    rows.append(["case": name, "stage": "ocr", "provider": provider.rawValue,
                                        "enabled": enabled, "iteration": iteration, "wallMS": milliseconds(start),
                                        "cpuMS": cpuMilliseconds()-cpu, "partial": partial, "retained": retained,
                                        "regions": regions.count, "baselineLines": baseline.lines.count,
                                        "areaFraction": partial ? regions.reduce(0.0) { $0 + $1.width*$1.height } /
                                            (snapshot.size.width*snapshot.size.height) : 1])
                                }
                            }
                        }
                    }
                }
                try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                    .write(to: destination.appendingPathComponent(name + ".png"))
            }
            try JSONSerialization.data(withJSONObject: ["rows": rows, "sizePixels": [2400,1600],
                "scale": 2, "warmups": 1, "repeats": 3, "translation": "excluded from offline OCR measurement"],
                options: [.prettyPrinted,.sortedKeys]).write(to: destination.appendingPathComponent("results.json"))
            print(destination.path)
            return 0
        } catch {
            fputs("Scroll verification failed: \(error)\n", stderr)
            return 1
        }
    }
}
#endif
