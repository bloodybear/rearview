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
    let regionOfInterest: CGRect?
    let changedRatio: Double
    let fingerprint: UInt64
    let motion: FrameMotionEstimate
    /// Sub-cell damage in original, top-down pixels. Empty for broad motion.
    var damage: [CGRect] = []
    var reason: String = "grid"
    var heldCaret: CGRect?
}

func classifyFrameMotion(
    previous: [UInt8], current: [UInt8], columns: Int, rows: Int,
    pixelThreshold: Int = 18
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
    if changedRatio >= 0.45, bestResidual >= 14 {
        return FrameMotionEstimate(kind: .sceneChange, shift: .zero, residual: bestResidual)
    }
    return FrameMotionEstimate(
        kind: .localOrScroll, shift: bestShift, residual: min(zeroResidual, bestResidual)
    )
}

/// The single admission point for automatic content changes. Sampling luminance
/// gives us motion cheaply. Resolve small changes inside the same grid before
/// updating its reference, including changes missed by the luminance samples.
final class ChangeDetector {
    private let columns = 32
    private let rows = 24
    private var previous: [UInt8]?
    private var reference: CGImage?
    private var referencePixels: FramePixels?
    private var previousHash: UInt64 = 0
    private var candidate: CGRect?
    private(set) var candidateDeadline: UInt64?
    private var blink: CGRect?

    func reset() {
        previous = nil
        reference = nil
        referencePixels = nil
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
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let thumbnail = CGContext(data: nil, width: columns, height: rows, bitsPerComponent: 8,
                  bytesPerRow: columns * 4, space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        thumbnail.interpolationQuality = .low
        thumbnail.setBlendMode(.copy)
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
                 now: UInt64 = DispatchTime.now().uptimeNanoseconds,
                 observation: (([UInt8], [UInt8]?) -> Void)? = nil) -> FrameChange {
        // The capture path already owns packed BGRA. A byte-identical frame
        // needs neither a color conversion nor a new motion estimate.
        var raw: FramePixels?
        if let original = reference, let previous, original.width == image.width, original.height == image.height {
            if original !== image {
                if referencePixels == nil { referencePixels = FramePixels(original) }
                raw = FramePixels(image)
            }
            if original === image || (raw != nil && raw?.data == referencePixels?.data) {
                let returned = candidate != nil
                if let candidate { blink = candidate }
                clearCaret()
                observation?(previous, previous)
                return FrameChange(regionOfInterest: nil, changedRatio: 0, fingerprint: previousHash,
                                   motion: .init(kind: .unchanged, shift: .zero, residual: 0),
                                   reason: returned ? "caret_return" : "identical")
            }
        }
        guard let pixels = luminanceGrid(image) else {
            reset()
            return FrameChange(
                regionOfInterest: nil, changedRatio: 1, fingerprint: 0,
                motion: FrameMotionEstimate(kind: .sceneChange, shift: .zero, residual: .infinity),
                reason: "grid_unavailable"
            )
        }
        observation?(pixels, previous)
        var hash: UInt64 = 1469598103934665603
        for value in pixels { hash = (hash ^ UInt64(value)) &* 1099511628211 }

        func unchanged(_ reason: String) -> FrameChange {
            FrameChange(regionOfInterest: nil, changedRatio: 0, fingerprint: hash,
                        motion: .init(kind: .unchanged, shift: .zero, residual: 0), reason: reason)
        }
        func accept(_ raw: FramePixels? = nil) {
            self.previous = pixels
            previousHash = hash
            reference = image
            referencePixels = raw
            clearCaret()
            blink = nil
        }
        guard let previous, let original = reference, original.width == image.width,
              original.height == image.height else {
            let first = reference == nil
            accept()
            return FrameChange(regionOfInterest: CGRect(x: 0, y: 0, width: 1, height: 1),
                               changedRatio: 1, fingerprint: hash,
                               motion: .init(kind: first ? .initial : .sceneChange, shift: .zero, residual: 0),
                               reason: first ? "initial" : "size")
        }
        var motion = classifyFrameMotion(previous: previous, current: pixels, columns: columns, rows: rows)
        var cells = Set<Int>()
        for i in pixels.indices where abs(Int(pixels[i]) - Int(previous[i])) >= 18 {
            cells.insert(i)
        }
        var damage: [CGRect] = []
        var reason = "grid"
        if cells.count <= 16 && motion.kind != .scroll && motion.kind != .sceneChange {
            if let before = referencePixels, let raw {
                let delta = before.difference(to: raw)
                if scale >= 1, let bar = delta.verticalBar, bar.width <= 2 * scale,
                   (8 * scale...40 * scale).contains(bar.height) {
                    if candidate != bar {
                        candidate = bar
                        candidateDeadline = now &+ 800_000_000
                    }
                    // Keep the accepted reference while the caret is visible.
                    // A permanent bar (a real edit) must eventually be admitted.
                    if let deadline = candidateDeadline, now < deadline {
                        var held = unchanged(blink == bar ? "caret_blink" : "caret_candidate")
                        held.heldCaret = bar
                        return held
                    }
                    reason = "persistent_bar"
                } else if cells.isEmpty {
                    reason = "subcell"
                }
                damage = delta.boxes
                let sx = Double(columns) / Double(image.width), sy = Double(rows) / Double(image.height)
                for box in damage {
                    let right = min(columns - 1, Int((box.maxX - 1) * sx))
                    let bottom = min(rows - 1, Int((box.maxY - 1) * sy))
                    for y in Int(box.minY * sy)...bottom {
                        for x in Int(box.minX * sx)...right { cells.insert(y * columns + x) }
                    }
                }
                if motion.kind == .unchanged {
                    motion = .init(kind: .localOrScroll, shift: .zero, residual: motion.residual)
                }
            } else if cells.isEmpty {
                clearCaret()
                return unchanged("grid_only")
            }
        }
        accept(raw)
        var minX = columns, minY = rows, maxX = -1, maxY = -1
        for i in cells {
            minX = min(minX, i % columns); minY = min(minY, i / columns)
            maxX = max(maxX, i % columns); maxY = max(maxY, i / columns)
        }
        let x0 = max(0, minX - 1), x1 = min(columns - 1, maxX + 1)
        let y0 = max(0, minY - 1), y1 = min(rows - 1, maxY + 1)
        let region = CGRect(x: CGFloat(x0) / CGFloat(columns),
                            y: CGFloat(rows - y1 - 1) / CGFloat(rows),
                            width: CGFloat(x1 - x0 + 1) / CGFloat(columns),
                            height: CGFloat(y1 - y0 + 1) / CGFloat(rows))
        return FrameChange(regionOfInterest: region, changedRatio: Double(cells.count) / Double(columns * rows),
                           fingerprint: hash, motion: motion, damage: damage, reason: reason)
    }
}
