import CoreGraphics
import Foundation

/// The presentation clock is independent of the AX/translation clock. Its
/// queue holds at most one capture under comparison and one newer input.
@MainActor final class AXProgressivePresenter {
    struct Scope: Equatable {
        let stream: UUID?
        let selection: CGRect
        let scale: Double
        let size: CGSize
        let window: CGWindowID?
    }

    let scope: Scope
    var opacity: CGFloat
    var allowScroll: Bool
    private let worker = AXPreviewWorker()
    private let display: (MirrorFrame, AXPreviewCapture) -> Void
    private let changed: (AXPreviewCapture, Bool) -> Void
    private var live: AXPreviewCapture
    private var displayed: CGImage?
    private var history: [AXPreviewSource] = []
    private var contributors = Set<UUID>()
    private var latest: AXPreviewSource?
    private var work: AXPreviewWork?
    private var checkedWorkFrame: UInt64?
    private var document: String?
    private var imageViewer = false
    private var documentTask: UInt64 = 0
    private var excluded: [CGRect] = []
    private var captureTask: Task<Void, Never>?
    private var pending = false
    private var publishing = false
    private var invalidated = false
    private var lastStart: ContinuousClock.Instant?
    private var expensive = false
    private var gridChanged = false
    private var lastCount = 0

    init(scope: Scope, capture: AXPreviewCapture, opacity: CGFloat, allowScroll: Bool,
         display: @escaping (MirrorFrame, AXPreviewCapture) -> Void,
         changed: @escaping (AXPreviewCapture, Bool) -> Void) {
        self.scope = scope
        live = capture
        self.opacity = opacity
        self.allowScroll = allowScroll
        self.display = display
        self.changed = changed
    }

    func invalidate() {
        invalidated = true
        captureTask?.cancel()
        history.removeAll()
        latest = nil
        displayed = nil
        work = nil
    }

    func begin(_ value: AXPreviewWork) {
        guard !invalidated, !value.reference.regions.isEmpty else { return }
        work = value
        checkedWorkFrame = value.reference.frame.id
        if live.id > value.reference.frame.id {
            pending = true
            startIfNeeded()
        }
    }

    func finish(task: UInt64) {
        if work?.reference.task == task { work = nil }
    }

    func updateDocument(_ url: String?, panels: [CGRect], task: UInt64, imageViewer: Bool) {
        guard !invalidated, task >= documentTask else { return }
        let changed = url.map { !$0.isEmpty && document != nil && document != $0 } ?? false
        if changed || imageViewer != self.imageViewer {
            captureTask?.cancel()
            captureTask = nil
            latest = nil
            history.removeAll()
            pending = false
            revealNewScene(live)
        }
        if let url, !url.isEmpty { document = url }
        self.imageViewer = imageViewer
        documentTask = task
        excluded = panels
    }

    func revealNewScene(_ capture: AXPreviewCapture) {
        guard !invalidated, capture.id >= live.id, lastCount > 0 else { return }
        let frame = AXPreviewBuilder(capture: capture, fresh: nil).make(opacity: opacity)
        show(frame, on: capture)
    }

    func receive(_ capture: AXPreviewCapture, gridChanged: Bool) {
        guard !invalidated, capture.id > live.id else { return }
        live = capture
        self.gridChanged = self.gridChanged || gridChanged
        guard latest != nil || work != nil else { return }
        pending = true
        startIfNeeded()
    }

    private func request(_ newest: AXPreviewSource, publishing: Bool) -> AXPreviewRequest {
        AXPreviewRequest(capture: live, latest: newest, history: history, displayed: displayed,
                         publishing: publishing, opacity: opacity, allowScroll: allowScroll,
                         excluded: excluded, documentTask: documentTask)
    }

