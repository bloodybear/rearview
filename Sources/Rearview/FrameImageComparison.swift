import CoreGraphics

struct FrameComparisonImage: Sendable {
    var frameID: UInt64
    let sourceSize: CGSize
    let width: Int
    let height: Int
    var pixels: [UInt8]

    static func make(_ image: CGImage, frameID: UInt64, divisor: Int = 32,
                     quality: CGInterpolationQuality = .low) -> Self? {
        guard divisor > 0 else { return nil }
        var pixels: [UInt8] = []
        return render(image, frameID: frameID, divisor: divisor, quality: quality, pixels: &pixels)
    }

    static func render(_ image: CGImage, frameID: UInt64, divisor: Int,
                       quality: CGInterpolationQuality, pixels: inout [UInt8]) -> Self? {
        guard divisor > 0 else { return nil }
        let width = max(1, (image.width + divisor - 1) / divisor)
        let height = max(1, (image.height + divisor - 1) / divisor)
        if pixels.count != width * height { pixels = [UInt8](repeating: 0, count: width * height) }
        let success = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            // Captures may have transparent rounded corners. Reset the reused
            // destination so alpha compositing cannot accumulate old pixels.
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.interpolationQuality = quality
            // CGContext's bitmap row order already matches CGImage crop coordinates.
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard success else { return nil }
        return Self(frameID: frameID, sourceSize: CGSize(width: image.width, height: image.height),
            width: width, height: height, pixels: pixels)
    }

    func regions(comparedTo reference: Self, threshold: Int = 8) -> [CGRect]? {
        guard width == reference.width, height == reference.height, sourceSize == reference.sourceSize else { return nil }
        var mask: [UInt8] = [], queue: [Int] = []
        return regions(comparedTo: reference, threshold: threshold, mask: &mask, queue: &queue)
    }

    func regions(comparedTo reference: Self, threshold: Int, mask changed: inout [UInt8], queue: inout [Int]) -> [CGRect]? {
        guard width == reference.width, height == reference.height, sourceSize == reference.sourceSize else { return nil }
        if changed.count != pixels.count { changed = [UInt8](repeating: 0, count: pixels.count) }
        for index in pixels.indices { changed[index] = abs(Int(pixels[index]) - Int(reference.pixels[index])) >= max(1, threshold) ? 1 : 0 }
        var regions: [CGRect] = []
        for seed in changed.indices where changed[seed] != 0 {
            changed[seed] = 0
            queue.removeAll(keepingCapacity: true); queue.append(seed)
            var cursor = 0, x0 = seed % width, x1 = x0, y0 = seed / width, y1 = y0
            while cursor < queue.count {
                let item = queue[cursor]; cursor += 1
                let x = item % width, y = item / width
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
                for ny in max(0, y-1)...min(height-1, y+1) {
                    for nx in max(0, x-1)...min(width-1, x+1) {
                        let next = ny * width + nx
                        if changed[next] != 0 { changed[next] = 0; queue.append(next) }
                    }
                }
            }
            let sx = sourceSize.width / CGFloat(width), sy = sourceSize.height / CGFloat(height)
            let rect = CGRect(x: CGFloat(max(0,x0-2))*sx, y: CGFloat(max(0,y0-2))*sy,
                width: CGFloat(min(width,x1+3)-max(0,x0-2))*sx,
                height: CGFloat(min(height,y1+3)-max(0,y0-2))*sy)
            regions.append(rect.integral.intersection(CGRect(origin: .zero, size: sourceSize)))
        }
        return regions
    }

    mutating func apply(_ current: Self, inside regions: [CGRect]) {
        guard sourceSize == current.sourceSize, width == current.width, height == current.height else { return }
        let sx = sourceSize.width / CGFloat(width), sy = sourceSize.height / CGFloat(height)
        for region in regions {
            let x0 = max(0, Int(ceil(region.minX/sx))), x1 = min(width, Int(floor(region.maxX/sx)))
            let y0 = max(0, Int(ceil(region.minY/sy))), y1 = min(height, Int(floor(region.maxY/sy)))
            guard x0 < x1, y0 < y1 else { continue }
            for y in y0..<y1 {
                let range = (y*width+x0)..<(y*width+x1)
                pixels.replaceSubrange(range, with: current.pixels[range])
            }
        }
        frameID = current.frameID
    }
}

