// A deterministic admission benchmark. No OCR or translation, no document output.
// The reset before each independent pair is outside the per-edit hit count.
import AppKit

private typealias Sample = MeasureDetector.Sample
private typealias Measure = MeasureDetector

private final class Grid {
    let width: Int
    let height: Int
    let threshold: Int
    let minimum: Int
    let density: Bool
    let confirm: Bool
    let context: CGContext
    var previous: [UInt8]?
    var pending: [Int]?

    init(_ width: Int, threshold: Int = 18, minimum: Int = 1, density: Bool = false,
         confirm: Bool = false) {
        self.width = width
        height = width * 3 / 4
        self.threshold = threshold
        self.minimum = minimum
        self.density = density
        self.confirm = confirm
        context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: Measure.space, bitmapInfo: Measure.format.rawValue)!
        context.interpolationQuality = .low
        context.setBlendMode(.copy)
    }

    func analyze(_ sample: Sample) -> Bool {
        context.draw(sample.image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var values = [UInt8](repeating: 0, count: width * height)
        let p = context.data!.assumingMemoryBound(to: UInt8.self)
        for i in values.indices {
            let j = i * 4
            values[i] = UInt8((Int(p[j]) + 2 * Int(p[j+1]) + Int(p[j+2])) >> 2)
        }
        guard let old = previous else { previous = values; return true }
        var hits: [Int] = []
        let required = max(minimum, density ? 2 : 1)
        for i in values.indices where abs(Int(values[i]) - Int(old[i])) >= threshold {
            let neighbor = !density || hits.contains { abs(i % width - $0 % width) <= 2 && abs(i / width - $0 / width) <= 2 }
            hits.append(i)
            if neighbor && hits.count >= required && (!confirm || hits.count >= 6) { break }
        }
        defer { pending = hits }
        guard hits.count >= required else { return false }
        if density && !hits.dropLast().contains(where: {
            abs(hits.last! % width - $0 % width) <= 2 && abs(hits.last! / width - $0 / width) <= 2
        }) { return false }
        if confirm && hits.count < 6 && pending != hits { return false }
        previous = values
        return true
    }
}

private struct Probe {
    let name: String
    let visit: (Sample) -> String
    init(_ name: String, _ visit: @escaping (Sample) -> String) {
        self.name = name; self.visit = visit
    }
    init(_ name: String, grid: Grid) {
        self.init(name) { grid.analyze($0) ? "changed" : "unchanged" }
    }
    static func all() -> [Self] {
        let exact = ExactControl()
        let old = Measure.Probe(1)
        let resized = ExactControl()
        var prev: [UInt8]?
        var probes: [Self] = [
            Self("old32") { old.change($0) ? "changed" : "unchanged" },
            Self("exact") { String(describing: exact.analyze($0.image, scale: $0.scale, now: $0.nanos).motion.kind) },
            Self("resized32") { sample in
                let now = resized.luminanceGrid(sample.image)!
                defer { prev = now }
                guard let prev else { return "initial" }
                return String(describing: controlMotion(previous: prev, current: now, columns: 32, rows: 24).kind)
            },
            Self("16", grid: Grid(16)), Self("32", grid: Grid(32)),
            Self("48", grid: Grid(48)), Self("64", grid: Grid(64)),
            Self("multi4", grid: Grid(128)),
            Self("count", grid: Grid(192, minimum: 3)),
            Self("dense", grid: Grid(192, density: true)),
            Self("temporal", grid: Grid(192, density: true, confirm: true)),
            Self("dense36", grid: Grid(192, threshold: 36, density: true))
        ]
        for sensitivity in ChangeSensitivity.allCases {
            let product = ChangeDetector()
            probes.append(Self(sensitivity.rawValue) {
                String(describing: product.analyze($0.image, scale: $0.scale, sensitivity: sensitivity, now: $0.nanos).motion.kind)
            })
        }
        return probes
    }
}

