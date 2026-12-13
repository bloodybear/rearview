import CoreGraphics
import Foundation

enum OCRScrollPreference {
    static var key: String { OCRProfile.active().scrollEnabledKey }
    static func enabled(in defaults: UserDefaults = .standard) -> Bool {
        OCRPartialPreference.enabled(in: defaults) && load(from: defaults)
    }
    static func load(from defaults: UserDefaults = .standard) -> Bool {
        OCRProfile.active(in: defaults).scrollSelected(in: defaults)
    }
}

struct OCRScrollPlan: Sendable {
    let geometry: OCRScrollGeometry
    let alignedReference: FrameComparisonImage
    let comparison: FrameComparisonImage
    let dirty: [CGRect]
}

extension FrameComparisonImage {
    func cgImage() -> CGImage? {
        let data = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
            bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    func moving(_ geometry: OCRScrollGeometry) -> Self {
        var aligned = self
        let body = geometry.body.integral
        let x0 = max(0, Int(body.minX)), x1 = min(width, Int(body.maxX))
        let y0 = max(0, Int(body.minY)), y1 = min(height, Int(body.maxY))
        for y in y0..<y1 {
            let source = y - geometry.deltaY
            guard source >= y0, source < y1 else { continue }
            aligned.pixels.replaceSubrange((y*width+x0)..<(y*width+x1),
                with: pixels[(source*width+x0)..<(source*width+x1)])
        }
        return aligned
    }
}

extension OCRScrollPlan {
    static func make(previous: FrameComparisonImage, current: FrameComparisonImage,
                     coarsePrevious: FrameComparisonImage?, coarseCurrent: FrameComparisonImage?,
                     registrationHint: Int? = nil) -> Self? {
        let hint = registrationHint ?? coarsePrevious.flatMap { old in coarseCurrent.flatMap { new in
            OCRScrollEstimate.candidate(previous: old, current: new).map {
                Int((Double($0.deltaY) * Double(current.height) / Double(new.height)).rounded())
            }
        } }
        guard let geometry = OCRScrollMatcher.estimate(previous: previous, current: current, hint: hint) else { return nil }
        let aligned = previous.moving(geometry)
        guard let image = aligned.cgImage(),
              let comparison = FrameComparisonImage.make(image, frameID: previous.frameID,
                divisor: FrameComparisonProfile.divisor, quality: FrameComparisonProfile.quality),
              let currentImage = current.cgImage(),
              let reduced = FrameComparisonImage.make(currentImage, frameID: current.frameID,
                divisor: FrameComparisonProfile.divisor, quality: FrameComparisonProfile.quality),
              var dirty = reduced.regions(comparedTo: comparison, threshold: FrameComparisonProfile.threshold) else { return nil }
        let body = geometry.body, dy = CGFloat(geometry.deltaY)
        dirty.append(CGRect(x: body.minX, y: dy > 0 ? body.minY : body.maxY + dy,
                            width: body.width, height: abs(dy)))
        return Self(geometry: geometry, alignedReference: aligned, comparison: comparison, dirty: dirty)
    }