    private func startIfNeeded() {
        guard !invalidated, !publishing, pending, captureTask == nil, latest != nil || work != nil else { return }
        captureTask = Task { [weak self] in
            guard let self else { return }
            while self.pending, !Task.isCancelled, !self.invalidated {
                if let start = self.lastStart {
                    // Keep a little headroom for capture jitter. A single slow
                    // comparison backs off without changing recognition settings.
                    let interval: Duration = self.expensive ? .milliseconds(160) : .milliseconds(80)
                    let due = start.advanced(by: interval)
                    if due > .now {
                        do { try await Task.sleep(until: due, clock: .continuous) }
                        catch { return }
                    }
                }
                guard !Task.isCancelled else { return }
                self.lastStart = .now
                self.pending = false
                let capture = self.live
                let observedChange = self.gridChanged
                self.gridChanged = false
                var lostContent = false, fewer = false
                if let source = self.latest {
                    let result = await self.worker.render(self.request(source, publishing: false))
                    guard !Task.isCancelled, !self.invalidated else { return }
                    guard capture.id == self.live.id else {
                        self.gridChanged = self.gridChanged || observedChange
                        continue
                    }
                    if case let .composite(frame, lost) = result {
                        lostContent = lost && self.lastCount > 0
                        fewer = frame.axPaintCount < self.lastCount
                        self.show(frame, on: capture)
                    }
                }
                var withdrawn = false
                if let work = self.work, capture.id > (self.checkedWorkFrame ?? 0) {
                    let removed = await self.worker.missing(work.reference, in: capture)
                    guard !Task.isCancelled, !self.invalidated else { return }
                    guard capture.id == self.live.id else { continue }
                    if work === self.work {
                        self.checkedWorkFrame = capture.id
                        withdrawn = work.discard(removed) > 0
                        lostContent = removed.count == work.reference.regions.count && self.lastCount == 0
                    }
                }
                if let start = self.lastStart { self.expensive = start.duration(to: .now) > .milliseconds(35) }
                if lostContent || withdrawn || (!observedChange && fewer) {
                    self.changed(capture, lostContent)
                }
            }
            if !Task.isCancelled { self.captureTask = nil }
        }
    }

    private func show(_ frame: MirrorFrame, on capture: AXPreviewCapture) {
        displayed = capture.image
        lastCount = frame.axPaintCount
        contributors = frame.axPreview?.contributors ?? Set([frame.axArtwork?.identity].compactMap { $0 })
        if frame.axPreview?.canonicalFrameID != nil && latest?.replacesAll == true { history.removeAll() }
        display(frame, capture)
    }

    /// Progress events for one job are cumulative. A late completion is useful
    /// only for the pixels that can still be verified in the newest capture.
    @discardableResult
    func submit(_ frame: MirrorFrame, task: UInt64, final: Bool, complete: Bool = true) async -> Bool {
        guard !invalidated, !Task.isCancelled, task >= documentTask, frame.frameID <= live.id else { return false }
        let incoming = AXPreviewSource(frame: frame, task: task, final: final, complete: complete)
        guard final || incoming.hasPaint else { return false }
        // A mismatched layout can leave only a sliver at a viewport edge.
        // Publishing it as a new source both flashes that sliver and triggers
        // another AX request when the first non-identical capture drops it.
        if lastCount > 0, excluded.isEmpty, !incoming.replacesAll, incoming.hasPaint,
           frame.axArtwork?.clipRects.contains(where: AXPreviewPixels.canSample) != true,
           !frame.imageOCRLayers.contains(where: \.hasTranslationPaint) { return false }
        if let latest {
            guard latest.task < task || (latest.task == task && !latest.final) else { return false }
            if latest.task != task {
                // A late job may have contributed nothing. Evicting the
                // actual on-screen source in its favour causes a source flash.
                // Keep at most two contributing originals, newest first.
                let visible = ([latest] + history).filter { source in
                    guard source.hasPaint, let id = source.frame.axArtwork?.identity else { return false }
                    return contributors.contains(id)
                }
                history = Array(visible.prefix(2))
            }
        }
        latest = incoming
        captureTask?.cancel()
        captureTask = nil
        pending = work != nil && (checkedWorkFrame ?? 0) < live.id
        gridChanged = false
        publishing = true
        defer {
            publishing = false
            startIfNeeded()
        }
        let input = request(incoming, publishing: true)
        let result: AXPreviewResult
        if live.id == frame.frameID && live.image === frame.image && (incoming.replacesAll || history.isEmpty) { result = .current }
        else { result = await worker.render(input) }
        guard !invalidated, !Task.isCancelled, task >= documentTask else { return false }
        guard live.id == input.capture.id else {
            // A completion may arrive just as a duplicate capture supersedes
            // its input. Re-evaluate even if the last drawn capture was equal.
            displayed = nil
            pending = true
            return false
        }
        switch result {
        case .current:
            if incoming.replacesAll { history.removeAll() }
            show(frame, on: live)
        case let .composite(preview, _):
            show(preview, on: live)
        case .unchanged:
            return false
        }
        return true
    }
}