@main private enum AdmissionSweep {
    static func test(_ name: String, _ samples: [Sample], pairs: Bool = false, repeats: Int = 1) {
        var rows = [[String: Any]]()
        for (index, probe) in Probe.all().enumerated() {
            var timings = [Double](), cpu = 0.0, hits = 0, scenes = 0, scrolls = 0, total = 0
            for run in 0..<repeats {
                var control = run == 0 ? probe : Probe.all()[index]
                var start = clock()
                for (i, s) in samples.enumerated() {
                    if pairs && i > 0 && i.isMultiple(of: 2) {
                        cpu += Double(clock() - start) * 1000 / Double(CLOCKS_PER_SEC)
                        control = Probe.all()[index]
                        start = clock()
                    }
                    let t = DispatchTime.now().uptimeNanoseconds
                    let decision = control.visit(s)
                    timings.append(Double(DispatchTime.now().uptimeNanoseconds - t)/1e6)
                    if run == 0 && (pairs ? !i.isMultiple(of: 2) : i > 0) {
                        total += 1
                        if decision != "unchanged" { hits += 1 }
                        if decision == "sceneChange" { scenes += 1 }
                        if decision == "scroll" { scrolls += 1 }
                    }
                }
                cpu += Double(clock() - start) * 1000 / Double(CLOCKS_PER_SEC)
            }
            timings.sort()
            rows.append(["probe": probe.name, "changes": hits, "tested": total, "scene": scenes, "scroll": scrolls,
                         "cpuMS": cpu / Double(timings.count), "p95MS": timings[timings.count*95/100]])
        }
        let data = try! JSONSerialization.data(withJSONObject: ["input":name,"results":rows], options: [.sortedKeys])
        print(String(decoding: data, as: UTF8.self))
        fflush(stdout)
    }

    static func sequence(_ images: [CGImage], _ scale: Double) -> [Sample] {
        images.enumerated().map { .init(id: $0.offset, nanos: UInt64($0.offset)*83_333_333, image: $0.element, scale: scale) }
    }

    /// Generate one independent pair at a time to bound peak memory on Retina screens.
    static func positions(dark: Bool) {
        let dimensions = [(960,600,1),(1480,1614,2),(2880,1800,2),(1920,1080,1)]
        for (kind, font) in [("digit",12),("digit",16),("digit",18),("count",12),("two",16),("marker",4)] {
            var hits = [ChangeSensitivity:Int]()
            let marker = kind == "marker"
            for (w,h,s) in dimensions {
                for i in 0..<32 {
                    autoreleasepool {
                        let x = 10 + (i*(dark ? 103 : 113)) % (w-200*s)
                        let y = 22 + (i*(dark ? 211 : 193)) % (h-65*s)
                        func render(_ second: Bool) -> CGImage {
                            let text = kind == "count" ? (second ? "11件" : "10件") : (second ? "9" : "8")
                            return Measure.page(CGSize(width: w, height: h), text,
                                                marker && !second ? 57*s : x, marker && !second ? 50*s : y,
                                                Double(s), fontSize: Double(font), twoLocations: kind == "two",
                                                marker: marker, dark: dark)
                        }
                        let a = render(false), b = render(true)
                        for sensitivity in ChangeSensitivity.allCases {
                            let detector = ChangeDetector()
                            _ = detector.analyze(a, scale: Double(s), sensitivity: sensitivity)
                            if detector.analyze(b, scale: Double(s), sensitivity: sensitivity).changedRatio > 0 {
                                hits[sensitivity, default: 0] += 1
                            }
                        }
                    }
                }
            }
            let name = (dark ? "dark" : "light") + "-\(kind)-\(font)"
            let rows: [[String:Any]] = ChangeSensitivity.allCases.map {
                ["probe": $0.rawValue, "changes": hits[$0, default: 0], "tested": dimensions.count * 32]
            }
            let data = try! JSONSerialization.data(withJSONObject: ["input":name,"results":rows], options: [.sortedKeys])
            print(String(decoding: data, as: UTF8.self))
        }
    }