    /// Project all geometry, preserving identities and cached translations. A
    /// boundary box is removed and both its possible locations are re-recognized.
    func project(_ snapshot: OCRPartialSnapshot, scale: Double) -> (OCRPartialSnapshot, [CGRect]) {
        let body = geometry.body, dy = CGFloat(geometry.deltaY), size = snapshot.size
        let bounds = CGRect(origin: .zero, size: size)
        var dirty = self.dirty
        func mapped(_ rect: CGRect) -> CGRect? {
            let box = OCRPartialSnapshot.pixels(rect, size: size)
            guard box.intersects(body) else { return rect }
            let moved = box.offsetBy(dx: 0, dy: dy)
            guard body.contains(box), body.contains(moved), bounds.contains(moved) else {
                // A line leaving the body does not invalidate its old screen
                // position: another retained line may now occupy it. Only the
                // still-visible fragment needs recognition. A source box that
                // straddles the inferred body also invalidates its fixed part.
                let invalid = body.contains(box) ? [moved.intersection(body)] : [box, moved.intersection(body)]
                for r in invalid {
                    let clipped = r.intersection(bounds)
                    if !clipped.isNull, !clipped.isEmpty { dirty.append(clipped) }
                }
                return nil
            }
            return OCRPartialSnapshot.normalized(moved, size: size)
        }
        let lines = snapshot.batch.lines.compactMap { line -> RecognizedLine? in
            guard let rect = mapped(line.normalizedRect) else { return nil }
            var result = RecognizedLine(id: line.id, sourceText: line.sourceText, normalizedRect: rect,
                confidence: line.confidence, background: line.background, foreground: line.foreground,
                selectionFragments: line.selectionFragments.compactMap { fragment in
                    mapped(fragment.normalizedRect).map { .init(text: fragment.text, normalizedRect: $0) }
                }, selectionGeometrySource: rect == line.normalizedRect ? line.selectionGeometrySource :
                    line.selectionGeometrySource?.mapped(to: CGRect(x: 0, y: -dy,
                        width: size.width, height: size.height), frameSize: size))
            result.translationSource = line.translationSource
            result.ocrProvider = line.ocrProvider
            return result
        }
        let debug = snapshot.batch.debugItems.compactMap { item -> OCRDebugItem? in
            guard let rect = mapped(item.normalizedRect) else { return nil }
            return OCRDebugItem(id: item.id, status: item.status, rawText: item.rawText, confidence: item.confidence,
                recognitionLanguages: item.recognitionLanguages, translatedText: item.translatedText, normalizedRect: rect)
        }
        let rejected = snapshot.batch.confidenceRejected.compactMap { item -> OCRService.RejectedCandidate? in
            guard let rect = mapped(item.normalizedRect) else { return nil }
            return .init(text: item.text, normalizedRect: rect, confidence: item.confidence, alternatives: item.alternatives)
        }
        let ids = Set(lines.map(\.id))
        let batch = OCRService.RecognitionBatch(lines: lines, debugItems: debug,
            rawObservationCount: debug.count, missingCandidateCount: debug.filter { $0.status == .noCandidate }.count,
            confidenceRejected: rejected)
        // The same boundary may occur in a line, debug item and selection
        // fragment. Compact seeds before the existing planner's count guard.
        var merged: [CGRect] = []
        for var region in dirty {
            var index = 0
            while index < merged.count {
                if region.intersects(merged[index]) || region.contains(merged[index]) {
                    region = region.union(merged.remove(at: index)); index = 0
                } else { index += 1 }
            }
            merged.append(region)
        }
        return (OCRPartialSnapshot(batch: batch, key: snapshot.key, frameID: snapshot.frameID,
            size: size, scale: scale, translations: snapshot.translations.filter { ids.contains($0.key) }), merged)
    }
}

struct OCRScrollComparison: Sendable {
    let current: FrameComparisonImage?
    let plan: OCRScrollPlan?
    let seconds: Double
}

extension FrameComparisonWorker {
    func patchScrollReference(_ reference: FrameComparisonImage, current: FrameComparisonImage,
                              regions: [CGRect]) -> FrameComparisonImage {
        var result = reference
        result.apply(current, inside: regions)
        return result
    }

    func scroll(_ image: CGImage, frameID: UInt64, reference: FrameComparisonImage?,
                coarseReference: FrameComparisonImage?, coarseCurrent: FrameComparisonImage?,
                attempt: Bool) -> OCRScrollComparison {
        let started = DispatchTime.now().uptimeNanoseconds
        let current = FrameComparisonImage.make(image, frameID: frameID, divisor: 1, quality: .none)
        let plan = attempt ? reference.flatMap { old in current.flatMap { new in
            OCRScrollPlan.make(previous: old, current: new, coarsePrevious: coarseReference, coarseCurrent: coarseCurrent)
        } } : nil
        return OCRScrollComparison(current: current, plan: plan,
            seconds: Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9)
    }
}
