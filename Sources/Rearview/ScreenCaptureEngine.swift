@preconcurrency import ScreenCaptureKit
import AppKit
import CoreImage
import os

func pixelAlignedCaptureRect(
    selection: CGRect, screenFrame: CGRect, backingScale: CGFloat
) -> CGRect {
    let scale = max(1, backingScale)
    let raw = CGRect(
        x: selection.minX - screenFrame.minX,
        y: screenFrame.maxY - selection.maxY,
        width: selection.width,
        height: selection.height
    )
    let minX = (raw.minX * scale).rounded() / scale
    let minY = (raw.minY * scale).rounded() / scale
    let maxX = (raw.maxX * scale).rounded() / scale
    let maxY = (raw.maxY * scale).rounded() / scale
    return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
}

final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let operations = CaptureOperationQueue()
    var onPerformanceFrame: (@Sendable (UInt64,UInt64,UInt64) -> Void)?
    var onDiagnosticEvent: (@Sendable (String) -> Void)?
    private let recovery = CaptureStreamRecovery()
    private var screenObserver: NSObjectProtocol?
    private let logger = Logger(subsystem: "io.github.bloodybear.rearview", category: "capture")
    private var stream: SCStream?
    private var activeFilter: SCContentFilter?
    private var configuration: SCStreamConfiguration?
    private let queue = DispatchQueue(label: "Rearview.capture", qos: .userInteractive)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    var onFailure: (@Sendable (Error) -> Void)?
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // Respect an explicit system-menu stop and permission refusal.
        if !Self.permitsRecovery(after: error) {
            Task { try? await operations.run { [self] in
                guard self.stream === stream else { return }
                recovery.cancel()
                onFailure?(error)
            } }
        } else {
            requestRecovery(expectedStream: stream)
        }
    }
    private var onFrame: (@Sendable (CGImage, UInt64, UInt64, Double) -> Void)?
    private let scaleLock = NSLock()
    private var requestedScale: Double = 1
    private var nextFrameID: UInt64 = 0
    private let frameStamp = CaptureFrameStamp()
    func frameGeneration(for frameID: UInt64) -> UUID? { frameStamp.token(for: frameID) }
    private func invalidateFrameGeneration() { frameStamp.invalidate() }
    private var captureTarget: CaptureTarget = .allContent
    private var currentDisplayID: CGDirectDisplayID?
    private var currentPolicy = CapturePolicy()

    func start(displayID: CGDirectDisplayID, screenFrame: CGRect, backingScale: CGFloat,
        selection: CGRect, target: CaptureTarget = .allContent, policy: CapturePolicy,
        onFrame: @escaping @Sendable (CGImage, UInt64, UInt64, Double) -> Void) async throws {
        try await start(displayID: displayID, screenFrame: screenFrame,
            backingScale: backingScale, selection: selection, target: target,
            policy: policy, preparation: nil, onFrame: onFrame)
    }

    func start(displayID: CGDirectDisplayID, screenFrame: CGRect, backingScale: CGFloat,
        selection: CGRect, target: CaptureTarget, policy: CapturePolicy,
        preparation: CaptureStartPreparation?,
        onFrame: @escaping @Sendable (CGImage, UInt64, UInt64, Double) -> Void) async throws {
        recovery.begin()
        try await operations.run { [self] in
            try await startSerial(displayID: displayID, screenFrame: screenFrame,
                backingScale: backingScale, selection: selection, target: target,
                policy: policy, preparation: preparation, onFrame: onFrame)
        }
    }

    private func startSerial(
        displayID: CGDirectDisplayID,
        screenFrame: CGRect,
        backingScale: CGFloat,
        selection: CGRect,
        target: CaptureTarget = .allContent,
        policy: CapturePolicy,
        preparation: CaptureStartPreparation? = nil,
        onFrame: @escaping @Sendable (CGImage, UInt64, UInt64, Double) -> Void
    ) async throws {
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: nil
            ) { [weak self] _ in self?.requestRecovery() }
        }
        invalidateFrameGeneration()
        self.onFrame = onFrame
        currentPolicy = policy
        do {
            let content: SCShareableContent
            if let preparation { content = preparation.content }
            else { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw TranslatorError.noDisplay
            }
            let filter = try makeFilter(content: content, display: display, target: target)
            scaleLock.withLock { requestedScale = Double(backingScale) }
            let scale = backingScale
            let sourceRect = pixelAlignedCaptureRect(
                selection: selection, screenFrame: screenFrame, backingScale: scale
            )
            PerformanceProfiler.shared.increment("capture.display")
            let configuration = SCStreamConfiguration()
            configuration.sourceRect = sourceRect
            configuration.width = max(1, Int((sourceRect.width * scale).rounded()))
            configuration.height = max(1, Int((sourceRect.height * scale).rounded()))
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(policy.targetFPS))
            configuration.queueDepth = 2
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            configuration.showsCursor = false
            PerformanceProfiler.shared.setSelection(width: configuration.width, height: configuration.height)
            let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            self.stream = stream
            frameStamp.activate(stream)
            self.activeFilter = filter
            self.configuration = configuration
            captureTarget = target
            currentDisplayID = displayID
            try await stream.startCapture()
            record(policy, target: target)
        } catch {
            // start() is a transaction: a failure at any phase must not leave
            // a callback, stream, or configuration owned by this engine.
            recovery.cancel()
            await stopSerial()
            throw error
        }
    }

    func update(policy: CapturePolicy) async throws {
        try await operations.run { [self] in
            try await updateSerial(policy: policy)
        }
    }

    private func updateSerial(policy: CapturePolicy) async throws {
        currentPolicy = policy
        guard let stream, let configuration else {
            record(policy, target: captureTarget)
            return
        }
        let previousInterval = configuration.minimumFrameInterval
        let interval = CMTime(value: 1, timescale: CMTimeScale(policy.targetFPS))
        if previousInterval == interval {
            record(policy, target: captureTarget)
            return
        }
        configuration.minimumFrameInterval = interval
        do {
            invalidateFrameGeneration()
            try await stream.updateConfiguration(configuration)
        } catch {
            configuration.minimumFrameInterval = previousInterval
            throw error
        }
        record(policy, target: captureTarget)
    }

    func updateRegion(selection: CGRect, screenFrame: CGRect, backingScale: CGFloat, displayID: CGDirectDisplayID? = nil) async throws {
        try await operations.run { [self] in
            try await updateRegionSerial(selection: selection, screenFrame: screenFrame, backingScale: backingScale, displayID: displayID)
        }
    }

    private func updateRegionSerial(
        selection: CGRect, screenFrame: CGRect, backingScale: CGFloat,
        displayID: CGDirectDisplayID? = nil
    ) async throws {
        guard let stream, let configuration else { return }
        if let displayID, displayID != currentDisplayID {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw TranslatorError.noDisplay
            }
            let filter = try makeFilter(content: content, display: display, target: captureTarget)
            invalidateFrameGeneration()
            try await stream.updateContentFilter(filter)
            activeFilter = filter
            currentDisplayID = displayID
        }
        let sourceRect = pixelAlignedCaptureRect(
            selection: selection, screenFrame: screenFrame, backingScale: backingScale
        )
        scaleLock.withLock { requestedScale = Double(backingScale) }
        configuration.sourceRect = sourceRect
        configuration.width = max(1, Int((sourceRect.width * backingScale).rounded()))
        configuration.height = max(1, Int((sourceRect.height * backingScale).rounded()))
        invalidateFrameGeneration()
        try await stream.updateConfiguration(configuration)
        PerformanceProfiler.shared.setSelection(width: configuration.width, height: configuration.height)
    }

    func updateTarget(displayID: CGDirectDisplayID, target: CaptureTarget) async throws {
        try await operations.run { [self] in
            try await updateTargetSerial(displayID: displayID, target: target)
        }
    }

    private func updateTargetSerial(displayID: CGDirectDisplayID, target: CaptureTarget) async throws {
        guard let stream else {
            captureTarget = target
            return
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw TranslatorError.noDisplay
        }
        let filter = try makeFilter(content: content, display: display, target: target)
        invalidateFrameGeneration()
        try await stream.updateContentFilter(filter)
        activeFilter = filter
        captureTarget = target
        record(currentPolicy, target: target)
    }

    func captureStill() async throws -> (CGImage, UInt64, UInt64, Double)? {
        try await operations.run { [self] in
            guard let activeFilter, let configuration else { return nil }
            let captureScale = scaleLock.withLock { requestedScale }
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: activeFilter, configuration: configuration)
            return await withCheckedContinuation { continuation in
                queue.async {
                    self.nextFrameID &+= 1
                    continuation.resume(returning: (image, self.nextFrameID, DispatchTime.now().uptimeNanoseconds, captureScale))
                }
            }
        }
    }

    func stop() async {
        // Cancel before queuing cleanup: a delayed restart must never resurrect a session.
        recovery.cancel()
        try? await operations.run(cancellable: false) { [self] in await stopSerial() }
    }

    private func stopSerial() async {
        frameStamp.deactivate()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        if let stream {
            try? await stream.stopCapture()
            try? stream.removeStreamOutput(self, type: .screen)
        }
        self.stream = nil
        configuration = nil
        activeFilter = nil
        onFrame = nil
        onFailure = nil
        captureTarget = .allContent
        currentDisplayID = nil
    }

    var isCleanForSelfTest: Bool {
        stream == nil
            && configuration == nil
            && onFrame == nil
            && captureTarget == .allContent
            && currentDisplayID == nil
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard outputType == .screen, let sampleGeneration = frameStamp.begin(stream) else { return }
        // Stop notifications can have no image buffer. Inspect status before pixel guards.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]],
           let rawStatus = attachments.first?[.status] as? Int,
           SCFrameStatus(rawValue: rawStatus) == .stopped {
            if !recovery.isRecovering { requestRecovery(expectedStream: stream) }
            return
        }
        guard sampleBuffer.isValid,
              let pixelBuffer = sampleBuffer.imageBuffer else { return }
        PerformanceProfiler.shared.increment("frame.received")
        nextFrameID &+= 1
        let frameID = nextFrameID
        let receivedAt = DispatchTime.now().uptimeNanoseconds
        let frameAttachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        let conversion = PerformanceProfiler.shared.begin(.captureConversion, frameID: frameID)
        guard let cgImage = CaptureImageRenderer.makeImage(from: pixelBuffer, context: ciContext) else {
            PerformanceProfiler.shared.end(conversion)
            return
        }
        PerformanceProfiler.shared.end(conversion)
        let frameScale = (frameAttachments?.first?[.scaleFactor] as? NSNumber)?.doubleValue
        let scale = frameScale.flatMap { $0.isFinite && $0 >= 1 ? $0 : nil } ?? scaleLock.withLock { requestedScale }
        guard frameStamp.publish(stream, generation: sampleGeneration, frameID: frameID) else { return }
        onPerformanceFrame?(frameID,receivedAt,DispatchTime.now().uptimeNanoseconds)
        onFrame?(cgImage, frameID, receivedAt, scale)
    }

    private func requestRecovery(expectedStream: SCStream? = nil) {
        let expectedID = expectedStream.map(ObjectIdentifier.init)
        Task { try? await operations.run { [self] in
            // Ignore a callback from a previous session before it can cancel a newer retry.
            guard self.stream != nil,
                  expectedID == nil || self.stream.map(ObjectIdentifier.init) == expectedID else { return }
            let failureHandler = onFailure
            self.onDiagnosticEvent?("recovery.requested")
            recovery.request(restart: { [weak self] in
                guard let self else { return }
                try await self.operations.run { [self] in
                    guard let stream = self.stream,
                          expectedID == nil || ObjectIdentifier(stream) == expectedID else { return }
                    try Task.checkCancellation()
                    // Keep the latest filter/configuration and the frame sequence. The OS
                    // may already have stopped this stream after a display disconnect.
                    try? await stream.stopCapture()
                    try Task.checkCancellation()
                    try await stream.startCapture()
                    try Task.checkCancellation()
                    self.onDiagnosticEvent?("recovery.succeeded")
                    self.logger.info("Capture stream recovered after interruption")
                }
            }, shouldRetry: Self.permitsRecovery(after:), failed: { [weak self] error in
                self?.onDiagnosticEvent?("recovery.failed")
                self?.logger.error("Capture stream recovery failed: \(error.localizedDescription, privacy: .public)")
                failureHandler?(error)
            })
        } }
    }

    static func permitsRecovery(after error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == SCStreamErrorDomain else { return true }
        return ![
            SCStreamError.Code.userDeclined.rawValue,
            SCStreamError.Code.userStopped.rawValue,
            SCStreamError.Code.missingEntitlements.rawValue
        ].contains(error.code)
    }

    private func record(_ policy: CapturePolicy, target: CaptureTarget) {
        let profiler = PerformanceProfiler.shared
        profiler.setCounter("capture.targetFPS", value: policy.targetFPS)
        profiler.setCounter(
            "ocr.realtimeIntervalMilliseconds",
            value: policy.realtimeOCRIntervalMilliseconds
        )
        profiler.setCounter("ax.refreshIntervalMilliseconds", value: policy.axRefreshIntervalMilliseconds)
        profiler.setCounter("ax.settleMilliseconds", value: policy.axSettleMilliseconds)
        profiler.setCounter("capture.mode.mirror", value: 1)
        profiler.setCounter("capture.filter.application", value: target.isApplication ? 1 : 0)
    }

    private func makeFilter(
        content: SCShareableContent, display: SCDisplay, target: CaptureTarget
    ) throws -> SCContentFilter {
        switch target {
        case .allContent:
            let currentApp = content.applications.filter { $0.processID == getpid() }
            return SCContentFilter(
                display: display, excludingApplications: currentApp, exceptingWindows: []
            )
        case .application(let targetApplication):
            guard let application = content.applications.first(where: {
                $0.processID == targetApplication.processID
            }) else {
                throw TranslatorError.captureApplicationUnavailable(targetApplication.name)
            }
            return SCContentFilter(
                display: display, including: [application], exceptingWindows: []
            )
        }
    }
}

private extension CaptureTarget {
    var isApplication: Bool {
        if case .application = self { return true }
        return false
    }
}