    static func edits(_ size: CGSize, _ scale: Double) {
        for (kind, a, b) in [("single","8","9"),("digit","10件","11件"),("word","有効","無効"),("delete","未完了","完了"),
                             ("sentence","この文章を翻訳する","別の文章に差し替え"),("insert","","新規"),
                             ("dot","",""),("caret","","")] {
            autoreleasepool {
                var images = [CGImage]()
                for i in 0..<32 {
                    let x = 10 + (i*137) % (Int(size.width)-Int(200*scale))
                    let y = 22 + (i*61) % (Int(size.height)-Int(65*scale))
                    images.append(Measure.page(size, a, x, y, scale))
                    images.append(Measure.page(size, b, x, y, scale, bar: kind == "caret", point: kind == "dot"))
                }
                test("\(kind)-\(Int(size.width))", sequence(images, scale), pairs: true)
            }
        }
    }

    static func sample(_ size: CGSize, _ scale: Double, _ kind: String, _ i: Int) -> CGImage {
        let w = Int(size.width), h = Int(size.height)
        let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4,
                          space: Measure.space, bitmapInfo: Measure.format.rawValue)!
        c.scaleBy(x: scale, y: scale)
        func block(_ gray: Int, _ x: Int, _ y: Int, _ width: Int, _ height: Int) {
            let value = CGFloat(gray)/255
            c.setFillColor(red: value, green: value, blue: value, alpha: 1)
            c.fill(CGRect(x: x, y: y, width: width, height: height))
        }
        let width = Int(size.width / scale), height = Int(size.height / scale)
        block(kind == "scene" && i%2 == 1 ? 24 : 216, 0, 0, width, height)
        if kind.hasPrefix("noise") {
            let range = kind == "noise8" ? 8 : (kind == "noise18" ? 18 : 14)
            for y in stride(from: 0, to: height, by: 8) {
                for x in stride(from: 0, to: width, by: 8) {
                    let seed = (x * 131 + y * 173 + i * 127 + x * y * (i+5)) % 7919
                    block(216 + seed % (2*range+1) - range, x, y, 8, 8)
                }
            }
            if kind == "noiseEdit" {
                c.textPosition = CGPoint(x: width / 4, y: height / 3)
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: i.isMultiple(of: 2) ? "8" : "9",
                    attributes: [.font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.black]))
                CTLineDraw(line, c)
            }
        }
        if kind == "fade" { block(216-i*3, 12, 50, width/2, 37) }
        if kind == "marker" || kind == "square" {
            let d = kind == "marker" ? 4 : 12
            block(10, 57+i*19, 50+i*6, d, d)
        }
        if kind == "blink", (i/5)%2 == 1 { block(25, 109, 170, 2, 24) }
        if kind == "speckle" {
            for k in 0..<18 { block(10, (i*69 + 159*k)%width, (i*23 + k*79)%height, 1, 1) }
        }
        if ["slow","fast","page","table"].contains(kind) {
            let step = kind == "slow" ? 1 : (kind == "page" ? height*4/5 : 30)
            for j in 0..<(height/24 + 2) {
                let row = j+i*step/24, y = j*24 - i*step%24
                let text = String(format: "%04d", row) + " 営業日までに案内を確認し、調査結果を共有します。"
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text,
                    attributes: [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.black]))
                c.textPosition = CGPoint(x: 7 + row*37%122, y: y)
                CTLineDraw(line, c)
                if kind == "table" {
                    block(125, 0, y-4, width, 1)
                    for x in stride(from: 150, to: width, by: 150) { block(125, x, y-4, 1, 24) }
                }
            }
            if kind == "table" { block(175, 0, height-45, width, 45) }
        }
        return Measure.packed(c.makeImage()!)
    }

    static func main() throws {
        if CommandLine.arguments.contains("--share-frames") {
            for frame in 0..<120 {
                try autoreleasepool {
                    try FileHandle.standardOutput.write(contentsOf: FramePixels(videoImage(frame))!.data)
                }
            }
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--play-share" {
            try playVideo(CommandLine.arguments[2])
            return
        }
        if CommandLine.arguments.contains("--positions") {
            positions(dark: false)
            positions(dark: true)
            return
        }
        if CommandLine.arguments.count > 1 {
            let saved = try Measure.trace(URL(fileURLWithPath: CommandLine.arguments[1]))
            test("trace", saved, repeats: 2)
        }
        for (size, scale) in [(CGSize(width:960,height:600),1.0),(CGSize(width:1480,height:1614),2.0)] {
            edits(size, scale)
            for kind in ["still","blink","marker","square","noise8","noise14","noise18","noiseEdit",
                         "speckle","fade","slow","fast","page","table","scene"] {
                autoreleasepool {
                    let images = (0..<24).map { sample(size, scale, kind, $0) }
                    test("\(kind)-\(Int(size.width))", sequence(images, scale), repeats: 2)
                }
            }
        }
    }
}

