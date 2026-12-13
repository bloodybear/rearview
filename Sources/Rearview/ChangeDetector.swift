import CoreGraphics
import Foundation

enum FrameChangeKind: Sendable, Equatable {
    case initial
    case unchanged
    case localOrScroll
    case scroll
    case sceneChange
}

struct FrameShift: Sendable, Equatable {
    let x: Int
    let y: Int

    static let zero = FrameShift(x: 0, y: 0)
}

struct FrameMotionEstimate: Sendable, Equatable {
    let kind: FrameChangeKind
    let shift: FrameShift
    let residual: Double
}

struct FrameChange: Sendable {
    /// Fraction of samples that cleared the threshold, zero when rejected.
    let changedRatio: Double
    let motion: FrameMotionEstimate
    /// Sub-cell damage in original, top-down pixels. Empty for broad motion.
    var damage: [CGRect] = []
    var reason: String = "grid"
    var heldCaret: CGRect?
    var confirmsReference = false
    var sampleThreshold: Int?
    // Presentation hints only. Never use this coarser box as recognition damage.
    var sampleBounds: CGRect?
    var sampleDensity: Double = 0
}

// Compare search policies on identical captures without changing any user
// preferences. Only diagnostic builds accept an override.
enum MotionSearch: String {
    case always, possible, broad, scene, disabled, verifiedBody

    static let selected: Self = {
#if !LST_EXCLUDE_DEBUG_FEATURES
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--measure-motion-search"), i + 1 < args.count,
           let choice = Self(rawValue: args[i + 1]) { return choice }
#endif
        return .verifiedBody
    }()
}

func classifyFrameMotion(
    previous: [UInt8], current: [UInt8], columns: Int, rows: Int,
    pixelThreshold: Int = 18, search: MotionSearch = .selected
) -> FrameMotionEstimate {
    guard columns > 0, rows > 0,
          previous.count == columns * rows, current.count == previous.count else {
        return FrameMotionEstimate(kind: .sceneChange, shift: .zero, residual: .infinity)
    }

    var changed = 0
    var zeroDifference = 0
    for index in current.indices {
        let difference = abs(Int(current[index]) - Int(previous[index]))
        zeroDifference += difference
        if difference >= pixelThreshold { changed += 1 }
    }
    guard changed > 0 else {
        return FrameMotionEstimate(kind: .unchanged, shift: .zero, residual: 0)
    }

    let changedRatio = Double(changed) / Double(current.count)
    let zeroResidual = Double(zeroDifference) / Double(current.count)
    // A shift cannot improve by four levels if the entire error is below
    // four. A scene replacement also requires at least 45% changed cells.
    let canBeScene = changedRatio >= 0.45
    let attempt: Bool
    switch search {
    case .always: attempt = true
    case .possible, .verifiedBody: attempt = canBeScene || zeroResidual >= 4
    case .broad: attempt = changedRatio >= 0.25
    case .scene: attempt = canBeScene
    case .disabled: attempt = false
    }
    if !attempt {
        let scene = canBeScene && zeroResidual >= 14
        return FrameMotionEstimate(kind: scene ? .sceneChange : .localOrScroll, shift: .zero, residual: zeroResidual)
    }
    var bestShift = FrameShift.zero
    var bestResidual = Double.infinity

    let maximumXShift = min(4, max(0, columns / 4))
    let maximumYShift = min(6, max(0, rows / 4))
    for yShift in -maximumYShift...maximumYShift {
        for xShift in -maximumXShift...maximumXShift where xShift != 0 || yShift != 0 {
            let overlapWidth = columns - abs(xShift)
            let overlapHeight = rows - abs(yShift)
            guard overlapWidth > 0, overlapHeight > 0,
                  Double(overlapWidth * overlapHeight) / Double(current.count) >= 0.70 else { continue }
            let currentX0 = max(0, xShift)
            let currentY0 = max(0, yShift)
            let previousX0 = max(0, -xShift)
            let previousY0 = max(0, -yShift)
            var difference = 0
            for row in 0..<overlapHeight {
                let currentBase = (currentY0 + row) * columns + currentX0
                let previousBase = (previousY0 + row) * columns + previousX0
                for column in 0..<overlapWidth {
                    difference += abs(
                        Int(current[currentBase + column]) - Int(previous[previousBase + column])
                    )
                }
            }
            let residual = Double(difference) / Double(overlapWidth * overlapHeight)
            if residual < bestResidual {
                bestResidual = residual
                bestShift = FrameShift(x: xShift, y: yShift)
            }
        }
    }

    if bestShift != .zero, bestResidual <= 10, zeroResidual - bestResidual >= 4 {
        return FrameMotionEstimate(kind: .scroll, shift: bestShift, residual: bestResidual)
    }
    if canBeScene, bestResidual >= 14 {
        // Fixed chrome can dominate the residual when the document moves.
        // Count only cells which really changed in place. Unchanged headers
        // and empty margins must not provide evidence for translation reuse.
        if search == .verifiedBody, bestShift.x == 0, bestShift.y != 0, zeroResidual - bestResidual >= 4 {
            var support = 0, total = 0
            let dy = bestShift.y * columns
            for i in current.indices where previous.indices.contains(i - dy) {
                guard abs(Int(current[i]) - Int(previous[i])) >= pixelThreshold else { continue }
                total += 1
                if abs(Int(current[i]) - Int(previous[i - dy])) <= 10 { support += 1 }
            }
            if support * 4 >= current.count && support * 3 >= total * 2 {
                return FrameMotionEstimate(kind: .scroll, shift: bestShift, residual: bestResidual)
            }
        }
        return FrameMotionEstimate(kind: .sceneChange, shift: .zero, residual: bestResidual)
    }
    return FrameMotionEstimate(
        kind: .localOrScroll, shift: bestShift, residual: min(zeroResidual, bestResidual)
    )
}

