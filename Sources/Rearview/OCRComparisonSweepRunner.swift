#if !LST_EXCLUDE_DEBUG_FEATURES
import AppKit
import ImageIO

@MainActor enum OCRComparisonSweepRunner {
    static func run() async -> Int32 {
        do {
            let args = CommandLine.arguments
            guard let i = args.firstIndex(of: "--sweep-image-comparison"), i+2 < args.count else { return 2 }
            let corpus = URL(fileURLWithPath: args[i+1]), output = URL(fileURLWithPath: args[i+2])
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: corpus.appendingPathComponent("manifest.json"))) as! [String:Any]
            let pairs = manifest["pairs"] as! [[String:Any]]
            var images: [String: CGImage] = [:]
            func load(_ name: String) throws -> CGImage {
                if let image = images[name] { return image }
                guard let source = CGImageSourceCreateWithURL(corpus.appendingPathComponent(name) as CFURL, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
                images[name] = image; return image
            }
            func elapsed(_ start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start)/1e6 }
            var rows: [[String: Any]] = []
            for divisor in [16,32,64] {
                for (qualityName, quality) in [("low",CGInterpolationQuality.low),("medium",.medium)] {
                    for pair in pairs {
                        let base = try load(pair["baseline"] as! String), current = try load(pair["current"] as! String)
                        let reference = FrameComparisonImage.make(base, frameID: 1, divisor: divisor, quality: quality)!
                        var pixels: [UInt8] = [], mask: [UInt8] = [], queue: [Int] = []
                        for repeatIndex in -3..<16 {
                            let start = DispatchTime.now().uptimeNanoseconds
                            let candidate = FrameComparisonImage.render(current, frameID: 2, divisor: divisor, quality: quality, pixels: &pixels)!
                            let render = elapsed(start)
                            for threshold in [2,4,8,12,18] {
                                let diffStart = DispatchTime.now().uptimeNanoseconds
                                let regions = candidate.regions(comparedTo: reference, threshold: threshold, mask: &mask, queue: &queue)!
                                let difference = elapsed(diffStart)
                                if repeatIndex < 0 { continue }
                                let expected = pair["expected"] as! [[Double]]
                                let detected = expected.allSatisfy { values in
                                    let rect = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
                                    return regions.contains { $0.intersects(rect) }
                                }
                                rows.append(["pair": pair["id"]!, "split": pair["split"]!, "kind": pair["kind"]!, "required": pair["required"]!,
                                    "divisor":divisor,"threshold":threshold,"quality":qualityName,"repeat":repeatIndex,
                                    "renderMS":render,"differenceMS":difference,"detected":detected,"regionCount":regions.count,
                                    "areaFraction":regions.reduce(0.0) { $0 + Double($1.width*$1.height)/Double(current.width*current.height) },
                                    "regions":repeatIndex == 0 ? regions.map { [$0.minX,$0.minY,$0.width,$0.height] } : []])
                            }
                        }
                    }
                }
            }
            try JSONSerialization.data(withJSONObject:["rows":rows,"source":manifest["source"] ?? "unknown","repeats":16],options:[.prettyPrinted,.sortedKeys]).write(to:output.appendingPathComponent("sweep.json"))
            print(output.path); return 0
        } catch { fputs("Comparison sweep failed: \(error)\n", stderr); return 1 }
    }

    static func benchmarkOCR() async -> Int32 {
        do {
            let args = CommandLine.arguments
            guard let i = args.firstIndex(of: "--benchmark-comparison-ocr"), i+3 < args.count else { return 2 }
            let corpus = URL(fileURLWithPath: args[i+1]), output = URL(fileURLWithPath: args[i+2])
            let selected = args[i+3].split(separator: ",").map { $0.split(separator: ":").map(String.init) }
            let pairs = (try JSONSerialization.jsonObject(with: Data(contentsOf: corpus.appendingPathComponent("manifest.json"))) as! [String:Any])["pairs"] as! [[String:Any]]
            let service = OCRService()
            var rows: [[String: Any]] = []
            func load(_ name: String) throws -> CGImage {
                let source = CGImageSourceCreateWithURL(corpus.appendingPathComponent(name) as CFURL,nil)!
                return CGImageSourceCreateImageAtIndex(source,0,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary)!
            }
            func ms(_ start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds-start)/1e6 }
            for provider in OCRProvider.allCases {
                for pair in pairs where pair["required"] as? Bool == true {
                    if let caseIndex = args.firstIndex(of: "--case"), caseIndex + 1 < args.count,
                       !(args[caseIndex+1].split(separator: ",").map(String.init).contains(pair["id"] as! String)) { continue }
                    let image = try load(pair["current"] as! String), base = try load(pair["baseline"] as! String)
                    let size = CGSize(width:image.width,height:image.height), scale = pair["scale"] as! Double
                    let context = OCRRequestContext(provider:provider,captureScale:scale), settings = OCRSettings.defaultProfile(for:.realtime)
                    let old = try await service.recognize(image:base,mode:.realtime,settings:settings,context:context)
                    let snapshot = OCRPartialSnapshot(batch:old,key:"bench",frameID:1,size:size,scale:scale,translations:[:])
                    for profile in selected {
                        let divisor=Int(profile[0])!, threshold=Int(profile[1])!, quality:CGInterpolationQuality=profile[2]=="low" ? .low:.medium
                        let reference=FrameComparisonImage.make(base,frameID:1,divisor:divisor,quality:quality)!
                        for iteration in -1..<(args.contains("--quick") ? 1 : 8) {
                            let choices = iteration.isMultiple(of:2) ? [false,true] : [true,false]
                            for enabled in choices {
                                let start=DispatchTime.now().uptimeNanoseconds
                                var plan:OCRRegionPlan?
                                var detectMS=0.0
                                if enabled {
                                    let current=FrameComparisonImage.make(image,frameID:2,divisor:divisor,quality:quality)!
                                    let dirty=current.regions(comparedTo:reference,threshold:threshold)!
                                    plan=OCRRegionCost.plan(dirty:dirty,snapshot:snapshot,provider:provider,settings:settings,scale:scale)
                                    detectMS=ms(start)
                                }
                                var result:[RecognizedLine]=[]
                                let regions=plan?.regions ?? [CGRect(origin:.zero,size:size)]
                                var boundaryFallback = false
                                var boundaryBoxes: [[CGFloat]] = [], boundaryRegion: [CGFloat] = []
                                for region in regions {
                                    let batch=try await service.recognize(image:image,mode:.realtime,
                                        regionOfInterest:plan == nil ? nil:OCRPartialSnapshot.normalized(region,size:size),settings:settings,context:context)
                                    if plan != nil && !OCRRegionBoundary.accepts(batch.lines, region: region, size: size) {
                                        boundaryFallback = true
                                        boundaryRegion = [region.minX,region.minY,region.width,region.height]
                                        boundaryBoxes = batch.lines.map { OCRPartialSnapshot.pixels($0.normalizedRect,size:size) }.map { [$0.minX,$0.minY,$0.width,$0.height] }
                                        break
                                    }
                                    result.append(contentsOf:batch.lines)
                                }
                                if boundaryFallback {
                                    result = try await service.recognize(image:image,mode:.realtime,settings:settings,context:context).lines
                                }
                                let replaced = plan?.replaced ?? Set(old.lines.indices)
                                let merged = (plan != nil && !boundaryFallback ? old.lines.enumerated().filter { !replaced.contains($0.offset) }.map(\.element) : []) + result
                                let expected = pair["expected"] as! [[Double]]
                                let coverage = expected.allSatisfy { v in
                                    let rect = CGRect(x:v[0],y:v[1],width:v[2],height:v[3])
                                    if pair["kind"] as? String == "delete" {
                                        return !merged.contains { rect.contains(CGPoint(x:OCRPartialSnapshot.pixels($0.normalizedRect,size:size).midX,y:OCRPartialSnapshot.pixels($0.normalizedRect,size:size).midY)) }
                                    }
                                    return result.contains { rect.intersects(OCRPartialSnapshot.pixels($0.normalizedRect,size:size)) }
                                }
                                if iteration < 0 {continue}
                                rows.append(["provider":provider.rawValue,"pair":pair["id"]!,"split":pair["split"]!,
                                    "profile":profile.joined(separator:":"),"enabled":enabled,"repeat":iteration,"ms":ms(start),
                                    "detectMS":detectMS,"partial":plan != nil && !boundaryFallback,"boundaryFallback":boundaryFallback,"boundaryRegion":boundaryRegion,"boundaryBoxes":boundaryBoxes,"calls":regions.count,
                                    "coverage":coverage,"oldLines":old.lines.count,"removed":plan?.replaced.count ?? old.lines.count,
                                    "texts":result.map(\.sourceText),"boxes":result.map { [$0.normalizedRect.minX,$0.normalizedRect.minY,$0.normalizedRect.width,$0.normalizedRect.height] }])
                            }
                        }
                    }
                }
            }
            try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
            try JSONSerialization.data(withJSONObject:["rows":rows,"scope":"Production OCR on identical live-captured pixels; excludes native translation and capture delivery"],options:[.prettyPrinted,.sortedKeys]).write(to:output.appendingPathComponent("ocr.json"))
            print(output.path);return 0
        } catch {fputs("Comparison OCR benchmark failed: \(error)\n",stderr);return 1}
    }
}
#endif
