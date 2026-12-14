// Compile with -O, ChangeDetector.swift, ChangeSampling.swift and FramePixels.swift. The optional
// input is a local RefreshTraces folder. No pixels or document text are logged.
import AppKit
import ImageIO

#if !ADMISSION_SWEEP
@main
#endif
enum MeasureDetector {
    static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    static let format = CGBitmapInfo.byteOrder32Little.union(.init(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
    struct Sample {
        let id: Int
        let nanos: UInt64
        let image: CGImage
        let scale: Double
    }
    // A and B both use the original grid luminance sampling and the same threshold.
    // Any sub-sample over the threshold activates its parent cell.
    final class Probe {
        let n: Int
        let detector = ChangeDetector()
        var reference: [UInt8]?
        init(_ n: Int) { self.n = n }
        func change(_ sample: Sample) -> Bool {
            if n == 0 {
                return detector.analyze(sample.image, scale: sample.scale, now: sample.nanos).changedRatio > 0
            }
            let w = 32*n, h = 24*n
            var pixels = [UInt8](repeating: 0, count: w*h)
            let c = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            c.interpolationQuality = .low
            c.draw(sample.image, in: CGRect(x: 0, y: 0, width: w, height: h))
            defer { reference = pixels }
            guard let reference else { return true }
            if n == 1 {
                return classifyFrameMotion(previous: reference, current: pixels, columns: w, rows: h).kind != .unchanged
            }
            return pixels.indices.contains { abs(Int(pixels[$0]) - Int(reference[$0])) >= 18 }
        }
    }
    static func packed(_ image: CGImage) -> CGImage {
        let p = FramePixels(image)!
        return CGImage(width: p.width, height: p.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: p.width*4, space: space, bitmapInfo: format,
                       provider: CGDataProvider(data: p.data as CFData)!, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)!
    }
    static func page(_ size: CGSize, _ text: String, _ x: Int, _ y: Int, _ scale: Double,
                     bar: Bool = false, point: Bool = false, fontSize: Double = 16,
                     twoLocations: Bool = false, marker: Bool = false, dark: Bool = false) -> CGImage {
        let c = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                          bitsPerComponent: 8, bytesPerRow: Int(size.width)*4,
                          space: space, bitmapInfo: format.rawValue)!
        c.setFillColor(gray: dark ? 0.12 : 1, alpha: 1)
        c.fill(CGRect(origin: .zero, size: size))
        if marker {
            c.setFillColor(gray: dark ? 0.95 : 0.05, alpha: 1)
            c.fill(CGRect(x: Double(x), y: Double(y), width: 4*scale, height: 4*scale))
            return packed(c.makeImage()!)
        }
        c.setFillColor(gray: 0.17, alpha: 1)
        if bar { c.fill(CGRect(x: Double(x), y: Double(y), width: scale, height: 23*scale)) }
        if point { c.fill(CGRect(x: x, y: y, width: 1, height: 1)) }
        c.textPosition = CGPoint(x: x, y: y)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text,
            attributes: [.font: NSFont.systemFont(ofSize: fontSize*scale), .foregroundColor: dark ? NSColor.white : NSColor.black]))
        CTLineDraw(line, c)
        if twoLocations {
            c.textPosition = CGPoint(x: size.width-Double(x)-25*scale, y: size.height-Double(y)-20*scale)
            CTLineDraw(line, c)
        }
        return packed(c.makeImage()!)
    }
    static let modes = [1,2,4,0]
    static func synthetic(_ size: CGSize, _ scale: Double) {
        let probes = modes.map(Probe.init)
        let empty = page(size, "", 0, 0, scale)
        for (kind, a, b) in [("digit","10件","11件"), ("word","有効","無効"), ("delete","未完了","完了"),
                             ("sentence","この文章を翻訳する","別の文章に差し替え"), ("insert","","新規"),
                             ("dot","",""), ("caret","","")] {
            var hits = [Int](repeating: 0, count: probes.count)
            for i in 0..<48 {
                autoreleasepool {
                    let x = 510+(i%6)*8, y = Int(size.height/2)-100+(i/6)*9
                    let first = a.isEmpty ? empty : page(size, a, x, y, scale)
                    let next = page(size, b, x, y, scale, bar: kind == "caret", point: kind == "dot")
                    for (k,p) in probes.enumerated() {
                        _ = p.change(.init(id: 1, nanos: 1, image: first, scale: scale))
                        if p.change(.init(id: 2, nanos: 80_000_001, image: next, scale: scale)) { hits[k] += 1 }
                    }
                }
            }
            print(Int(size.width), scale, kind, hits, "/ 48")
        }
        let quiet = (0..<8).map { Sample(id: $0, nanos: UInt64($0)*80_000_000,
            image: page(size, "同じ画面", 100, 100, scale), scale: scale) }
        measure(quiet, repeatCount: 25)
    }
    static func measure(_ inputs: [Sample], repeatCount: Int) {
        for n in modes {
            var values: [Double] = [], cpu = 0.0, changed: [Int] = []
            for run in 0...repeatCount {
                let p = Probe(n)
                let start = clock()
                for sample in inputs {
                    let t = DispatchTime.now().uptimeNanoseconds
                    let hit = p.change(sample)
                    if run == 0 && hit { changed.append(sample.id) }
                    if run > 0 { values.append(Double(DispatchTime.now().uptimeNanoseconds - t)/1e6) }
                }
                if run > 0 { cpu += Double(clock() - start)*1000/Double(CLOCKS_PER_SEC) }
            }
            values.sort()
            print(n, String(format:"p50 %.3f p95 %.3f CPU ms/capture %.3f",
                            values[values.count/2], values[values.count*95/100], cpu/Double(values.count)), "changed", changed)
        }
    }
    static func trace(_ root: URL) throws -> [Sample] {
        var samples: [Sample] = []
        var timestamps = [String: UInt64]()
        let journal = try String(contentsOf: root.appendingPathComponent("events.jsonl"), encoding: .utf8)
        for line in journal.split(separator: "\n") where line.contains("capture.received") {
            if let row = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
               row["event"] as? String == "capture.received", let key = row["capture"] as? String,
               let fields = row["fields"] as? [String: String] {
                timestamps[key] = UInt64(fields["receivedAt"] ?? "")
            }
        }
        for line in journal.split(separator: "\n") where line.contains("capture-") {
            guard let row = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  row["event"] as? String == "capture" else { continue }
            guard
                  let key = row["capture"] as? String, let id = Int(key.dropFirst("capture-".count)),
                  let fields = row["fields"] as? [String: String], let time = row["time"] as? Double,
                  let source = CGImageSourceCreateWithURL(root.appendingPathComponent(key+".png") as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CocoaError(.fileReadCorruptFile) }
            samples.append(.init(id: id, nanos: timestamps[key] ?? UInt64(time*1e9), image: packed(image), scale: Double(fields["scale"] ?? "") ?? 2))
        }
        guard !samples.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return samples
    }
    static func replay(_ root: URL) throws {
        let samples = try trace(root)
        print("Trace frames", samples.count)
        var differences = 0, largest = 0, overThreshold = 0
        for sample in samples {
            let original = Probe(1)
            _ = original.change(sample)
            _ = ChangeDetector().analyze(sample.image) { current, _ in
                for (a, b) in zip(current, original.reference!) where a != b {
                    let difference = abs(Int(a) - Int(b))
                    differences += 1
                    largest = max(largest, difference)
                    if difference >= 18 { overThreshold += 1 }
                }
            }
        }
        print("Original vs resized-first luminance: different", differences, "max", largest, ">=18", overThreshold)
        measure(samples, repeatCount: 4)
    }
    static func main() throws {
        print("A (1), B (2,4), production (0)")
        if CommandLine.arguments.count > 1 { try replay(URL(fileURLWithPath: CommandLine.arguments[1])) }
        synthetic(CGSize(width: 960, height: 600), 1)
        synthetic(CGSize(width: 1480, height: 1614), 2)
    }
}