/// The shared automatic admission gate. A rejected sample never advances the
/// reference, so small edits and slow fades can accumulate across captures.
final class ChangeDetector {
    private let columns = 32
    private let rows = 24
    private var previous: [UInt8]?
    private var reference: CGImage?
    private(set) var samples: ChangeSamples?
    // Quiet captures may confirm stability without advancing the reference.
    // Retained AX artwork needs the samples of its own capture in that case.
    private(set) var observedSamples: ChangeSamples?
    private var candidate: CGRect?
    private(set) var candidateDeadline: UInt64?
    private var blink: CGRect?

    func reset() {
        previous = nil
        reference = nil
        samples = nil
        observedSamples = nil
        clearCaret()
        blink = nil
    }

    func resampleReference(_ sensitivity: ChangeSensitivity) {
        if let reference, let sample = samples {
            samples = ChangeSamples(reference, scale: sample.scale, sensitivity: sensitivity)
        }
        clearCaret()
        blink = nil
    }

    private func clearCaret() {
        candidate = nil
        candidateDeadline = nil
    }

    // Converting a large sRGB capture to gray before shrinking it can make
    // Core Graphics transform millions of pixels on the capture path. Scale
    // in the capture format first, then color-convert just 32 × 24 samples.
    private func luminanceGrid(_ image: CGImage) -> [UInt8]? {
        let bounds = CGRect(x: 0, y: 0, width: columns, height: rows)
        guard let thumbnail = ChangeSamples.context(columns, rows) else { return nil }
        thumbnail.interpolationQuality = .low
        thumbnail.draw(image, in: bounds)
        guard let small = thumbnail.makeImage() else { return nil }
        var pixels = [UInt8](repeating: 0, count: columns * rows)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: columns, height: rows,
                bitsPerComponent: 8, bytesPerRow: columns, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(small, in: bounds)
            return true
        }
        return rendered ? pixels : nil
    }

    func analyze(_ image: CGImage, scale: Double = 1,
                 sensitivity: ChangeSensitivity = .normal,
                 now: UInt64 = DispatchTime.now().uptimeNanoseconds,
                 observation: (([UInt8], [UInt8]?) -> Void)? = nil) -> FrameChange {
        var threshold = sensitivity.threshold
        func unchanged(_ reason: String) -> FrameChange {
            if let observation, let grid = luminanceGrid(image) { observation(grid, previous) }
            return FrameChange(changedRatio: 0,
                               motion: .init(kind: .unchanged, shift: .zero, residual: 0), reason: reason,
                               sampleThreshold: threshold)
        }
        func quiet(_ reason: String, confirms: Bool = false) -> FrameChange {
            let returned = candidate != nil
            if let candidate { blink = candidate }
            clearCaret()
            var value = unchanged(returned ? "caret_return" : reason)
            value.confirmsReference = confirms
            return value
        }
        let scale = scale.isFinite ? min(8, max(1, scale)) : 1
        if let samples, samples.sensitivity != sensitivity { resampleReference(sensitivity) }
        if reference === image {
            observedSamples = samples
            return quiet("identical", confirms: true)
        }
        let current = ChangeSamples(image, scale: scale, sensitivity: sensitivity)
        observedSamples = current
        let first = reference == nil
        let compatible = reference?.width == image.width && reference?.height == image.height
        var damage: [CGRect] = []
        var reason = "grid"
        var sampledRatio: Double?
        var sampleBounds: CGRect?
        var sampleDensity = 0.0
        if compatible, let reference, let current, let samples,
           samples.width == current.width, samples.height == current.height {
            if current.values == samples.values { return quiet("sample_equal", confirms: true) }
            guard var delta = current.compare(to: samples, image: image, threshold: threshold) else {
                // Pending work may use the latest pixels during cooldown.
                // A subthreshold shift never moves the admission baseline.
                return quiet("sample_quiet", confirms: true)
            }
            if delta.isDiffuse {
                threshold = sensitivity.diffuseThreshold
                guard let stronger = current.compare(to: samples, image: image, threshold: threshold) else {
                    return quiet("diffuse_noise", confirms: true)
                }
                delta = stronger
            }
            sampledRatio = Double(delta.count) / Double(current.values.count)
            sampleBounds = delta.box
            sampleDensity = min(1, Double(delta.count) * Double(image.width * image.height)
                / (Double(current.values.count) * max(1, delta.box.width * delta.box.height)))
            // A single changed sample may be a digit, a blink or noise. Only
            // inspect its neighborhood, never the full source buffers.
            if let detail = current.inspect(delta, from: reference, to: image, threshold: threshold) {
                if let bar = detail.bar {
                    if candidate != bar {
                        candidate = bar
                        candidateDeadline = now &+ 800_000_000
                    }
                    if let deadline = candidateDeadline, now < deadline {
                        var held = unchanged(blink == bar ? "caret_blink" : "caret_candidate")
                        held.heldCaret = bar
                        return held
                    }
                    reason = "persistent_bar"
                } else {
                    guard !detail.damage.isEmpty else { return quiet("small_area") }
                    reason = "local_detail"
                }
                damage = detail.damage
            } else if current.values.count > 1024 && (!delta.clustered || (sensitivity == .low && delta.count < 5)) {
                return quiet("isolated_samples")
            }
        }

        guard let pixels = luminanceGrid(image) else {
            reset()
            return FrameChange(changedRatio: 1,
                motion: .init(kind: .sceneChange, shift: .zero, residual: .infinity), reason: "grid_unavailable")
        }
        observation?(pixels, previous)
        // Fall back to the motion grid if the thumbnail could not be
        // allocated. Do not advance the reference on a rejected capture.
        if sampledRatio == nil, let previous, compatible {
            var cells = 0
            for i in pixels.indices where abs(Int(pixels[i]) - Int(previous[i])) >= 18 { cells += 1 }
            guard cells > 0 else {
                clearCaret()
                return FrameChange(changedRatio: 0, motion: .init(kind: .unchanged, shift: .zero, residual: 0),
                                   reason: "grid_quiet", confirmsReference: true)
            }
            sampledRatio = Double(cells) / Double(pixels.count)
        }
        defer {
            self.previous = pixels
            self.reference = image
            self.samples = current
            clearCaret()
            blink = nil
        }
        guard let previous, compatible, let sampledRatio else {
            return FrameChange(changedRatio: 1,
                               motion: .init(kind: first ? .initial : .sceneChange, shift: .zero, residual: 0),
                               reason: first ? "initial" : "size")
        }
        var motion = classifyFrameMotion(previous: previous, current: pixels, columns: columns, rows: rows)
        if motion.kind == .unchanged {
            motion = .init(kind: .localOrScroll, shift: .zero, residual: motion.residual)
            if reason == "grid" { reason = "sample_change" }
        }
        return FrameChange(changedRatio: sampledRatio, motion: motion, damage: damage, reason: reason,
                           sampleThreshold: threshold, sampleBounds: sampleBounds, sampleDensity: sampleDensity)
    }
}
