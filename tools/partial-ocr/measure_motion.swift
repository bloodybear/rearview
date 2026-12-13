// Known 32 x 24 translations, local edits and unrelated pages. Run with
// swiftc -O -whole-module-optimization Sources/Rearview/Change{Detector,Sampling}.swift tools/partial-ocr/measure_motion.swift -o /tmp/motion
import Foundation

@main private enum MotionStudy {
    typealias Pair = (source: [UInt8], next: [UInt8])
    static let width = 32, height = 24

    static func pattern(_ seed: Int, density: Int) -> [UInt8] {
        var state = UInt64(seed)
        return (0..<(width * height)).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (state >> 32) % 100 < density ? UInt8((state >> 24) % 180) : 255
        }
    }

    static func input(_ name: String, _ index: Int) -> Pair {
        let source = pattern(index, density: name == "sparse" ? 6 : 80)
        var next = source
        switch name {
        case "edit":
            for i in 0...index % 16 { next[(index + i) % next.count] ^= 255 }
        case "unrelatedHeader":
            next = pattern(3000 + index, density: 80)
            next.replaceSubrange(0..<(3*width), with: source.prefix(3*width))
        case "scene":
            next = pattern(1000 + index, density: 85)
        default:
            let amount = (index % 6 + 1) * (index % 2 == 0 ? 1 : -1)
            for y in 0..<height where (0..<height).contains(y - amount) {
                if name == "header" && y < 3 { continue }
                for x in 0..<width {
                    next[y * width + x] = source[(y-amount) * width + x]
                }
            }
        }
        return (source, next)
    }

    static func main() {
        for name in ["edit", "sparse", "dense", "header", "scene", "unrelatedHeader"] {
            let inputs = (0..<100).map { input(name, $0) }
            for policy in [MotionSearch.always, .possible, .broad, .scene, .disabled, .verifiedBody] {
                var scrolls = 0, scenes = 0, checksum = 0
                let started = clock()
                for _ in 0..<20 {
                    for pair in inputs {
                        let result = classifyFrameMotion(previous: pair.source, current: pair.next, columns: width,
                                                         rows: height, search: policy)
                        if result.kind == .scroll { scrolls += 1 }
                        if result.kind == .sceneChange { scenes += 1 }
                        checksum += result.shift.y
                    }
                }
                let cost = Double(clock() - started) * 1e6 / Double(CLOCKS_PER_SEC) / Double(inputs.count * 20)
                print(name, policy.rawValue, scrolls / 20, scenes / 20, checksum / 20, String(format: "%.2f", cost))
            }
        }
    }
}
