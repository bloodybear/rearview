import Foundation
import CoreGraphics

/// Uses evidence already available for this exact capture. A strong Yomi
/// observation can fill a hole, or replace a weak Vision line only if the
/// pair is unambiguous in both directions. Never attach one engine's text
/// to the other engine's geometry, colors or selection fragments.
enum HybridOCRReconciliation {
    struct Result {
        let batch: OCRService.RecognitionBatch
        let added: Set<UUID>
        let replaced: Set<UUID>
    }

    static func merge(vision: OCRService.RecognitionBatch, yomi: OCRService.RecognitionBatch,
                      size: CGSize, regions: [CGRect]?, direction: TranslationDirection,
                      includesEnglish: Bool) -> Result {
        let original = vision.lines
        let grid = OCRBoxGrid(boxes: original.map { OCRPartialSnapshot.pixels($0.normalizedRect, size: size) })
        let candidates = yomi.lines
        var matches = [[Int]](repeating: [], count: candidates.count)
        var votes = [Int](repeating: 0, count: original.count)
        var boxes: [CGRect] = []
        for (i, line) in candidates.enumerated() {
            let box = OCRPartialSnapshot.pixels(line.normalizedRect, size: size)
            boxes.append(box)
            for j in grid.intersecting(box) {
                let other = grid.boxes[j], intersection = box.intersection(other)
                guard intersection.width >= 0.18 * min(box.width, other.width),
                      intersection.height >= 0.35 * min(box.height, other.height) else { continue }
                matches[i].append(j)
                votes[j] += 1
            }
        }

        func language(_ line: RecognizedLine) -> TranslationSource {
            line.translationSource ?? EnglishSentencePolicy.classify(line.sourceText,
                direction: direction, enabled: includesEnglish)
        }
        var lines = original
        var added = Set<UUID>(), replaced = Set<UUID>()
        for (i, candidate) in candidates.enumerated() {
            let box = boxes[i]
            guard candidate.confidence >= 0.90, language(candidate) != .excluded,
                  regions?.contains(where: { $0.contains(box) }) ?? true else { continue }
            var chosen = candidate
            chosen.ocrProvider = .yomi
            if matches[i].isEmpty {
                lines.append(chosen)
            } else {
                guard matches[i].count == 1, let j = matches[i].first, votes[j] == 1 else { continue }
                let other = grid.boxes[j], old = original[j]
                guard old.confidence < 0.90, language(old) == language(candidate),
                      box.intersection(other).width >= 0.65 * max(box.width, other.width),
                      abs(box.midY - other.midY) <= 0.40 * max(box.height, other.height),
                      old.sourceText.filter({ !$0.isWhitespace }) != candidate.sourceText.filter({ !$0.isWhitespace })
                else { continue }
                lines[j] = chosen
                replaced.insert(old.id)
            }
            added.insert(chosen.id)
        }
        guard !added.isEmpty else { return Result(batch: vision, added: [], replaced: []) }
        let debug = vision.debugItems.filter { !replaced.contains($0.id) } +
            yomi.debugItems.filter { added.contains($0.id) }
        let batch = OCRService.RecognitionBatch(lines: lines, debugItems: debug,
            rawObservationCount: vision.rawObservationCount - replaced.count + added.count,
            missingCandidateCount: vision.missingCandidateCount, confidenceRejected: vision.confidenceRejected)
        return Result(batch: batch, added: added, replaced: replaced)
    }
}
