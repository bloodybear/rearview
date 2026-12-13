import CoreGraphics
import Foundation
import NotionAXCore

/// Keep cancellation local to this frame's waiter. An identical request for
/// another visible paragraph can continue to use the broker's shared work.
@MainActor final class AXPreviewWork {
    enum Key: Hashable, Sendable {
        case paragraph(Int)
        case image(Int)
    }

    struct Reference: Sendable {
        let task: UInt64
        let frame: AXPreviewCapture
        let regions: [Key: [CGRect]]
    }

    let reference: Reference
    var imageRecognized: (@MainActor ([RecognizedLine], CGRect) -> Void)?
    private var cancellations: [Key: @MainActor () -> Void] = [:]
    private var finished: Set<Key> = []
    private var discarded: Set<Key> = []
    var incomplete: Bool { !discarded.isEmpty }
    var withdrawnCount: Int { discarded.count }

    init(reference: Reference) { self.reference = reference }

    convenience init(task: UInt64, frame: SessionCoordinator.AXFrameSnapshot, scope: AXBodyScope,
                     images: [AXImageOCRProcessor.Job]) {
        let bounds = CGRect(origin: .zero, size: scope.pixels)
        var regions: [Key: [CGRect]] = [:]
        for paragraph in frame.renderSnapshot.paragraphUnits {
            let clips = paragraph.displayRegions.map { AXBodyRetention.pixel($0.cgRect, scope: scope).intersection(bounds) }
            // The approved display regions and corrected lines use global AX
            // coordinates. No new AX queries, including for math, are needed.
            let lines = paragraph.inlineContent?.flatMap { $0.lineRanges ?? [] } ?? paragraph.lineRanges
            let areas = lines.flatMap { line -> [CGRect] in
                let box = AXBodyRetention.pixel(line.box.cgRect, scope: scope)
                return clips.map { box.intersection($0) }.filter(FramePixels.canSample)
            }
            if !areas.isEmpty { regions[.paragraph(paragraph.node)] = areas }
        }
        for job in images {
            let crop = job.crop
            regions[.image(job.index)] = [CGRect(x: crop.minX, y: bounds.height - crop.maxY,
                                                  width: crop.width, height: crop.height)]
        }
        let capture = AXPreviewCapture(image: frame.image, id: frame.frameID, receivedAt: frame.receivedAt)
        self.init(reference: .init(task: task, frame: capture, regions: regions))
    }

    @discardableResult
    func discard(_ keys: Set<Key>) -> Int {
        let removed = keys.subtracting(finished).subtracting(discarded)
        discarded.formUnion(removed)
        for key in removed { cancellations[key]?() }
        return removed.count
    }

    /// The parent still owns the lifetime of the operation. A selective
    /// withdrawal produces no result and never becomes a translation failure.
    static func run<T: Sendable>(_ work: AXPreviewWork?, key: Key,
                                 operation: @escaping @MainActor @Sendable () async throws -> T) async throws -> T? {
        try Task.checkCancellation()
        guard let work, work.reference.regions[key] != nil else { return try await operation() }
        guard !work.discarded.contains(key) else { return nil }
        // Some providers finish a system request even after cancellation. Close
        // this waiter immediately so the admitted successor needn't wait for it.
        let (results, continuation) = AsyncThrowingStream<T, Error>.makeStream()
        let child = Task {
            do {
                continuation.yield(try await operation())
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        work.cancellations[key] = {
            continuation.finish()
            child.cancel()
        }
        defer {
            child.cancel()
            work.cancellations[key] = nil
            work.finished.insert(key)
        }
        for try await value in results {
            try Task.checkCancellation()
            return work.discarded.contains(key) ? nil : value
        }
        try Task.checkCancellation()
        return nil
    }
}