struct FrameComparisonResult: Sendable {
    let current: FrameComparisonImage?
    let regions: [CGRect]?
    let renderSeconds: Double
    let differenceSeconds: Double
}

/// One serial worker; capture delivery and AppKit never perform the pixel work.
actor FrameComparisonWorker {
    private var pixels: [UInt8] = []
    private var mask: [UInt8] = []
    private var floodQueue: [Int] = []

    func compare(_ image: CGImage, frameID: UInt64, reference: FrameComparisonImage?) -> FrameComparisonResult {
        let started = DispatchTime.now().uptimeNanoseconds
        let current = FrameComparisonImage.render(image, frameID: frameID,
            divisor: FrameComparisonProfile.divisor, quality: FrameComparisonProfile.quality, pixels: &pixels)
        let rendered = DispatchTime.now().uptimeNanoseconds
        let regions: [CGRect]?
        if let current, let reference {
            regions = current.regions(comparedTo: reference, threshold: FrameComparisonProfile.threshold, mask: &mask, queue: &floodQueue)
        } else { regions = nil }
        return FrameComparisonResult(current: current, regions: regions,
            renderSeconds: Double(rendered-started)/1e9,
            differenceSeconds: Double(DispatchTime.now().uptimeNanoseconds-rendered)/1e9)
    }
}

enum FrameComparisonProfile {
    private static var selection: (Int, Int, CGInterpolationQuality) {
#if !LST_EXCLUDE_DEBUG_FEATURES
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--comparison-profile"), index + 1 < args.count {
            let parts = args[index+1].split(separator: ":")
            if parts.count == 3, let divisor = Int(parts[0]), [16,32,64].contains(divisor),
               let threshold = Int(parts[1]), [2,4,8,12,18].contains(threshold), ["low","medium"].contains(String(parts[2])) {
                return (divisor, threshold, parts[2] == "low" ? .low : .medium)
            }
        }
#endif
        // Native and browser paragraph sweeps retained in .local/ocr-comparison.
        // /32 low missed browser paragraphs; medium resampling exceeded the live budget.
        return (16, 18, .low)
    }
    static var divisor: Int { selection.0 }
    static var threshold: Int { selection.1 }
    static var quality: CGInterpolationQuality { selection.2 }
}

/// The detector has already admitted this capture. The comparison worker only
/// chooses where to read. Its baseline may lag the detector during translation.
struct CaptureDamage: Sendable {
    let referenceID: UInt64
    let boxes: [CGRect]
}

struct RecognitionReference: Sendable {
    let id: UInt64
    let image: CGImage
    var samples: ChangeSamples? = nil
}

extension FrameComparisonWorker {
    func planRegions(_ sampled: [CGRect]?, capture: CGImage, referenceID: UInt64?,
                     reference: RecognitionReference?, damage: CaptureDamage?, samples: ChangeSamples? = nil) -> [CGRect]? {
        guard var regions = sampled, let referenceID else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: capture.width, height: capture.height)
        guard !regions.contains(where: { $0.contains(bounds) }) else { return regions }
        let additional: [CGRect]
        if let damage, damage.referenceID == referenceID {
            additional = damage.boxes
        } else {
            // A queued edit can predate the latest detector pair. Even a
            // nonempty sample can miss a second edit elsewhere on the page.
            guard let reference, reference.id == referenceID,
                  reference.image.width == capture.width, reference.image.height == capture.height,
                  let after = samples ?? ChangeSamples(capture, scale: 1, sensitivity: .high) else { return nil }
            let cached = reference.samples
            let compatible = cached?.width == after.width && cached?.height == after.height
            guard let before = compatible ? cached : ChangeSamples(reference.image, scale: after.scale,
                                                                    sensitivity: after.sensitivity) else { return nil }
            additional = after.bands(since: before, size: bounds.size)
        }
        for box in additional where !regions.contains(where: { $0.contains(box) }) {
            // Give an appended glyph enough context to invalidate the old line.
            let padded = box.insetBy(dx: -16, dy: -16).intersection(bounds)
            if let i = regions.firstIndex(where: { $0.intersects(padded) }) {
                regions[i] = regions[i].union(padded)
            } else {
                regions.append(padded)
            }
        }
        return regions
    }
}