/// A known screen-sharing sequence. Keep the header, document and marker
/// stable between labeled inputs so that inter-frame coding is the only
/// source of changes during the hold periods.
private extension AdmissionSweep {
    static let videoSize = CGSize(width: 960, height: 600)

    static func videoImage(_ frame: Int) -> CGImage {
        let bounds = CGRect(origin: .zero, size: videoSize)
        let background = sample(videoSize, 1, "table", min(24, max(0, frame-71)))
        let canvas = ChangeSamples.context(Int(videoSize.width), Int(videoSize.height))!
        canvas.draw(background, in: bounds)
        canvas.setFillColor(gray: 1, alpha: 1)
        canvas.fill(CGRect(x: 80, y: 4, width: 800, height: 32))
        let changed = (48..<72).contains(frame) && ((frame-48)/4).isMultiple(of: 2)
        let label = NSAttributedString(string: changed ? "在庫  9" : "在庫  8",
            attributes: [.font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.black])
        canvas.textPosition = CGPoint(x: 120, y: 12)
        CTLineDraw(CTLineCreateWithAttributedString(label), canvas)
        canvas.setFillColor(gray: 0.09, alpha: 1)
        canvas.fill(CGRect(x: 260 + 23 * min(max(frame-23, 0), 24), y: 20, width: 4, height: 4))
        return canvas.makeImage()!
    }

    static func videoFrameGroup(_ frame: Int) -> String {
        switch frame {
        case 24..<48: return "marker"
        case 48..<72 where frame.isMultiple(of: 4): return "edit"
        case 72..<96: return "scroll"
        default: return "hold"
        }
    }

    static func playVideo(_ encoding: String) throws {
        let w = Int(videoSize.width), h = Int(videoSize.height)
        let probes = Probe.all().filter { ["exact","old32","resized32","low","normal","high"].contains($0.name) }
        var hits: [String: [String: Int]] = [:]
        var totals: [String: Int] = [:]
        for frame in 0..<120 {
            try autoreleasepool {
                let data = FileHandle.standardInput.readData(ofLength: w*h*4)
                guard data.count == w*h*4, let provider = CGDataProvider(data: data as CFData),
                      let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                                          bytesPerRow: w*4, space: Measure.space, bitmapInfo: Measure.format,
                                          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
                else { throw CocoaError(.fileReadCorruptFile) }
                let sample = Sample(id: frame, nanos: UInt64(frame)*83_333_333, image: image, scale: 1)
                let group = videoFrameGroup(frame)
                if frame > 0 { totals[group, default: 0] += 1 }
                for probe in probes {
                    let decision = probe.visit(sample)
                    if frame > 0 && decision != "unchanged" { hits[group, default: [:]][probe.name, default: 0] += 1 }
                }
            }
        }
        guard FileHandle.standardInput.readData(ofLength: 1).isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        for (group, total) in totals.sorted(by: { $0.key < $1.key }) {
            let results: [[String:Any]] = probes.map {
                ["probe": $0.name, "changes": hits[group]?[$0.name] ?? 0, "tested": total]
            }
            let data = try JSONSerialization.data(withJSONObject: ["input":encoding+"-"+group,"results":results], options: [.sortedKeys])
            print(String(decoding: data, as: UTF8.self))
        }
    }
}
