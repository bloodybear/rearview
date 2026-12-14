@preconcurrency import ScreenCaptureKit
import ApplicationServices
import Security

import NotionAXCore
import AppKit
import os

protocol SessionCaptureProvider: AnyObject, Sendable {
    func start(
        displayID: CGDirectDisplayID, screenFrame: CGRect, backingScale: CGFloat,
        selection: CGRect, target: CaptureTarget, policy: CapturePolicy,
        onFrame: @escaping @Sendable (CGImage, UInt64, UInt64, Double) -> Void
    ) async throws
    func start(
        displayID: CGDirectDisplayID, screenFrame: CGRect, backingScale: CGFloat,
        selection: CGRect, target: CaptureTarget, policy: CapturePolicy,
        preparation: CaptureStartPreparation?,
        onFrame: @escaping @Sendable (CGImage, UInt64, UInt64, Double) -> Void
    ) async throws
    func update(policy: CapturePolicy) async throws
    func updateRegion(
        selection: CGRect, screenFrame: CGRect, backingScale: CGFloat,
        displayID: CGDirectDisplayID?
    ) async throws
    func updateTarget(displayID: CGDirectDisplayID, target: CaptureTarget) async throws
    func stop() async
    func captureStill() async throws -> (CGImage, UInt64, UInt64, Double)?
    func frameGeneration(for frameID: UInt64) -> UUID?
}

// Immutable ScreenCaptureKit discovery snapshot, owned by a single startup request.
struct CaptureStartPreparation: @unchecked Sendable {
    let content: SCShareableContent
}

extension SessionCaptureProvider {
    func start(
        displayID: CGDirectDisplayID, screenFrame: CGRect, backingScale: CGFloat,
        selection: CGRect, target: CaptureTarget, policy: CapturePolicy,
        preparation: CaptureStartPreparation?,
        onFrame: @escaping @Sendable (CGImage, UInt64, UInt64, Double) -> Void
    ) async throws {
        try await start(displayID: displayID, screenFrame: screenFrame,
            backingScale: backingScale, selection: selection, target: target,
            policy: policy, onFrame: onFrame)
    }

    func frameGeneration(for frameID: UInt64) -> UUID? { nil }
    func captureStill() async throws -> (CGImage, UInt64, UInt64, Double)? { nil }
}

@MainActor
protocol SessionTargetResolver: AnyObject {
    func applications(for selection: CGRect, on screen: NSScreen) async throws -> [CaptureApplication]
    func resolveTarget(for selection: CGRect, on screen: NSScreen) async throws -> CaptureTargetResolution
    func prepareCapture(for selection: CGRect, on screen: NSScreen) async throws
        -> (CaptureTargetResolution, CaptureStartPreparation?)
}

extension SessionTargetResolver {
    func prepareCapture(for selection: CGRect, on screen: NSScreen) async throws
        -> (CaptureTargetResolution, CaptureStartPreparation?) {
        (try await resolveTarget(for: selection, on: screen), nil)
    }
}

protocol SessionOCRProvider: AnyObject, Sendable {
    func recognize(image: CGImage, mode: OCRMode, regionOfInterest: CGRect?,
        includeRejectedAlternatives: Bool, settings: OCRSettings?, direction: TranslationDirection,
        includesEnglish: Bool, context: OCRRequestContext) async throws -> OCRService.RecognitionBatch
    func recognize(image: CGImage, mode: OCRMode, regionOfInterest: CGRect?,
        includeRejectedAlternatives: Bool, settings: OCRSettings?, direction: TranslationDirection,
        includesEnglish: Bool) async throws -> OCRService.RecognitionBatch
    func recognize(
        image: CGImage, mode: OCRMode, regionOfInterest: CGRect?,
        includeRejectedAlternatives: Bool, settings: OCRSettings?,
        direction: TranslationDirection
    ) async throws -> OCRService.RecognitionBatch
}

extension SessionOCRProvider {
    func recognize(image: CGImage, mode: OCRMode, regionOfInterest: CGRect?,
        includeRejectedAlternatives: Bool, settings: OCRSettings?, direction: TranslationDirection,
        includesEnglish: Bool, context: OCRRequestContext) async throws -> OCRService.RecognitionBatch {
        try await recognize(image: image, mode: mode, regionOfInterest: regionOfInterest,
            includeRejectedAlternatives: includeRejectedAlternatives, settings: settings,
            direction: direction, includesEnglish: includesEnglish)
    }

    func recognize(image: CGImage, mode: OCRMode, regionOfInterest: CGRect?,
        includeRejectedAlternatives: Bool, settings: OCRSettings?, direction: TranslationDirection,
        includesEnglish: Bool) async throws -> OCRService.RecognitionBatch {
        try await recognize(image: image, mode: mode, regionOfInterest: regionOfInterest,
            includeRejectedAlternatives: includeRejectedAlternatives, settings: settings, direction: direction)
    }
}

@MainActor
protocol SessionTranslationProvider: AnyObject, Sendable {
    func setDirection(_ direction: TranslationDirection)
    func setProtectsNonSourceText(_ enabled: Bool)
    func setIncludesEnglish(_ enabled: Bool)
    func translate(_ source: String) async throws -> String
    func translate(_ source: String, options: TranslationRequestOptions) async throws -> String
}

@MainActor
protocol SessionOutputSink: AnyObject {
    func display(_ frame: MirrorFrame)
    func showProcessingStatus(_ status: MirrorProcessingStatus, frameID: UInt64)
    func cancelProcessingStatus()
}

extension ScreenCaptureEngine: SessionCaptureProvider {}
extension CaptureApplicationPicker: SessionTargetResolver {}
extension OCRService: SessionOCRProvider {}
extension TranslationBroker: SessionTranslationProvider {}
extension SessionTranslationProvider {
    func setIncludesEnglish(_ enabled: Bool) {}
}

enum RefinementOCRDecision: Equatable {
    case skipHighConfidence
    case fullFrameFallback
    case lowConfidenceROI
}

struct LatestValueLatch<Value> {
    private(set) var value: Value?

    mutating func store(_ newValue: Value) { value = newValue }

    mutating func take(when ready: Bool) -> Value? {
        guard ready, let value else { return nil }
        self.value = nil
        return value
    }

    mutating func clear() { value = nil }
}

func decideRefinementOCR(observationCount: Int, japaneseLines: [RecognizedLine], policy: RefinementOCRPolicy) -> RefinementOCRDecision {
    if policy.alwaysRun { return .lowConfidenceROI }
    if observationCount == 0 { return .fullFrameFallback }
    if japaneseLines.isEmpty { return .fullFrameFallback }
    return japaneseLines.contains(where: { $0.confidence < policy.confidenceThreshold })
        ? .lowConfidenceROI : .skipHighConfidence
}

@MainActor
final class SessionCoordinator {
    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { $0.uint32Value }
    }

    private struct FrameEnvelope {
        let image: CGImage
        let id: UInt64
        let receivedAt: UInt64
        let captureScale: Double
        var hasChangeReference = false
        var damage: CaptureDamage? = nil
        var samples: ChangeSamples? = nil
        var comparison: FrameComparisonImage? = nil
        var changedRegions: [CGRect]? = nil
        var scrollPlan: OCRScrollPlan? = nil
        var scrollPixels: FrameComparisonImage? = nil
        var previewCapture: AXPreviewCapture {
            AXPreviewCapture(image: image, id: id, receivedAt: receivedAt)
        }
    }

    private struct TranslationResult: Sendable {
        let line: RecognizedLine
        let translated: String
    }

    private struct WindowTrackingAnchor {
        let processID: pid_t
        let windowID: CGWindowID
        let insets: WindowTrackingInsets?
        let geometry: TrackedAXWindow
        var lastKnownWindowFrame: CGRect
    }

    private let trackingProbe: WindowTrackingProbe
    private var trackingObservation = WindowTrackingObservation()
    private var trackingLastPollUptime: TimeInterval?
    private var trackingBadgeReason: String?
    private var captureTransitionReason = "none"

    private func setTrackingBadge(reason: String?) {
        mirror?.setWindowTrackingWaiting(reason != nil)
        guard trackingBadgeReason != reason else { return }
        trackingBadgeReason = reason
        diagnostics.event("tracking.badge", trackingState)
    }

    private func observeTracking(_ observation: WindowTrackingObservation) {
        guard trackingObservation != observation else { return }
        trackingObservation = observation
        diagnostics.event("tracking.observed", trackingState)
    }

    private var trackingState: [String: String] {
        [
            "trackingProcess": trackingObservation.process.rawValue,
            "trackingPIDCheck": trackingObservation.pid.rawValue,
            "trackingWindow": trackingObservation.window.rawValue,
            "trackingBadgeReason": trackingBadgeReason ?? "hidden",
            "trackingLastPollUptime": trackingLastPollUptime.map { String($0) } ?? "none",
            "trackingGeometry": trackingObservation.geometry.rawValue,
            "trackingTaskActive": String(windowTrackingTask?.isCancelled == false),
            "targetProcessID": String(captureTarget.application?.processID ?? 0),
            "targetWindowID": String(captureTarget.application?.anchorWindowID ?? 0),
            "waitingForTargetWindow": String(waitingForTargetWindow),
            "outsideActiveSpace": String(outsideActiveSpace),
            "overlayOriginalView": String(overlayOriginalView),
            "accessibilityPermissionAvailable": String(accessibilityPermissionAvailable),
            "selectionSuspended": String(selectionSuspension != nil),
            "captureSuspended": String(captureSuspended),
            "captureEpoch": String(captureEpoch),
            "captureTransitionReason": captureTransitionReason,
            "captureTransitionActive": String(captureTransition != nil),
            "acceptingFrames": String(acceptingFrames),
            "generation": String(generation),
            "revision": String(contentRevision)
        ]
    }

    let diagnostics = DiagnosticRecorder()
    private let broker: any SessionTranslationProvider
    private let capture: any SessionCaptureProvider
    private let targetResolver: any SessionTargetResolver
    private let ax: any SessionAXProvider
    private let yomiAlignment = AXYomiAlignment()
    private(set) var textExtractionMode: TextExtractionMode = .ocr
    struct AXFrameSnapshot: @unchecked Sendable {
        let snapshot: AXExtractionSnapshot
        var renderingSnapshot: AXExtractionSnapshot? = nil
        var coordinateCorrectionDiagnostics: [String:String] = [:]
        var renderSnapshot: AXExtractionSnapshot { renderingSnapshot ?? snapshot }
        let image: CGImage
        let frameID: UInt64
        let receivedAt: UInt64
    }
    struct AXTranslatedFrame: Sendable {
        let frame: AXFrameSnapshot
        let entries: [AXParagraphTranslation]
        var retainedBody: AXBodyReuse? = nil
        var bodyReuseDiagnostic: AXBodyReuseDiagnostic? = nil
        var imageOCR = AXImageOCRResult()
    }
    private let imageOCRProcessor = AXImageOCRProcessor()
    private let bodyRetention = AXBodyRetention()
    private enum AXWorkResult: Sendable {
        case paragraph(Int, AXParagraphTranslation)
        case images(AXImageOCRProcessor.Completion)
        case flush
    }
    private(set) var latestAXRenderedFrame: MirrorFrame?
    private(set) var latestAXTranslation: AXTranslatedFrame?
    #if !LST_EXCLUDE_DEBUG_FEATURES
    #endif
    var onAXTranslation: ((AXTranslatedFrame) -> Void)?
    var onAXPresentation: ((AXTranslatedFrame) -> Void)?
    var onAXTranslationProgress: ((AXTranslatedFrame) -> Void)?
    private let translatesAXParagraphs: Bool
    private(set) var latestAXFrame: AXFrameSnapshot?
    var latestAXSnapshot: AXExtractionSnapshot? { latestAXFrame?.snapshot }
    var onAXExtraction: ((AXExtractionSnapshot, CGImage, UInt64) -> Void)?
    private var failureDeduplicator = SessionFailureDeduplicator()
    var onFailure: ((SessionFailure) -> Void)?
    private func reportFailure(
        _ error: Error?, stage: SessionFailure.Stage, userInitiated: Bool = false, frameID: UInt64? = nil
    ) {
        diagnostics.error(error,stage:stage.rawValue,id:diagnostics.current)
        updateWorkspaceVisibility()
        guard selectionSuspension == nil, !outsideActiveSpace, !waitingForTargetWindow else { return }
        let failure = SessionFailure.make(error, stage: stage)
        let shouldPresent = failureDeduplicator.shouldPresent(failure, userInitiated: userInitiated)
        if shouldPresent { onFailure?(failure) }
        if shouldPresent || frameID != nil {
            showProcessingStatus(
                .failure(failure), frameID: frameID ?? latestCapturedFrame?.id ?? 0,
                origin: userInitiated ? .userAction : .automatic
            )
        }
    }
    var onAXExtractionError: ((Error) -> Void)?
    private let ocr: any SessionOCRProvider
    private let changes = ChangeDetector()
    private var continuity: TranslationContinuity? {
        willSet { if newValue !== continuity { continuity?.invalidate() } }
    }
    private var detectorScope: AXProgressivePresenter.Scope?
    private var detectorReferenceID: UInt64?
    private var admittedFrame: FrameEnvelope?
    private var recognitionReference: RecognitionReference?
    private var caretExpiry: Task<Void, Never>?
    private var caretDeadline: UInt64?
    private let outputSink: (any SessionOutputSink)?
    private let createsOutputWindow: Bool
    private var mirror: TranslationMirrorWindow?
    private(set) var reusableMirror: TranslationMirrorWindow?
    struct StartupTiming: Codable {
        let request: Int
        let requestedAt: UInt64
        var previousStoppedAt: UInt64?
        var windowPresentedAt: UInt64?
        var firstDrawAt: UInt64?
        var discoveryFinishedAt: UInt64?
        var captureStartedAt: UInt64?
        var firstFrameAt: UInt64?
        var firstResultAt: UInt64?
    }
    private(set) var startupTiming: StartupTiming?
    private var lifecycleTail: Task<Void, Never>?
    private var lifecycleRequest = 0
    private(set) var sessionState: SessionState = .idle
    enum SessionState { case idle, starting, running, stopping }

    private struct StartConfiguration {
        let screen: NSScreen
        let selection: CGRect
        let docking: MirrorDockingState?
        let displayMode: TranslationDisplayMode?
        let updateStyle: MirrorUpdateStyle
        let target: CaptureTarget
        let benchmarkDiagnostics: Bool
        let transcript: DebugCaptureTextTranscript?
    }
    private var startConfiguration: StartConfiguration?
    private var captureNeedsStop = false
    private struct RetiredSession {
        let captureTransition: Task<Void, Never>?
        let modeTransition: Task<Void, Never>?
    }
    struct SelectionTiming: Codable {
        let token: UUID
        let beganAt: UInt64
        var captureStoppedAt: UInt64?
        var finishedAt: UInt64?
        var cancelled: Bool?
        var resumedAt: UInt64?
    }
    private(set) var selectionTiming: SelectionTiming?
    var isSessionSuspendedForSelection: Bool { selectionSuspension != nil }

    func disposeOutputWindows() {
        selectionSuspension = nil
        startConfiguration = nil
        reusableMirror?.closeForSessionStop()
        reusableMirror = nil
        mirror = nil
        regionBorder?.close()
        regionBorder = nil
    }

    func prewarmOutputWindows() {
        guard createsOutputWindow, reusableMirror == nil, sessionState == .idle,
              let screen = NSScreen.main else { return }
        let rect = CGRect(x: screen.visibleFrame.midX - 160,
                          y: screen.visibleFrame.midY - 100, width: 320, height: 200)
        reusableMirror = TranslationMirrorWindow(
            selection: rect, screen: screen, backgroundOpacity: MirrorBackgroundOpacity.load(),
            displayMode: displayMode, overlaySettings: overlaySettings, initiallyVisible: false)
        regionBorder = RegionBorderController(selection: rect, screen: screen,
            opacity: overlaySettings.regionBorderOpacity, initiallyActive: false)
    }
    private var regionBorder: RegionBorderController?
    private var mirrorUpdateStyle = AppDefaults.mirrorUpdateStyle
    private var translationDirection = TranslationDirection.load()
    private var protectsNonSourceText = TranslationTextProtection.load()
    private var displayMode = TranslationDisplayMode.load()
    private var mirrorDockingState = MirrorDockingState.load()
    private var overlaySettings = OverlayPresentationSettings.load()
    private var selectedScreen: NSScreen?
    private var selection: CGRect = .zero
    private var captureTarget: CaptureTarget = .allContent
    private var availableApplications: [CaptureApplication] = []
    private var refreshMode = RefreshMode.load()
    private var paused = false
    private(set) var overlayOriginalView = false
    private var workspaceObserver: NSObjectProtocol?
    private var workspaceVisibilityTask: Task<Void, Never>?
    private var outsideActiveSpace = false
    private var waitingForTargetWindow = false
    private var returningWindowFrame: CGRect?
    private var accessibilityPermissionAvailable = true
    func setAccessibilityPermissionAvailable(_ available: Bool) {
        guard accessibilityPermissionAvailable != available else { return }
        accessibilityPermissionAvailable = available
        guard isSessionActive else { return }
        regionBorder?.setInteractionsEnabled(available && selectionSuspension == nil)
        mirror?.setSessionReady(available && selectionSuspension == nil)
        if !available {
            finishSelectionInteraction()
            windowTrackingTask?.cancel()
            windowTrackingTask = nil
        } else { startWindowTrackingIfNeeded() }
        reconcileCaptureSuspension(reason: "accessibility", waitForStartup: !available, revalidateTarget: available)
    }
    private var shouldSuspendCapture: Bool {
        !accessibilityPermissionAvailable || selectionSuspension != nil || overlayOriginalView || outsideActiveSpace || waitingForTargetWindow
    }
    private var selectionSuspension: UUID?

    @discardableResult
    func suspendForSelection() -> UUID? {
        guard isSessionActive, selectionSuspension == nil else { return nil }
        let token = UUID()
        selectionSuspension = token
        finishSelectionInteraction()
        selectionTiming = SelectionTiming(token: token, beganAt: DispatchTime.now().uptimeNanoseconds)
        generation += 1
        windowTrackingTask?.cancel()
        windowTrackingTask = nil
        selectionUpdateTask?.cancel()
        selectionUpdateTask = nil
        processingFrames = false
        mirror?.setSessionReady(false)
        regionBorder?.setInteractionsEnabled(false)
        diagnostics.event("selection.suspend", ["token": token.uuidString])
        // A startup already awaiting ScreenCaptureKit must finish before its
        // stream can be stopped. Its generation check prevents it publishing.
        reconcileCaptureSuspension(reason: "selection", waitForStartup: true)
        return token
    }

    func selectionDidFinish(token: UUID?, cancelled: Bool) {
        guard let token, selectionSuspension == token, selectionTiming?.finishedAt == nil else { return }
        selectionTiming?.finishedAt = DispatchTime.now().uptimeNanoseconds
        selectionTiming?.cancelled = cancelled
        diagnostics.event(cancelled ? "selection.cancel" : "selection.complete", ["token": token.uuidString])
    }

    func resumeAfterSelection(token: UUID?, onFailure: ((Error) -> Void)? = nil) {
        guard let token, selectionSuspension == token else { return }
        selectionDidFinish(token: token, cancelled: true)
        if sessionState == .starting, let configuration = startConfiguration {
            // A suspended startup has no completed output to restore. Reissue
            // the same request after its pending capture operation has retired.
            Task { @MainActor [weak self] in
                guard let self, self.selectionSuspension == token else { return }
                do {
                    try await self.start(screen: configuration.screen, selection: configuration.selection,
                        initialDockingState: configuration.docking, initialDisplayMode: configuration.displayMode,
                        mirrorUpdateStyle: configuration.updateStyle, captureTarget: configuration.target,
                        benchmarkDiagnostics: configuration.benchmarkDiagnostics,
                        debugCaptureTranscript: configuration.transcript, selectionToken: token)
                } catch {
                    if !(error is CancellationError) { onFailure?(error) }
                }
            }
            return
        }
        selectionSuspension = nil
        guard sessionState == .running else { return }
        mirror?.setSessionReady(accessibilityPermissionAvailable)
        regionBorder?.setInteractionsEnabled(accessibilityPermissionAvailable)
        startWindowTrackingIfNeeded()
        updateWorkspaceVisibility()
        reconcileCaptureSuspension(reason: "selection", revalidateTarget: true)
    }

    private var captureSuspended = false
    private var captureEpoch = 0
    private var captureStreamID: UUID?
    private var captureTransition: Task<Void, Never>?

    var canToggleOverlayOriginalView: Bool {
        isSessionActive && displayMode == .overlay && !stopping
    }
    private var acceptingFrames = false
    private var stopping = false
    private var mirrorFollowsSelectionSize = MirrorFollowsSelectionSize.load()
    private var targetApplicationTracking = TargetApplicationTracking.load()
    private var capturePolicy = CapturePolicy.load()
    private var refinementOCRPolicy: RefinementOCRPolicy {
        visionRefinementOCRPolicy.effective(for: .load())
    }
    private var visionRefinementOCRPolicy = RefinementOCRPolicy.load()
    private var ocrSettings: [OCRMode: OCRSettings] = [
        .realtime: OCRSettings.load(mode: .realtime),
        .refinement: OCRSettings.load(mode: .refinement)
    ]
    private var generation = 0
    private var lastReceivedCaptureFrameID: UInt64?
    private var comparisonStreamIdentity: UUID?
    private var axPartialBaseline: (requestID:UUID,key:String,image:FrameComparisonImage,scrollImage:FrameComparisonImage?,fullEpoch:UInt64)?
    private var axFullCollectionEpoch: UInt64 = 0
    private var axRefreshSchedule = OCRRefreshSchedule()
    private var axIntervalWaiting = false
    private var axPartialSetting = AXPartialPreference.enabled()
    private var axScrollSetting = AXScrollPreference.enabled()
    private func axIntervalSleep(_ remaining: Duration) -> Duration {
        guard axSettleEpoch != nil else { return remaining }
        let deadline = max(lastMotion.advanced(by: capturePolicy.axSettleInterval),
            (axRefreshSchedule.lastFull ?? lastRealtimeOCR).advanced(by: capturePolicy.refreshInterval(usesAX: true)))
        return min(remaining, max(.zero, ContinuousClock.now.duration(to: deadline)))
    }
    private var automaticRefreshInterval: Duration {
        if usesAXExtraction || usesPartialRefreshSchedule {
            return .zero // The selected full/partial path enforces its own deadline.
        }
        return capturePolicy.refreshInterval(usesAX: usesAXExtraction)
    }
    private var axPartialUpdatesEnabled: Bool {
#if !LST_EXCLUDE_DEBUG_FEATURES
        if CommandLine.arguments.contains("--ax-disable-partial-updates") { return false }
#endif
        return AXPartialPreference.enabled()
    }
    private var scrollReference: (key: String, image: FrameComparisonImage)?
    private var lastScrollPreference: Bool?
    private var partialSnapshot: OCRPartialSnapshot?
    private let comparisonWorker = FrameComparisonWorker()
    private var comparisonReference: (key: String, image: FrameComparisonImage)?
    private var comparisonTask: Task<Void, Never>?
    private var comparisonSequence: UInt64 = 0
    private var comparisonDisabledKey: String?
    private var lastPartialPreference: Bool?
    private var partialRefreshSchedule = OCRRefreshSchedule()
    private var ocrWakeTask: Task<Void, Never>?
    private var ocrWakeSequence: UInt64 = 0
    private var ocrWakeKind: OCRRefreshSchedule.Kind?
    private var usesPartialRefreshSchedule: Bool {
#if !LST_EXCLUDE_DEBUG_FEATURES
        if CommandLine.arguments.contains("--legacy-ocr-schedule") { return false }
#endif
        return !usesAXExtraction
    }
    var automaticOCRSettled: Bool {
        ocrTask == nil && comparisonTask == nil && ocrWakeTask == nil && pendingAutomaticFrame.value == nil
            && ocrProjection?.busy != true && hybridOCR?.busy != true
    }
    private var fullComparisonAfterFrame: UInt64?
    private var contentRevision = 0 {
        didSet {
            resetAXPreview()
            resetOCRPreview()
        }
    }
    private var hybridOCR: HybridOCRSession?
    private var hybridTarget: FrameEnvelope?
    private var ocrProjection: OCRFrameProjection?
    private var axPreview: AXProgressivePresenter?
    private var processingFrames = false
    private var latestFrame: FrameEnvelope?
    private var latestCapturedFrame: FrameEnvelope?
    private var pendingAutomaticFrame = LatestValueLatch<FrameEnvelope>()
    private var ocrTask: Task<Void, Never>?
    private var delayedRefinementTask: Task<Void, Never>?
    private var windowTrackingTask: Task<Void, Never>?
    private var selectionUpdateTask: Task<Void, Never>?
    private var windowTrackingAnchor: WindowTrackingAnchor?
    private var selectionInteractionActive = false
    private var ocrTaskRevision: Int?
    private var ocrTaskSequence: UInt64 = 0
    private var lastRealtimeOCR = ContinuousClock.now - .seconds(2)
    private var axSettleTask: Task<Void, Never>?
    private var axSettleEpoch: UInt64?
    private var deferredAtomicAX: MirrorFrame?
    private var axSettleMotionTime: UInt64 = 0
    private var axSettleFrameTime: UInt64 {
        axSettleMotionTime + UInt64(capturePolicy.axSettleMilliseconds) * 1_000_000
    }
    private var lastMotion = ContinuousClock.now
    private var lastRealtimeLines: [RecognizedLine] = []
    private var lastRealtimeObservationCount = 0
    private var stabilityEpoch: UInt64 = 0
    private var lastRefinementEpoch: UInt64?
    private var benchmarkDiagnostics = false
    private var debugCaptureTranscript: DebugCaptureTextTranscript?
    private var initialComparisonStarted = false
    private let logger = Logger(subsystem: "io.github.bloodybear.rearview", category: "pipeline")

    var onDisplayModeChange: ((TranslationDisplayMode) -> Void)?
    var onOverlayPresentationChange: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onTranslationDirectionChange: ((TranslationDirection) -> Void)?
    var onNonSourceTextProtectionChange: ((Bool) -> Void)?

    init(
        broker: any SessionTranslationProvider,
        capture: any SessionCaptureProvider = ScreenCaptureEngine(),
        targetResolver: any SessionTargetResolver = CaptureApplicationPicker(),
        ocr: any SessionOCRProvider = OCRService(),
        ax: any SessionAXProvider = NativeSessionAXProvider(),
        outputSink: (any SessionOutputSink)? = nil,
        createsOutputWindow: Bool = true,
        translatesAXParagraphs: Bool = true,
        initialTranslationDirection: TranslationDirection? = nil,
        initialIncludesEnglish: Bool? = nil,
        initialTextExtractionMode: TextExtractionMode = .ocr,
        persistsExtractionMode: Bool = false,
        trackingProbe: WindowTrackingProbe = .init()
    ) {
        self.trackingProbe = trackingProbe
        self.persistsExtractionMode = persistsExtractionMode
        self.textExtractionMode = initialTextExtractionMode
        self.broker = broker
        self.translatesAXParagraphs = translatesAXParagraphs
        if let initialTranslationDirection { self.translationDirection = initialTranslationDirection }
        if let initialIncludesEnglish { self.includesEnglish = initialIncludesEnglish }
        self.capture = capture
        self.targetResolver = targetResolver
        self.ocr = ocr
        self.ax = ax
        self.outputSink = outputSink
        self.createsOutputWindow = createsOutputWindow
        (broker as? TranslationBroker)?.diagnosticRecorder=diagnostics
        broker.setIncludesEnglish(includesEnglish)
    }

    var usesAXExtraction: Bool {
        TextExtractionPreference.effective(textExtractionMode, bundleIdentifier: captureTarget.application?.bundleIdentifier) == .ax
    }

    var onExtractionModeChange: ((TextExtractionMode) -> Void)?
    private var modeTransition: Task<Void, Never>?
    private var modeTransitionID = 0
    private var modeTransitionInProgress = false
    private var pendingModeRefresh = false
    private let persistsExtractionMode: Bool
    func setTextExtractionMode(_ mode: TextExtractionMode) async {
        cancelPrefetch()
        diagnostics.event("mode.change", ["requested":mode == .ax ? "ax":"ocr"])
        guard mode != textExtractionMode else { return }
        textExtractionMode = mode
        if persistsExtractionMode { TextExtractionPreference.save(mode) }
        mirror?.clearTextInteractions()
        mirror?.clearTranslationOutput()
        mirror?.setExtractionMode(mode)
        onExtractionModeChange?(mode)
        failureDeduplicator.reset()
        modeTransitionInProgress = true
        pendingModeRefresh = false
        let frame = latestCapturedFrame
        invalidateCapturedContent()
        if let frame { display(MirrorFrame(image: frame.image, translatedItems: [], frameID: frame.id)) }
        modeTransitionID += 1
        let transitionID = modeTransitionID, activeGeneration = generation, activeRevision = contentRevision
        let previous = modeTransition
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            await self.ax.endSession()
            guard self.modeTransitionID == transitionID else { return }
            self.modeTransitionInProgress = false
            guard self.generation == activeGeneration, self.contentRevision == activeRevision else { return }
            if self.latestCapturedFrame == nil { self.latestCapturedFrame = frame }
            if self.latestCapturedFrame != nil { self.translateImmediately() }
            else { self.pendingModeRefresh = self.isSessionActive && !self.captureSuspended }
        }
        modeTransition = task
        await task.value
        if modeTransitionID == transitionID { modeTransition = nil }
    }

    private var visibleFirstAXCollection: Bool {
        #if LST_EXCLUDE_DEBUG_FEATURES
        false
        #else
        CommandLine.arguments.contains("--ax-visible-first")
        #endif
    }

    private var pruneOffscreenAXBranches: Bool {
        #if LST_EXCLUDE_DEBUG_FEATURES
        true
        #else
        !CommandLine.arguments.contains("--ax-disable-branch-pruning")
        #endif
    }

    private var prefetchTask: Task<Void, Never>?
    private var prefetchToken: TranslationPrefetch?
    private var prefetchEnabled: Bool {
        #if LST_EXCLUDE_DEBUG_FEATURES
        translatesAXParagraphs
        #else
        translatesAXParagraphs && !CommandLine.arguments.contains("--ax-disable-prefetch")
        #endif
    }

    private func cancelPrefetch() {
        guard let token = prefetchToken else { return }
        token.cancelled = true
        prefetchTask?.cancel()
        prefetchToken = nil
        prefetchTask = nil
        cancelProcessingStatus()
    }

    private func startPrefetch(requestID: UUID, frameID: UInt64, total: Int) {
        guard prefetchEnabled, total > 0, !paused, pendingAutomaticFrame.value == nil else { return }
        let token = TranslationPrefetch()
        prefetchToken = token
        let ax = self.ax
        let translator = AXParagraphTranslator(broker: broker, direction: translationDirection, includesEnglish: includesEnglish)
        showProcessingStatus(.prefetching(completed: 0, total: total), frameID: frameID)
        prefetchTask = Task(priority: .utility) { [weak self] in
            defer {
                if let self, self.prefetchToken === token { self.cancelPrefetch() }
            }
            var completed = 0
            await TranslationPrefetch.$current.withValue(token) {
                do {
                    while !Task.isCancelled, !token.cancelled {
                        let start = DispatchTime.now().uptimeNanoseconds
                        guard let source = try await ax.nextPrefetchSource(requestID: requestID) else { break }
                        PerformanceProfiler.shared.recordElapsed(.axPrefetchRead, startedAt: start)
                        self?.diagnostics.event("ax.prefetch.read",["requestID":requestID.uuidString,"seconds":String(Double(DispatchTime.now().uptimeNanoseconds-start)/1e9)])
                        try Task.checkCancellation()
                        if source.isEmpty {
                            PerformanceProfiler.shared.increment("ax.prefetchSkipped")
                        } else {
                            let result = try await translator.translate(.init(plainSource: source), node: 0)
                            PerformanceProfiler.shared.increment("ax.prefetch." + result.status)
                        }
                        guard !Task.isCancelled, let self, self.prefetchToken === token else { break }
                        completed += 1
                        self.showProcessingStatus(.prefetching(completed: completed, total: total), frameID: frameID)
                    }
                } catch is CancellationError {
                    PerformanceProfiler.shared.increment("ax.prefetchCancelled")
                } catch {
                    PerformanceProfiler.shared.increment("ax.prefetchFailed")
                }
            }
        }
    }

    private func axRequest() throws -> AXExtractionRequest {
        guard let app = captureTarget.application,
              let windowID = windowTrackingAnchor?.windowID ?? app.anchorWindowID,
              let windowFrame = windowTrackingAnchor?.lastKnownWindowFrame ?? app.anchorWindowFrame,
              let screen = selectedScreen, let displayID = Self.displayID(for:screen) else {
            throw AXExtractionError.windowMappingFailed
        }
        return AXExtractionRequest(processID:app.processID,windowID:windowID,windowFrame:windowFrame,
            selectionRegion:screenCaptureRect(for:selection,screenFrame:screen.frame,displayBounds:CGDisplayBounds(displayID)),
            collectParentTextDiagnostics:CommandLine.arguments.contains("--ax-collect-parent-values"), visibleFirst: visibleFirstAXCollection,
            pruneOffscreenBranches: pruneOffscreenAXBranches, prefetch: prefetchEnabled)
    }

    private func axPresentation(_ value: AXTranslatedFrame, artwork: AXRenderArtwork) -> MirrorFrame {
        let size = CGSize(width:value.frame.image.width,height:value.frame.image.height)
        var frame = MirrorFrame(image:value.frame.image,
            translatedItems:artwork.items + ((value.retainedBody?.imageLayers ?? []) + value.imageOCR.layers).flatMap { $0.mappedItems(frameSize:size) },
            ocrDebugItems:value.imageOCR.layers.flatMap { layer in
                layer.debugItems.map { item in
                    OCRDebugItem(id:item.id,status:item.status,rawText:item.rawText,confidence:item.confidence,
                        recognitionLanguages:item.recognitionLanguages,translatedText:item.translatedText,
                        normalizedRect:AXImageOCRProcessor.normalized(item.normalizedRect,in:layer.pixelBox,frameSize:size))
                }
            },frameID:value.frame.frameID)
        frame.axArtwork = artwork
        frame.imageOCRLayers = (value.retainedBody?.imageLayers ?? []) + value.imageOCR.layers
        return frame
    }

    private var coordinateCorrectionRevision = 0

    func coordinateCorrectionChanged() {
        coordinateCorrectionRevision += 1
        resetAXPreview()
        yomiAlignment.clearRecognition()
        if usesAXExtraction { ocrTask?.cancel() }
    }

    private var usesAXPreview: Bool {
        mirrorUpdateStyle == .progressive && translatesAXParagraphs && usesAXExtraction
    }

    private func previewScope(for frame: FrameEnvelope) -> AXProgressivePresenter.Scope {
        .init(stream: comparisonStreamIdentity ?? captureStreamID, selection: selection, scale: frame.captureScale,
              size: CGSize(width: frame.image.width, height: frame.image.height),
              window: windowTrackingAnchor?.windowID ?? captureTarget.application?.anchorWindowID)
    }

    private var usesAutomaticHybrid: Bool {
        !usesAXExtraction && refreshMode == .automatic && !paused && OCRProviderChoice.load() == .hybrid
    }

    private var usesOCRPreview: Bool {
        !usesAXExtraction && mirrorUpdateStyle == .progressive
    }

    private var usesTranslationContinuity: Bool {
        guard refreshMode == .automatic, !paused else { return false }
        return usesAXPreview ? axPartialUpdatesEnabled : usesOCRPreview && OCRPartialPreference.enabled()
    }

    private var selectedOCRName: String {
        usesAXExtraction ? OCRProvider.load().rawValue : OCRProviderChoice.load().rawValue
    }

    private func resetOCRPreview() {
        if ocrProjection != nil { continuity = nil }
        hybridOCR?.invalidate()
        hybridOCR = nil
        hybridTarget = nil
        ocrProjection?.invalidate()
        ocrProjection = nil
    }

    private func displayOCRProjection(_ result: OCRPreviewResult) {
        if result.moved > 0 { continuity?.clear(result.frame.frameID, reason: "scroll") }
        if result.hasCompleteMatch || result.finishedCurrent {
            continuity?.finish(result.frame.frameID, failed: !result.hasCompleteMatch)
        } else if result.canonicalID == result.frame.frameID,
                  continuity?.repeatsVisibleOCR(result.frame) == true {
            diagnostics.event("ocr.preview.unchanged", ["frameID": String(result.frame.frameID)])
            return
        }
        diagnostics.event("ocr.preview.submitted", ["frameID": String(result.frame.frameID),
            "carried": String(result.carried), "moved": String(result.moved),
            "confirmedFrameID": result.canonicalID.map(String.init) ?? ""])
        display(result.frame, ocrPresentation: result)
    }

    private func projection(for frame: FrameEnvelope) -> OCRFrameProjection {
        let scope = previewScope(for: frame)
        if let current = ocrProjection, current.scope == scope { return current }
        resetOCRPreview()
        let show: ((OCRPreviewResult) -> Void)? = usesOCRPreview
            ? { [weak self] in self?.displayOCRProjection($0) } : nil
        let projection = OCRFrameProjection(scope: scope, provider: .load(), display: show)
        ocrProjection = projection
        return projection
    }

    private func admitHybrid(_ frame: FrameEnvelope, scene: Bool, local: Bool) {
        let projection = projection(for: frame)
        if hybridOCR == nil {
            let publish: ((OCRPreviewUpdate) -> Void)? = usesOCRPreview
                ? { [weak projection] in projection?.submit($0) } : nil
            hybridOCR = HybridOCRSession(ocr: ocr, broker: broker, direction: translationDirection,
                includesEnglish: includesEnglish, protection: protectsNonSourceText, scale: frame.captureScale,
                publish: publish, confirm: { [weak self] id in self?.confirmHybridFrame(id) },
                event: { [weak self] name, fields in self?.diagnostics.event("ocr.hybrid." + name, fields) })
        }
        cancelSupersededOCR()
        hybridTarget = frame
        projection.receive(frame.previewCapture) { [weak self] result in
            guard let self, self.hybridTarget?.id == frame.id, self.usesAutomaticHybrid else { return }
            var coverage = result
            coverage.localEdit = local
            if coverage.moved > 0 || scene { self.fullComparisonAfterFrame = frame.id }
            self.hybridOCR?.observe(coverage, scene: scene && coverage.moved == 0)
            if coverage.hasCompleteMatch && !self.usesOCRPreview {
                // A complete previously confirmed screen can be restored as
                // one batch. It does not replace the recognition baseline.
                if self.diagnostics.enabled, let source = coverage.canonicalID {
                    // Attach the draw to this capture even when the original
                    // job has been evicted. No recognition request was made.
                    let id = self.diagnostics.startFrame(image: frame.image, frameID: frame.id,
                        receivedAt: frame.receivedAt, generation: self.generation, revision: self.contentRevision,
                        task: self.ocrTaskSequence, mode: "ocr")
                    self.diagnostics.mark("ocr.restored", id: id, [
                        "frameID": String(frame.id), "referenceFrameID": String(source),
                        "style": self.mirrorUpdateStyle.rawValue
                    ])
                }
                var restored = coverage.frame
                restored.isTransientOCR = false
                self.display(restored)
            }
        }
    }

    private func cancelSupersededOCR() {
        ocrTask?.cancel()
        ocrTask = nil
        ocrTaskRevision = nil
        comparisonTask?.cancel()
        comparisonTask = nil
        comparisonSequence &+= 1
        cancelOCRWake()
        delayedRefinementTask?.cancel()
        delayedRefinementTask = nil
        pendingAutomaticFrame.clear()
        cancelProcessingStatus()
    }

    private func confirmHybridFrame(_ id: UInt64) {
        guard let frame = hybridTarget, frame.id == id, usesAutomaticHybrid,
              acceptingFrames, !captureSuspended, !modeTransitionInProgress,
              selectionSuspension == nil, ocrTask == nil, comparisonTask == nil else { return }
        if OCRPartialPreference.enabled(), comparisonDisabledKey != comparisonKey(frame) {
            scheduleImageComparison(frame)
        } else {
            scheduleOCR(frame, mode: .realtime, roi: nil, allowPartial: false)
        }
    }

    private func resetAXPreview() {
        if axPreview != nil { continuity = nil }
        if axPreview != nil { diagnostics.update(["axPreviewActive": "false"]) }
        axPreview?.invalidate()
        axPreview = nil
    }

    /// Capture can advance many times during a single collection. Keep the
    /// display timeline independent of committed AX snapshots and caches.
    @discardableResult
    private func preview(for frame: FrameEnvelope, project: Bool) -> AXProgressivePresenter? {
        guard usesAXPreview else { return nil }
        let scope = previewScope(for: frame)
        let opacity = displayMode == .overlay ? 1 : MirrorBackgroundOpacity.load()
        let scroll = axPartialUpdatesEnabled && AXScrollPreference.enabled()
        if let presenter = axPreview, presenter.scope == scope {
            presenter.opacity = opacity
            presenter.allowScroll = scroll
            presenter.receive(frame.previewCapture, project: project)
            return presenter
        }
        resetAXPreview()
        let presenter = AXProgressivePresenter(scope: scope, capture: frame.previewCapture,
            opacity: opacity, allowScroll: scroll, display: { [weak self] frame, capture in
                self?.display(frame, previewCapture: capture)
            })
        axPreview = presenter
        return presenter
    }

    private func cancelAXScene() {
        axSettleTask?.cancel()
        axSettleTask = nil
        axIntervalWaiting = false
        contentRevision += 1
        pendingAutomaticFrame.clear()
        ocrTask?.cancel()
        ocrTask = nil
        ocrTaskRevision = nil
        axPartialBaseline = nil
        latestAXFrame = nil
        latestAXTranslation = nil
        latestAXRenderedFrame = nil
        yomiAlignment.clearRecognition()
        imageOCRProcessor.reset()
        cancelProcessingStatus()
    }

    private func presentAX(_ frame: MirrorFrame, value: AXTranslatedFrame,
                           presenter: AXProgressivePresenter?, task: UInt64, final: Bool) async {
        guard final || presenter != nil else { return }
        deferredAtomicAX = nil
        latestAXRenderedFrame = frame
        if let presenter {
            // A terminal failure is still recorded as such. Its missing
            // artwork cannot replace verified lines on the current screen.
            let complete = final && value.frame.snapshot.status == .complete && value.imageOCR.failures == 0 &&
                !value.entries.contains { ["failed", "partial", "source_unavailable"].contains($0.status) }
            guard await presenter.submit(frame, task: task, final: final, complete: complete) else { return }
            if final { continuity?.finish(frame.frameID, failed: !complete) }
        } else {
            display(frame)
        }
        onAXPresentation?(value)
    }

    private func scheduleAX(_ frame: FrameEnvelope, origin: MirrorStatusOrigin, settled: Bool = false, bypassInterval: Bool = false) {
        if origin == .userAction { continuity = nil }
        cancelPrefetch()
        let presenter = preview(for: frame, project: false)
        // Only the common detector can authorize an immediate projection.
        // A fallback screenshot is allowed to replace a verified composite
        // when its own collection finishes, never while still unverified.
        let allowProgress = presenter != nil && (!settled || admittedFrame?.id == frame.id)
        let activeGeneration = generation, activeRevision = contentRevision
        ocrTaskSequence &+= 1
        let sequence = ocrTaskSequence
        let collectionEpoch = stabilityEpoch
        // An explicit refresh resets the detector even when the current
        // selection already has an AX result. A region change clears both.
        let hasReference = frame.hasChangeReference || (origin == .userAction && latestAXFrame != nil)
        let fullEpoch = axFullCollectionEpoch
        let partialKey = comparisonKey(frame)
        let diagnosticID = beginDiagnosticFrame(frame, task:sequence, origin:origin, settled:settled)
        let diagnosticContext=diagnosticID.map { DiagnosticFrameContext(diagnostics,id:$0) }
        ocrTaskRevision = activeRevision
        showProcessingStatus(.recognizing, frameID:frame.id, origin:origin)
        ocrTask = Task { [weak self] in
            guard let self else { return }
            var yomiPreparation: Task<AXYomiAlignment.Prepared,Never>?
#if !LST_EXCLUDE_DEBUG_FEATURES
            RefreshTrace.shared.taskStarted(diagnosticID)
#endif
            // Initial and settled frames use native AX geometry. With no
            // reference, repeated text can look like a large scroll to Yomi.
            let correction = hasReference && !settled && AXCoordinateCorrection.load()
            let correctionRevision = self.coordinateCorrectionRevision
            defer {
                yomiPreparation?.cancel()
                presenter?.finish(task: sequence)
#if !LST_EXCLUDE_DEBUG_FEATURES
                RefreshTrace.shared.taskEnded(diagnosticID, cancelled:Task.isCancelled,
                    superseded:self.generation != activeGeneration || self.contentRevision != activeRevision || self.ocrTaskSequence != sequence)
                RefreshTrace.shared.event("processing.finished",id:diagnosticID)
#endif
                if self.generation == activeGeneration, self.ocrTaskSequence == sequence {
                    self.ocrTask = nil; self.ocrTaskRevision = nil
                    if !self.processPendingAutomaticFrameIfPossible() { self.armAXSettle() }
                }
            }
            var diagnosticRequestID:UUID?
            do {
                if origin == .automatic && !settled && !bypassInterval && self.axPartialUpdatesEnabled,
                   let kind = self.axRefreshSchedule.comparisonWaitKind(
                    fullMilliseconds: self.capturePolicy.axRefreshIntervalMilliseconds,
                    partialMilliseconds: self.capturePolicy.axPartialIntervalMilliseconds, now: .now) {
                    let wait = self.axRefreshSchedule.remaining(for: kind,
                        fullMilliseconds: self.capturePolicy.axRefreshIntervalMilliseconds,
                        partialMilliseconds: self.capturePolicy.axPartialIntervalMilliseconds, now: .now)
                    self.axIntervalWaiting = true
                    defer { if self.ocrTaskSequence == sequence { self.axIntervalWaiting = false } }
                    self.storePendingAutomaticFrame(self.admittedFrame ?? frame)
                    #if !LST_EXCLUDE_DEBUG_FEATURES
                    let traceWait = RefreshTrace.shared.beginWait(frame:frame.id,task:diagnosticID,reason:"refresh_interval")
                    defer { RefreshTrace.shared.endWait(traceWait) }
                    #endif
                    try await Task.sleep(for: self.axIntervalSleep(wait))
                    return
                }
                var collectionRequest = try self.axRequest()
                diagnosticRequestID=collectionRequest.diagnosticRequestID
                var comparison: FrameComparisonImage?
                var scrollImage: FrameComparisonImage?
                var yomiPlan: AXYomiRecognition.Plan?
                if self.axPartialUpdatesEnabled {
                    let baseline=self.axPartialBaseline
                    let compatible = origin == .automatic && !settled && baseline?.key == partialKey
                    let eligible = compatible && baseline?.fullEpoch == fullEpoch
                    let difference=await self.comparisonWorker.compare(frame.image,frameID:frame.id,
                        reference:compatible ? baseline?.image : nil)
#if !LST_EXCLUDE_DEBUG_FEATURES
                    RefreshTrace.shared.comparison(difference,reference:compatible ? baseline?.image : nil,frame:frame.id,id:diagnosticID)
#endif
                    comparison=difference.current
                    var dirty = eligible ? await self.comparisonWorker.planRegions(
                        difference.regions, capture: frame.image, referenceID: baseline?.image.frameID,
                        reference: self.recognitionReference, damage: frame.damage, samples: frame.samples) : nil
                    var yomiScroll: OCRScrollPlan?
                    if AXScrollPreference.enabled() {
                        let broad=(difference.regions ?? []).reduce(CGFloat.zero) { $0 + $1.width*$1.height } > CGFloat(frame.image.width*frame.image.height)*0.25
                        let motion=await self.comparisonWorker.scroll(frame.image,frameID:frame.id,
                            reference:compatible ? baseline?.scrollImage : nil,
                            coarseReference:baseline?.image,coarseCurrent:difference.current,
                            attempt:compatible && (!eligible || broad))
                        scrollImage=motion.current
                        if let plan=motion.plan {
                            self.continuity?.clear(frame.id, reason: "scroll")
                            yomiScroll=plan
                            let selection=collectionRequest.selectionRegion
                            let sx=selection.width/CGFloat(frame.image.width),sy=selection.height/CGFloat(frame.image.height)
                            collectionRequest.scrollReuse=AXScrollReuse(deltaY:CGFloat(plan.geometry.deltaY)*sy,
                                body:CGRect(x:selection.minX+plan.geometry.body.minX*sx,y:selection.minY+plan.geometry.body.minY*sy,
                                    width:plan.geometry.body.width*sx,height:plan.geometry.body.height*sy))
                            dirty=plan.dirty
                        }
                        self.diagnostics.event("ax.scroll.comparison",frame:diagnosticID,[
                            "accepted":String(motion.plan != nil),"deltaY":String(motion.plan?.geometry.deltaY ?? 0),
                            "seconds":String(motion.seconds),"referenceFrameID":String(baseline?.image.frameID ?? 0),
                            "reason":motion.plan != nil ? "validated" : (compatible && (!eligible || broad) ? "unresolved_motion":"no_motion_or_baseline")])
                    }
                    if eligible, dirty?.isEmpty == true, yomiScroll == nil {
                        self.diagnostics.event("capture.skipped", frame: diagnosticID, ["frameID": String(frame.id), "reason": "comparison_unchanged"])
                        return
                    }
                    if compatible, let baseline { yomiPlan = .init(reference:baseline.image.frameID,dirty:dirty,scroll:yomiScroll) }
                    if compatible, let dirty, !dirty.isEmpty, let baseline {
                        collectionRequest.partialReference=baseline.requestID
                        let region=collectionRequest.selectionRegion
                        let sx=region.width/CGFloat(frame.image.width), sy=region.height/CGFloat(frame.image.height)
                        collectionRequest.changedRegions=dirty.map {
                            CGRect(x:region.minX+$0.minX*sx,y:region.minY+$0.minY*sy,width:$0.width*sx,height:$0.height*sy)
                        }
                    }
                    self.diagnostics.event("ax.partial.comparison",frame:diagnosticID,[
                        "eligible":String(eligible),"regions":String(dirty?.count ?? -1),
                        "renderSeconds":String(difference.renderSeconds),"differenceSeconds":String(difference.differenceSeconds)])
                }
#if !LST_EXCLUDE_DEBUG_FEATURES
                collectionRequest.collectRefreshTrace = RefreshTrace.shared.isRecording
                if RefreshTrace.shared.isRecording {
                    let region = collectionRequest.selectionRegion
                    let sx = CGFloat(frame.image.width)/region.width, sy = CGFloat(frame.image.height)/region.height
                    func pixels(_ r:CGRect) -> CGRect { CGRect(x:(r.minX-region.minX)*sx,y:(r.minY-region.minY)*sy,width:r.width*sx,height:r.height*sy) }
                    var boxes = collectionRequest.changedRegions.map { RefreshTraceBox(pixels($0),kind:"planned") }
                    if let scroll = collectionRequest.scrollReuse { boxes.append(RefreshTraceBox(pixels(scroll.body),kind:"body",label:"dy=\(scroll.deltaY*sy)px")) }
                    RefreshTrace.shared.detail("ax.plan",id:diagnosticID,fields:["strategy":collectionRequest.partialReference == nil ? "full":"partial", "partialReference":collectionRequest.partialReference?.uuidString ?? "", "referenceFrameID":String(self.axPartialBaseline?.image.frameID ?? 0)],boxes:boxes)
                }
#endif
                collectionRequest.trackGeometryObservations = correction
                let request = collectionRequest
                if origin == .automatic && !settled && !bypassInterval {
                    let kind: OCRRefreshSchedule.Kind = request.partialReference == nil ? .full : .partial
                    let wait = self.axRefreshSchedule.remaining(for: kind,
                        fullMilliseconds: self.capturePolicy.axRefreshIntervalMilliseconds,
                        partialMilliseconds: self.capturePolicy.axPartialIntervalMilliseconds, now: .now)
                    if wait > .zero {
                        self.axIntervalWaiting = true
                        defer { if self.ocrTaskSequence == sequence { self.axIntervalWaiting = false } }
                        self.storePendingAutomaticFrame(self.admittedFrame ?? frame)
                        self.diagnostics.event("ax.interval.wait", ["kind":String(describing:kind),"remaining":String(describing:wait)])
                        #if !LST_EXCLUDE_DEBUG_FEATURES
                        let traceWait = RefreshTrace.shared.beginWait(frame:frame.id,task:diagnosticID,reason:"refresh_interval")
                        defer { RefreshTrace.shared.endWait(traceWait) }
                        #endif
                        try await Task.sleep(for:self.axIntervalSleep(wait))
                        return
                    }
                }
                try Task.checkCancellation()
                self.axRefreshSchedule.started(request.partialReference == nil ? .full : .partial, at: .now)
                let axStarted=DispatchTime.now().uptimeNanoseconds
                self.diagnostics.event("ax.requested",frame:diagnosticID)
                if correction {
                    let worker = self.yomiAlignment
                    yomiPreparation = Task { await worker.prepare(image:frame.image,selection:request.selectionRegion,captureScale:frame.captureScale,reuseKey:"\(activeGeneration):\(correctionRevision):\(partialKey)",frameID:frame.id,plan:yomiPlan) }
                }
                let result = try await self.ax.collect(request)
                var collectionStrategy: String?
                if request.partialReference != nil,
                   let metadata = (try? JSONSerialization.jsonObject(with: result.metadata)) as? [String:Any],
                   let partial = metadata["partialCollection"] as? [String:Any] {
                    collectionStrategy = partial["strategy"] as? String
                }
                if collectionStrategy == "full" {
                    // A safety fallback has already completed. Conservatively start
                    // its full cooldown now rather than immediately retrying again.
                    self.axRefreshSchedule.started(.full, at: .now)
                }
#if !LST_EXCLUDE_DEBUG_FEATURES
                RefreshTrace.shared.axResult(result,request:request,image:frame.image,id:diagnosticID)
#endif
                self.recordAXDiagnostic(result,id:diagnosticID)
                let access=await self.ax.diagnosticSnapshot(for:request.diagnosticRequestID)
                self.recordAXAccessDiagnostic(access,requestID:request.diagnosticRequestID,id:diagnosticID)
                self.diagnostics.mark("ax.finished",id:diagnosticID,["seconds":String(Double(DispatchTime.now().uptimeNanoseconds-axStarted)/1e9),"status":result.status.rawValue])
                guard !Task.isCancelled, self.generation == activeGeneration,
                      self.contentRevision == activeRevision, self.ocrTaskSequence == sequence else { self.diagnostics.event("result.discarded",frame:diagnosticID,["reason":"stale_or_cancelled"]); return }
                if result.status == .failed { throw SessionCollectionFailure.failed }
                try AXSnapshotIdentityFailure.validate(result,phase:"extraction",frameID:frame.id)
                var yomiResult: AXYomiAlignment.Result?
                if let preparation = yomiPreparation {
                    let prepared = await preparation.value
                    let localReuse = AXYomiAlignment.isLocalReuse(strategy: collectionStrategy,
                        scroll: request.scrollReuse, changes: request.changedRegions, selection: request.selectionRegion)
                    yomiResult = await self.yomiAlignment.complete(prepared, snapshot: result,
                        selection: request.selectionRegion, localReuse: localReuse)
                    if let corrected = yomiResult?.snapshot {
                        do { try AXSnapshotIdentityFailure.validate(corrected,phase:"rendering",frameID:frame.id) }
                        catch {
                            self.diagnostics.add("ax-rendering-nodes.json",document:.init(data:corrected.nodes),to:diagnosticID)
                            self.diagnostics.add("ax-rendering-paragraphs.json",document:.init(data:corrected.paragraphs),to:diagnosticID)
                            throw error
                        }
                    }
#if !LST_EXCLUDE_DEBUG_FEATURES
                    if let yomiResult { RefreshTrace.shared.yomi(prepared:prepared,result:yomiResult,snapshot:result,selection:request.selectionRegion,image:frame.image,id:diagnosticID) }
#endif
                    self.diagnostics.event("ax.yomi_alignment",frame:diagnosticID,yomiResult?.fields ?? [:])
                    guard !Task.isCancelled, self.generation == activeGeneration, self.contentRevision == activeRevision,
                          self.ocrTaskSequence == sequence, self.coordinateCorrectionRevision == correctionRevision else { return }
                    self.yomiAlignment.commitRecognition(prepared)
                }
                self.failureDeduplicator.succeeded(.ax)
                let bodyScope=AXBodyScope(generation:activeGeneration,processID:request.processID,windowID:request.windowID,
                    window:request.windowFrame,selection:request.selectionRegion,pixels:CGSize(width:frame.image.width,height:frame.image.height),
                    direction:String(describing:self.translationDirection),protection:self.protectsNonSourceText)
                let capturedFrame = AXFrameSnapshot(snapshot:result,renderingSnapshot:yomiResult?.snapshot,coordinateCorrectionDiagnostics:yomiResult?.fields ?? [:],image:frame.image,frameID:frame.id,receivedAt:frame.receivedAt)
                self.latestAXFrame = capturedFrame
                let (retainedBody,reuseDiagnostic) = self.bodyRetention.resolve(frame:capturedFrame,scope:bodyScope,
                    samples:frame.samples,sensitivity:self.capturePolicy.sensitivity)
                if let presenter {
                    var panels = retainedBody?.panels ?? result.documentSurfaces.flatMap { surface in
                        surface.dialogBoxes.map { AXBodyRetention.pixel($0.cgRect, scope: bodyScope) }
                    }
                    panels += reuseDiagnostic.rejectedRegions ?? []
                    let replaced = presenter.updateDocument(result.documentSurfaces.compactMap(\.url).first,
                                             panels: panels, task: sequence, imageViewer: result.imageViewerActive)
                    if replaced { self.continuity?.clear(frame.id, reason: "document") }
                    self.continuity?.exclude(panels, id: frame.id)
                }
                if !self.translatesAXParagraphs {
                    self.display(MirrorFrame(image:frame.image,translatedItems:[],frameID:frame.id))
                }
                self.onAXExtraction?(result, frame.image, frame.id)
                if allowProgress, self.translatesAXParagraphs, retainedBody != nil, let captured=self.latestAXFrame {
                    let visible=AXTranslatedFrame(frame:captured,entries:[],retainedBody:retainedBody,bodyReuseDiagnostic:reuseDiagnostic)
                    let artwork=await AXLineRendering.render(visible)
                    guard !Task.isCancelled, self.generation == activeGeneration,self.contentRevision == activeRevision,self.ocrTaskSequence == sequence else { return }
                    let presentation=self.axPresentation(visible,artwork:artwork)
                    await self.presentAX(presentation, value: visible, presenter: presenter, task: sequence, final: false)
                    try Task.checkCancellation()
                }
                if self.translatesAXParagraphs {
                    let translator = AXParagraphTranslator(broker: self.broker, direction: self.translationDirection, includesEnglish: self.includesEnglish)
                    let englishEnabled = self.includesEnglish
                    let requestProtection = self.protectsNonSourceText
                    let imageJobs = AXImageOCRProcessor.jobs(snapshot:result,image:frame.image,selection:request.selectionRegion)
                    let total = result.paragraphUnits.count + imageJobs.count
                    self.showProcessingStatus(.translating(completed:0,total:total),frameID:frame.id,origin:origin)
                    if !result.imageRegions.contains(where: { $0.status == "selected" }) { self.imageOCRProcessor.reset() }
                    var imageOCR = AXImageOCRResult()
                    let settings = self.ocrSettings[.realtime] ?? OCRSettings.defaultProfile(for:.realtime)
                    let direction = self.translationDirection
                    let processor = self.imageOCRProcessor, ocr = self.ocr, broker = self.broker
                    let ocrContext = OCRRequestContext(captureScale: frame.captureScale)
                    let (events, continuation) = AsyncThrowingStream<AXWorkResult, Error>.makeStream()
                    guard let capturedFrame = self.latestAXFrame else { return }
                    let work = presenter.map { _ in
                        AXPreviewWork(task: sequence, frame: capturedFrame, scope: bodyScope, images: imageJobs)
                    }
                    if let work {
                        self.continuity?.recognizeAX(capturedFrame, regions: work.reference.regions)
                        if let continuity = self.continuity, !imageJobs.isEmpty {
                            let frameID = frame.id
                            work.imageRecognized = { [weak continuity] lines, crop in
                                continuity?.recognizeOCR(lines, id: frameID, bounds: crop, image: true)
                            }
                        }
                        presenter?.begin(work)
                    }
                    let rendering = AXLineRendering.Session(diagnostic:diagnosticContext, trackPreview: presenter != nil)
                    var completedArtwork: AXRenderArtwork?
                    let entries = try await withThrowingTaskGroup(of:Void.self) { producers in
                        producers.addTask {
                            do {
                                try await withThrowingTaskGroup(of:Void.self) { group in
                                    if !imageJobs.isEmpty {
                                        group.addTask {
                                            _ = try await DiagnosticTaskScope.$context.withValue(diagnosticContext) { try await processor.process(snapshot:result,image:frame.image,
                                                selection:request.selectionRegion,ocr:ocr,broker:broker,settings:settings,direction:direction,includesEnglish:englishEnabled,protectsNonSourceText:requestProtection,context:ocrContext,
                                                previewWork: work, onCompletion: { continuation.yield(.images($0)) }) }
                                        }
                                    }
                                    for (index, paragraph) in result.paragraphUnits.enumerated() {
                                        let request = AXTranslationRequest(paragraph:paragraph)
                                        group.addTask {
                                            let value = try await DiagnosticTaskScope.$context.withValue(diagnosticContext) {
                                                try await AXPreviewWork.run(work, key: .paragraph(paragraph.node)) {
                                                    try await translator.translate(request,node:paragraph.node)
                                                }
                                            }
                                            if let value { continuation.yield(.paragraph(index,value)) }
                                        }
                                    }
                                    try await group.waitForAll()
                                }
                                continuation.finish()
                            } catch { continuation.finish(throwing:error) }
                        }
                        defer { producers.cancelAll() }
                        var completed: [(Int, AXParagraphTranslation)] = []
                        var images: [Int:AXImageOCRResult] = [:]
                        var lastPresentation: ContinuousClock.Instant?
                        var flush: Task<Void, Never>?
                        defer { flush?.cancel() }
                        var finished = 0
                        var artwork: AXRenderArtwork?
                        var renderedParagraphs = -1
                        for try await entry in events {
                            try Task.checkCancellation()
                            guard self.generation == activeGeneration, self.contentRevision == activeRevision,
                                  self.ocrTaskSequence == sequence else { throw CancellationError() }
                            let imageCompleted: Bool, painted: Bool
                            var isProgress = true
                            switch entry {
                            case let .paragraph(index,value):
                                if value.status == "skipped_non_source_language",
                                   let boxes = work?.reference.regions[.paragraph(value.node)] {
                                    self.continuity?.exclude(boxes, id: frame.id, reason: "non_source")
                                }
                                let prepared = AXTranslatedFrame(frame:capturedFrame,entries:[value])
                                painted = await rendering.prepare(prepared,node:value.node)
                                try Task.checkCancellation()
                                completed.append((index,value)); imageCompleted = false
                                finished += 1
                            case let .images(value):
                                images[value.index] = value.result
                                let ordered = images.keys.sorted().compactMap { images[$0] }
                                imageOCR = AXImageOCRResult(layers:ordered.flatMap(\.layers),diagnostics:ordered.flatMap(\.diagnostics),maxConcurrentOCR:ordered.map(\.maxConcurrentOCR).max() ?? 0)
                                imageCompleted = true
                                painted = value.result.layers.contains(where: \.hasTranslationPaint)
                                finished += 1
                            case .flush:
                                guard flush != nil, finished < total else { continue }
                                flush = nil
                                isProgress = false
                                painted = true
                                imageCompleted = false
                            }
                            if let captured = self.latestAXFrame {
                                let allParagraphs = completed.count == result.paragraphUnits.count
                                let entries = completed.sorted { $0.0 < $1.0 }.map { $0.1 }
                                if isProgress {
                                    let progress = AXTranslatedFrame(frame:captured,entries:entries,retainedBody:retainedBody,bodyReuseDiagnostic:reuseDiagnostic,imageOCR:imageOCR)
                                    self.recordAXTranslationDiagnostic(progress,id:diagnosticID)
                                    self.onAXTranslationProgress?(progress)
                                    self.showProcessingStatus(.translating(completed:finished,total:total),frameID:frame.id,origin:origin)
                                }
                                guard allowProgress, finished < total else { continue }
                                if painted, !imageCompleted, !allParagraphs,
                                   let deadline = lastPresentation?.advanced(by: .milliseconds(50)), deadline > .now {
                                    // A burst followed by a slow paragraph needs a trailing
                                    // presentation even when the producer sends no more events.
                                    if flush == nil {
                                        flush = Task {
                                            do { try await Task.sleep(until: deadline, clock: .continuous) }
                                            catch { return }
                                            continuation.yield(.flush)
                                        }
                                    }
                                    continue
                                }
                                if allParagraphs || painted {
                                    flush?.cancel()
                                    flush = nil
                                    let visible = AXTranslatedFrame(frame:captured,entries:entries,retainedBody:retainedBody,bodyReuseDiagnostic:reuseDiagnostic,imageOCR:imageOCR)
                                    if artwork == nil || renderedParagraphs != entries.count {
                                        artwork = await rendering.render(visible)
                                        renderedParagraphs = entries.count
                                    }
                                    try Task.checkCancellation()
                                    guard self.generation == activeGeneration, self.contentRevision == activeRevision,
                                          self.ocrTaskSequence == sequence else { throw CancellationError() }
                                    if let artwork {
                                        let presentation = self.axPresentation(visible,artwork:artwork)
                                        await self.presentAX(presentation, value: visible, presenter: presenter, task: sequence, final: false)
                                        try Task.checkCancellation()
                                        lastPresentation = .now
                                    }
                                }
                            }
                        }
                        try await producers.waitForAll()
                        if renderedParagraphs == completed.count { completedArtwork = artwork }
                        return completed.sorted { $0.0 < $1.0 }.map { $0.1 }
                    }
                    guard !Task.isCancelled, self.generation == activeGeneration,
                          self.contentRevision == activeRevision, self.ocrTaskSequence == sequence,
                          let captured = self.latestAXFrame else { return }
                    let translated = AXTranslatedFrame(frame:captured,entries:entries,retainedBody:retainedBody,bodyReuseDiagnostic:reuseDiagnostic,imageOCR:imageOCR)
                    let artwork: AXRenderArtwork
                    if let completedArtwork, work?.incomplete != true { artwork = completedArtwork }
                    else { artwork = await rendering.render(translated) }
                    guard !Task.isCancelled, self.generation == activeGeneration,
                          self.contentRevision == activeRevision, self.ocrTaskSequence == sequence else { self.diagnostics.event("result.discarded",frame:diagnosticID,["reason":"stale_or_cancelled"]); return }
                    let rendered = self.axPresentation(translated,artwork:artwork)
                    if let work, work.incomplete {
                        // A newer capture owns the next full collection. Never
                        // commit a selectively cancelled batch as its baseline.
                        await self.presentAX(rendered, value: translated, presenter: presenter, task: sequence, final: false)
                        self.diagnostics.event("ax.preview.withdrawn", frame: diagnosticID,
                            ["count": String(work.withdrawnCount)])
                        return
                    }
                    // While scrolling, AX can return translated paragraphs whose
                    // lines have all moved outside the capture. In atomic mode
                    // keep the previous whole screen until the next result or
                    // the already scheduled native settle. A genuinely empty
                    // screen, a new scene and manual requests still commit.
                    if self.mirrorUpdateStyle == .atomic, origin == .automatic, !settled,
                       self.axSettleEpoch != nil, frame.receivedAt < self.axSettleFrameTime,
                       rendered.axPaintCount == 0, (self.latestAXRenderedFrame?.axPaintCount ?? 0) > 0,
                       entries.contains(where: { $0.status == "translated" }) {
                        if self.axSettleEpoch == collectionEpoch { self.deferredAtomicAX = rendered }
                        self.diagnostics.event("ax.atomic.deferred", frame: diagnosticID, ["frameID": String(frame.id)])
                    } else {
                        await self.presentAX(rendered, value: translated, presenter: presenter, task: sequence, final: true)
                    }
                    guard !Task.isCancelled, self.generation == activeGeneration,
                          self.contentRevision == activeRevision, self.ocrTaskSequence == sequence else { return }
                    self.bodyRetention.store(value:translated,artwork:artwork,scope:bodyScope,samples:frame.samples)
                    self.recordAXTranslationDiagnostic(translated,id:diagnosticID)
                    self.latestAXTranslation = translated
                    let attempts = entries.filter { ["failed", "translated", "partial"].contains($0.status) }
                    self.showProcessingStatus(.axCompleted(translationFailures:entries.filter { $0.status == "failed" }.count, imageFailures:imageOCR.failures, extractionIncomplete:result.status != .complete),frameID:frame.id,origin:origin)
                    if (self.broker as? TranslationBroker)?.englishBroker?.preparationError != nil,
                       entries.contains(where: { $0.sourceLanguage == "en" && $0.status == "failed" })
                        || imageOCR.diagnostics.contains(where: { $0.lines.contains(where: {
                            $0.translation == nil && EnglishSentencePolicy.accepts($0.source, direction: direction)
                        }) }) {
                        self.reportFailure(TranslatorError.englishLanguageModelUnavailable, stage: .translation, userInitiated: origin == .userAction)
                    } else if !attempts.isEmpty && attempts.allSatisfy({ $0.status == "failed" }) && imageOCR.layers.isEmpty { self.reportFailure(nil, stage: .translation, userInitiated: origin == .userAction) }
                    else if attempts.isEmpty && !imageOCR.diagnostics.isEmpty && imageOCR.failures == imageOCR.diagnostics.count {
                        let stage: SessionFailure.Stage = imageOCR.diagnostics.contains { $0.status == "failed" } ? .ocr : .translation
                        self.reportFailure(nil, stage: stage, userInitiated: origin == .userAction)
                    } else { self.failureDeduplicator.succeeded(.translation) }
                    self.onAXTranslation?(translated)
                } else {
                    self.showProcessingStatus(.axCompleted(translationFailures:0, imageFailures:0, extractionIncomplete:result.status != .complete),frameID:frame.id,origin:origin)
                }
                if result.status != .failed, retainedBody == nil, let comparison,
                   !Task.isCancelled, self.generation == activeGeneration,
                   self.contentRevision == activeRevision, self.ocrTaskSequence == sequence {
                    await self.ax.commitCollection(requestID:request.diagnosticRequestID)
                    guard !Task.isCancelled, self.generation == activeGeneration,
                          self.contentRevision == activeRevision, self.ocrTaskSequence == sequence else { return }
                    self.recognitionReference = .init(id: frame.id, image: frame.image, samples: frame.samples)
                    self.axPartialBaseline=(request.diagnosticRequestID,partialKey,comparison,scrollImage,fullEpoch)
                } else { self.axPartialBaseline=nil }
                if request.partialReference == nil, (result.status == .complete || self.axPartialBaseline?.requestID == request.diagnosticRequestID), self.axSettleEpoch == collectionEpoch,
                   self.stabilityEpoch == collectionEpoch, frame.receivedAt >= self.axSettleFrameTime {
                    self.clearAXSettle()
                }
                // Acknowledge native reads before background read-ahead can occupy
                // the serial AX queue. Foreground pending frames must not wait for it.
                if self.translatesAXParagraphs, result.status == .complete,
                   !Task.isCancelled, self.generation == activeGeneration,
                   self.contentRevision == activeRevision, self.ocrTaskSequence == sequence {
                    self.startPrefetch(requestID:request.diagnosticRequestID,frameID:frame.id,total:result.prefetchCandidateCount)
                }
            } catch {
                if let requestID=diagnosticRequestID { self.recordAXAccessDiagnostic(await self.ax.diagnosticSnapshot(for:requestID),requestID:requestID,id:diagnosticID) }
                if let conflict = error as? AXSnapshotIdentityFailure {
                    self.diagnostics.add("ax-identity-conflict.json",document:.init(conflict,estimatedBytes:4096+conflict.collisions.count*128),to:diagnosticID)
                    self.diagnostics.mark("ax.identity_conflict",id:diagnosticID,["identityConflictPhase":conflict.phase,"identityConflictFrameID":String(conflict.frameID),"identityCollisionCount":String(conflict.collisions.count),"identityCollisionSample":conflict.collisions.prefix(16).map { "\($0.kind):\($0.id)@\($0.indices.prefix(16).map(String.init).joined(separator:","))" }.joined(separator:";")])
                }
                self.diagnostics.error(error,stage:"ax",id:diagnosticID)
                self.updateWorkspaceVisibility()
                if !Task.isCancelled, self.generation == activeGeneration,
                   self.contentRevision == activeRevision, self.ocrTaskSequence == sequence,
                   self.createsOutputWindow, let anchor = self.windowTrackingAnchor,
                   let axError = error as? AXExtractionError,
                   [.windowMappingFailed, .windowChanged].contains(axError),
                   case .unavailable(let reason) = self.lookupTrackedWindow(anchor: anchor) {
                    self.setWaitingForTargetWindow(true, reason: "ax." + reason.rawValue)
                }
                guard !Task.isCancelled, self.generation == activeGeneration,
                      self.contentRevision == activeRevision, self.ocrTaskSequence == sequence else { self.diagnostics.event("result.discarded",frame:diagnosticID,["reason":"stale_or_cancelled"]); return }
                self.axPartialBaseline=nil
                self.continuity?.finish(frame.id, failed: true)
                if let axError=error as? AXExtractionError, [.windowMappingFailed,.windowChanged,.targetTerminated].contains(axError) { self.bodyRetention.reset() }
                self.reportFailure(error, stage: .ax, userInitiated: origin == .userAction, frameID: frame.id)
                self.onAXExtractionError?(error)
            }
        }
    }

    func start(
        screen: NSScreen, selection: CGRect,
        initialDockingState: MirrorDockingState? = nil,
        initialDisplayMode: TranslationDisplayMode? = nil,
        mirrorUpdateStyle: MirrorUpdateStyle = .load(),
        captureTarget: CaptureTarget = .allContent,
        benchmarkDiagnostics: Bool = false,
        debugCaptureTranscript: DebugCaptureTextTranscript? = nil,
        selectionToken: UUID? = nil
    ) async throws {
        if let selectionToken, selectionSuspension != selectionToken { throw CancellationError() }
        selectionDidFinish(token: selectionSuspension, cancelled: selectionTiming?.cancelled == true)
        selectionSuspension = nil
        lifecycleRequest += 1
        let request = lifecycleRequest
        startupTiming = StartupTiming(request: request, requestedAt: DispatchTime.now().uptimeNanoseconds)
        let previous = lifecycleTail
        let retired = detachSession(preserveDisplay: true, preservingTranscript: debugCaptureTranscript)
        let configuration = StartConfiguration(screen: screen, selection: selection,
            docking: initialDockingState, displayMode: initialDisplayMode, updateStyle: mirrorUpdateStyle,
            target: captureTarget, benchmarkDiagnostics: benchmarkDiagnostics, transcript: debugCaptureTranscript)
        startConfiguration = configuration
        sessionState = .starting
        diagnostics.begin()
        self.selection = selection
        self.selectedScreen = screen
        if let initialDisplayMode {
            displayMode = initialDisplayMode
            initialDisplayMode.save()
        }
        mirrorDockingState = initialDockingState ?? MirrorDockingState.load()
        self.mirrorUpdateStyle = mirrorUpdateStyle
        if createsOutputWindow {
            createOutputWindow()
            startupTiming?.windowPresentedAt = DispatchTime.now().uptimeNanoseconds
            mirror?.setSessionReady(false)
            regionBorder?.setInteractionsEnabled(false)
            mirror?.showProcessingStatus(.preparing, frameID: 0, origin: .userAction)
        }
        // Discovery is independent of the previous stream's teardown. Keep its
        // result local until the serialized lifecycle accepts this request.
        let discovery = Task { @MainActor in
            let result: (CaptureTargetResolution, CaptureStartPreparation?)
            if captureTarget == .allContent {
                result = try await self.targetResolver.prepareCapture(for: selection, on: screen)
            } else {
                result = (CaptureTargetResolution(target: captureTarget, candidate: captureTarget.application), nil)
            }
            if self.lifecycleRequest == request {
                self.startupTiming?.discoveryFinishedAt = DispatchTime.now().uptimeNanoseconds
            }
            return result
        }
        let task = Task { @MainActor in
            await previous?.value
            await self.finishRetiring(retired)
            guard self.lifecycleRequest == request else { discovery.cancel(); throw CancellationError() }
            self.startupTiming?.previousStoppedAt = DispatchTime.now().uptimeNanoseconds
            do {
                let (resolution, preparation) = try await discovery.value
                guard self.lifecycleRequest == request, self.selectionSuspension == nil else { throw CancellationError() }
                try await self.startSerial(configuration: configuration, resolution: resolution,
                    preparation: preparation, request: request)
            } catch {
                // A superseded or selection-suspended request cannot reset the
                // window/state belonging to its successor or its frozen view.
                guard self.lifecycleRequest == request, self.selectionSuspension == nil else { throw CancellationError() }
                if !(error is CancellationError), SessionFailure.make(error, stage: .capture).permission != .screenCapture {
                    self.reportFailure(error, stage: .capture, userInitiated: true)
                }
                let failed = self.detachSession()
                await self.finishRetiring(failed)
                if self.lifecycleRequest == request {
                    self.sessionState = .idle
                    if !(error is CancellationError) { self.presentStartFailure(error) }
                }
                throw error
            }
        }
        lifecycleTail = Task { _ = await task.result }
        try await task.value
    }

    private func startSerial(
        configuration: StartConfiguration, resolution: CaptureTargetResolution,
        preparation: CaptureStartPreparation?, request: Int
    ) async throws {
        cancelOCRWake()
        partialRefreshSchedule = OCRRefreshSchedule()
        lastReceivedCaptureFrameID = nil
        partialSnapshot = nil
        comparisonReference = nil
        scrollReference = nil
        comparisonTask?.cancel(); comparisonTask = nil
        comparisonDisabledKey = nil
        fullComparisonAfterFrame = nil
        self.captureTarget = resolution.target
        // Once discovery identifies a target, cancellation restores that exact
        // target rather than resolving whatever happens to overlap it later.
        startConfiguration = StartConfiguration(screen: configuration.screen, selection: configuration.selection,
            docking: configuration.docking, displayMode: configuration.displayMode, updateStyle: configuration.updateStyle,
            target: resolution.target, benchmarkDiagnostics: configuration.benchmarkDiagnostics, transcript: configuration.transcript)
        self.availableApplications = resolution.candidate.map { [$0] } ?? []
        if let mirror { updateTargetControl(mirror) }
        diagnostics.update(["lastAttemptTargetBundleID":captureTarget.application?.bundleIdentifier ?? "all","lastAttemptSelection":String(describing:selection)])
        refreshDiagnosticState()
        generation += 1
        let activeGeneration = generation
#if !LST_EXCLUDE_DEBUG_FEATURES
        if let index=CommandLine.arguments.firstIndex(of:"--refresh-trace-root"),index+1<CommandLine.arguments.count {
            await RefreshTrace.shared.waitUntilFinished()
            if !RefreshTrace.shared.isRecording {
                let root=URL(fileURLWithPath:CommandLine.arguments[index+1]).appendingPathComponent(UUID().uuidString)
                try RefreshTrace.shared.start(root:root,settings:refreshTraceSettings())
            }
        }
#endif
        cancelPrefetch()
        contentRevision += 1
        delayedRefinementTask?.cancel()
        delayedRefinementTask = nil
        clearAXSettle()
        resetDetection()
        lastRealtimeLines = []
        lastRealtimeObservationCount = 0
        stabilityEpoch = 0
        lastRefinementEpoch = nil
        self.benchmarkDiagnostics = configuration.benchmarkDiagnostics
        initialComparisonStarted = false
        lastRealtimeOCR = .now - .seconds(2)
        lastMotion = .now
        self.debugCaptureTranscript = configuration.transcript
        captureEpoch += 1

        do {
            try await startCaptureStream(on: configuration.screen, epoch: captureEpoch, preparation: preparation)
            guard generation == activeGeneration, lifecycleRequest == request, selectionSuspension == nil else {
                throw CancellationError()
            }
            if createsOutputWindow { observeWorkspace() }
            sessionState = .running
            startupTiming?.captureStartedAt = DispatchTime.now().uptimeNanoseconds
            mirror?.setSessionReady(accessibilityPermissionAvailable)
            regionBorder?.setInteractionsEnabled(accessibilityPermissionAvailable)
            mirror?.cancelProcessingStatus()
            if let timing = startupTiming, let shown = timing.windowPresentedAt,
               let ready = timing.captureStartedAt {
                let windowMilliseconds = Double(shown - timing.requestedAt) / 1_000_000
                let captureMilliseconds = Double(ready - timing.requestedAt) / 1_000_000
                diagnostics.update([
                    "startupWindowMilliseconds": String(windowMilliseconds),
                    "startupCaptureMilliseconds": String(captureMilliseconds)
                ])
                logger.debug("Session startup window=\(windowMilliseconds)ms capture=\(captureMilliseconds)ms")
            }
            acceptingFrames = accessibilityPermissionAvailable
            if !accessibilityPermissionAvailable { reconcileCaptureSuspension(reason: "accessibility") }
            if selectionTiming?.cancelled == true, selectionTiming?.resumedAt == nil {
                selectionTiming?.resumedAt = DispatchTime.now().uptimeNanoseconds
            }
            startWindowTrackingIfNeeded()
            updateWorkspaceVisibility()
        }
    }

    private func startCaptureStream(on screen: NSScreen, epoch: Int, preparation: CaptureStartPreparation? = nil) async throws {
        guard let displayID = Self.displayID(for: screen) else { throw TranslatorError.noDisplay }
        let streamID = UUID()
        captureStreamID = streamID
        if let engine = capture as? ScreenCaptureEngine {
            engine.onPerformanceFrame = { [weak self] frameID,started,ended in
                Task { @MainActor in
                    self?.diagnostics.event("capture.conversion",["frameID":String(frameID),"startedNanoseconds":String(started),"endedNanoseconds":String(ended),"seconds":String(Double(ended-started)/1e9)])
                }
            }
            engine.onDiagnosticEvent = { [weak self] name in
                Task { @MainActor in self?.diagnostics.event("capture." + name) }
            }
            engine.onFailure = { [weak self] error in
                Task { @MainActor in
                    guard let self, self.captureEpoch == epoch, self.captureStreamID == streamID,
                          self.isSessionActive else { return }
                    self.reportFailure(error, stage: .capture)
                }
            }
        }
        captureNeedsStop = true
        try await capture.start(
            displayID: displayID, screenFrame: screen.frame,
            backingScale: screen.backingScaleFactor, selection: selection,
            target: captureTarget, policy: capturePolicy, preparation: preparation
        ) { [weak self, capture] image, frameID, receivedAt, captureScale in
            let stamp = capture.frameGeneration(for: frameID)
            if capture is ScreenCaptureEngine, stamp == nil { return }
            Task { @MainActor [weak self] in
                guard let self, self.captureEpoch == epoch, self.captureStreamID == streamID else { return }
                if capture is ScreenCaptureEngine,
                   stamp == nil || capture.frameGeneration(for: frameID) != stamp { return }
                self.receive(image, frameID: frameID, receivedAt: receivedAt, captureScale: captureScale, stamp: stamp)
            }
        }
    }

    func toggleOverlayOriginalView() {
        guard canToggleOverlayOriginalView else { return }
        setOverlayOriginalView(!overlayOriginalView)
    }

    private func setOverlayOriginalView(_ enabled: Bool) {
        guard overlayOriginalView != enabled else { return }
        overlayOriginalView = enabled
        mirror?.setOriginalView(enabled)
        updateRegionBorderPresentation()
        reconcileCaptureSuspension(reason: "original_view")
    }

    private func observeWorkspace() {
        let workspace = NSWorkspace.shared
        workspaceObserver = workspace.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: workspace, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateWorkspaceVisibility() }
        }
    }

    private func updateWorkspaceVisibility() {
        guard let mirror, !stopping else { return }
        setOutsideActiveSpace(!mirror.sessionSurfaceIsOnActiveSpace)
    }

    func setOutsideActiveSpace(_ outside: Bool) {
        guard outside != outsideActiveSpace else { return }
        let wasSuspended = shouldSuspendCapture
        outsideActiveSpace = outside
        regionBorder?.setWorkspaceVisible(!outside)
        mirror?.setOverlayWorkspaceVisible(!outside)
        returningWindowFrame = nil
        if outside {
            waitingForTargetWindow = captureTarget.application?.anchorWindowID != nil
            selectionUpdateTask?.cancel()
            selectionUpdateTask = nil
            if selectionInteractionActive {
                finishSelectionInteraction()
                startWindowTrackingIfNeeded()
            }
            if mirror != nil {
                workspaceVisibilityTask = Task { @MainActor [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled, let self else { return }
                        self.updateWorkspaceVisibility()
                    }
                }
            }
        } else {
            workspaceVisibilityTask?.cancel()
            workspaceVisibilityTask = nil
        }
        diagnostics.event("tracking.space", trackingState)
        if wasSuspended != shouldSuspendCapture { reconcileCaptureSuspension(reason: "active_space") }
    }

    private func setWaitingForTargetWindow(_ waiting: Bool, reason: String) {
        guard waiting != waitingForTargetWindow else { return }
        let wasSuspended = shouldSuspendCapture
        waitingForTargetWindow = waiting
        var fields = trackingState
        fields["reason"] = reason
        diagnostics.event("tracking.wait", fields)
        returningWindowFrame = nil
        if wasSuspended != shouldSuspendCapture { reconcileCaptureSuspension(reason: "target." + reason) }
    }

    private func reconcileCaptureSuspension(reason: String, waitForStartup: Bool = false, revalidateTarget: Bool = false) {
        captureTransitionReason = reason
        captureEpoch += 1
        let epoch = captureEpoch
        acceptingFrames = false
        captureSuspended = true
        diagnostics.event(shouldSuspendCapture ? "capture.suspend" : "capture.resuming", trackingState)
        pendingModeRefresh = false
        invalidateCapturedContent()
        let previous = captureTransition
        let startup = waitForStartup ? lifecycleTail : nil
        let selectionToken = selectionSuspension
        captureTransition = Task { @MainActor [weak self] in
            await previous?.value
            await startup?.value
            guard let self, self.captureEpoch == epoch else { return }
            defer {
                if self.captureEpoch == epoch { self.captureTransition = nil }
            }
            await self.stopCaptureIfNeeded()
            if self.captureEpoch == epoch { self.diagnostics.event("capture.stop_completed", self.trackingState) }
            if let selectionToken, self.selectionTiming?.token == selectionToken,
               self.selectionTiming?.captureStoppedAt == nil {
                self.selectionTiming?.captureStoppedAt = DispatchTime.now().uptimeNanoseconds
                self.diagnostics.event("selection.capture.stopped")
            }
            guard self.captureEpoch == epoch else { return }
            await self.modeTransition?.value
            guard self.captureEpoch == epoch else { return }
            await self.ax.suspendCollection()
            guard self.captureEpoch == epoch, self.selectionSuspension == nil else { return }
            if revalidateTarget, let application = self.captureTarget.application {
                await self.updateTrackedWindowPosition(application: application)
            }
            guard self.captureEpoch == epoch, !self.shouldSuspendCapture else { return }
            await self.resumeCapture(epoch: epoch)
        }
    }

    private func resumeCapture(epoch: Int) async {
        while captureEpoch == epoch, let screen = selectedScreen {
            let revision = contentRevision
            let policy = capturePolicy
            do {
                try await startCaptureStream(on: screen, epoch: epoch)
                guard captureEpoch == epoch else { return }
                if revision != contentRevision || policy != capturePolicy {
                    captureStreamID = nil
                    await stopCaptureIfNeeded()
                    continue
                }
                captureSuspended = false
                lastRealtimeOCR = .now - .seconds(2)
                acceptingFrames = true
                diagnostics.event("capture.resumed", trackingState)
                if selectionTiming?.cancelled == true, selectionTiming?.resumedAt == nil {
                    selectionTiming?.resumedAt = DispatchTime.now().uptimeNanoseconds
                    diagnostics.event("selection.resumed")
                }
                return
            } catch {
                guard captureEpoch == epoch else { return }
                diagnostics.event("capture.resume_failed", trackingState)
                if case TranslatorError.captureApplicationUnavailable = error,
                   captureTarget.application?.anchorWindowID != nil {
                    setWaitingForTargetWindow(true, reason: "capture_application_unavailable")
                    return
                }
                reportFailure(error, stage: .capture, userInitiated: true)
                return
            }
        }
    }

    private func presentStartFailure(_ error: Error) {
        guard SessionFailure.make(error, stage: .capture).permission != .screenCapture else { return }
        reusableMirror?.presentSession()
        reusableMirror?.deactivateSession(hide: false)
        reusableMirror?.setSessionReady(false)
        reusableMirror?.showProcessingStatus(.failure(SessionFailure.make(error, stage: .capture)),
            frameID: 0, origin: .userAction)
    }

    func stop() async {
#if !LST_EXCLUDE_DEBUG_FEATURES
        RefreshTrace.shared.stop(reason:"session_ended")
#endif
        selectionSuspension = nil
        lifecycleRequest += 1
        let request = lifecycleRequest
        let previous = lifecycleTail
        let retired = detachSession()
        let task = Task { @MainActor in
            await previous?.value
            await self.finishRetiring(retired)
            if self.lifecycleRequest == request { self.sessionState = .idle }
        }
        lifecycleTail = task
        await task.value
    }

    private func detachSession(preserveDisplay: Bool = false, preservingTranscript: DebugCaptureTextTranscript? = nil) -> RetiredSession {
        sessionState = .stopping
        clearAXSettle()
#if !LST_EXCLUDE_DEBUG_FEATURES
        RefreshTrace.shared.stop(reason:"session_ended")
#endif
        diagnostics.stop()
        modeTransitionID += 1
        modeTransitionInProgress = false
        pendingModeRefresh = false
        failureDeduplicator.reset()
        bodyRetention.reset()
        imageOCRProcessor.reset()
        axPartialBaseline = nil
        yomiAlignment.clearRecognition()
        axRefreshSchedule = OCRRefreshSchedule()
        latestAXFrame = nil
        latestAXTranslation = nil; latestAXRenderedFrame = nil
        stopping = true
        cancelOCRWake()
        captureEpoch += 1
        captureStreamID = nil
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
            self.workspaceObserver = nil
        }
        workspaceVisibilityTask?.cancel()
        workspaceVisibilityTask = nil
        outsideActiveSpace = false
        waitingForTargetWindow = false
        trackingObservation = .init()
        trackingLastPollUptime = nil
        trackingBadgeReason = nil
        captureTransitionReason = "none"
        returningWindowFrame = nil
        overlayOriginalView = false
        captureSuspended = false
        let retired = RetiredSession(captureTransition: captureTransition, modeTransition: modeTransition)
        captureTransition = nil
        modeTransition = nil
        defer { stopping = false }
        generation += 1
        cancelPrefetch()
        contentRevision += 1
        ocrTask?.cancel()
        ocrTask = nil
        ocrTaskRevision = nil
        delayedRefinementTask?.cancel()
        delayedRefinementTask = nil
        windowTrackingTask?.cancel()
        windowTrackingTask = nil
        selectionUpdateTask?.cancel()
        selectionUpdateTask = nil
        windowTrackingAnchor = nil
        latestFrame = nil
        latestCapturedFrame = nil
        lastRealtimeLines = []
        lastRealtimeObservationCount = 0
        resetDetection()
        selectionInteractionActive = false
        pendingAutomaticFrame.clear()
        processingFrames = false
        acceptingFrames = false
        if preserveDisplay {
            // Reposition the existing border in the same presentation pass.
            // Hiding and immediately ordering its panels back in can force a
            // WindowServer transaction wait while the old stream is running.
            regionBorder?.setInteractionsEnabled(false)
        } else {
            regionBorder?.setSessionActive(false)
            reusableMirror?.deactivateSession()
        }
        mirror = nil
        selectedScreen = nil
        captureTarget = .allContent
        availableApplications = []
        paused = false
        if debugCaptureTranscript !== preservingTranscript { debugCaptureTranscript?.close() }
        debugCaptureTranscript = nil
        startConfiguration = nil
        return retired
    }

    private func finishRetiring(_ retired: RetiredSession) async {
        await retired.captureTransition?.value
        await stopCaptureIfNeeded()
        await retired.modeTransition?.value
        await ax.endSession()
    }

    private func stopCaptureIfNeeded() async {
        guard captureNeedsStop else { return }
        await capture.stop()
        captureNeedsStop = false
    }

    func setMirrorUpdateStyle(_ style: MirrorUpdateStyle) async {
        guard style != mirrorUpdateStyle else { return }
        mirrorUpdateStyle = style
        guard selectedScreen != nil else { return }
        cancelPrefetch()
        clearAXSettle()
        cancelSupersededOCR()
        contentRevision += 1
        axIntervalWaiting = false
        lastRefinementEpoch = nil
        resetDetection()
        refreshDiagnosticState()
        guard let frame = latestCapturedFrame, acceptingFrames, refreshMode == .automatic,
              !paused, !captureSuspended, selectionSuspension == nil, !modeTransitionInProgress else { return }
        processMirrorFrame(frame)
    }

    private(set) var includesEnglish = EnglishTranslationPreference.load()
    var onEnglishTranslationChange: ((Bool) -> Void)?
    var currentTranslationDirection: TranslationDirection { translationDirection }
    var currentProtectsNonSourceText: Bool { protectsNonSourceText }

    func setIncludesEnglish(_ enabled: Bool) {
        guard includesEnglish != enabled else { return }
        includesEnglish = enabled
        EnglishTranslationPreference.save(enabled)
        let captured = latestCapturedFrame
        invalidateCapturedContent()
        latestCapturedFrame = captured
        lastRealtimeLines = []; lastRealtimeObservationCount = 0; lastRefinementEpoch = nil
        broker.setIncludesEnglish(enabled)
        mirror?.setIncludesEnglish(enabled)
        onEnglishTranslationChange?(enabled)
        refreshDiagnosticState()
        if let captured, acceptingFrames, !captureSuspended, !paused, !modeTransitionInProgress {
            scheduleOCR(captured, mode: .realtime, roi: nil, origin: .userAction)
        }
    }

    func setTranslationDirection(_ direction: TranslationDirection) {
        guard translationDirection != direction else { return }
        translationDirection = direction
        bodyRetention.reset()
        imageOCRProcessor.reset()
        axPartialBaseline = nil
        yomiAlignment.clearRecognition()
        axRefreshSchedule = OCRRefreshSchedule()
        latestAXFrame = nil; latestAXTranslation = nil; latestAXRenderedFrame = nil
        direction.save()
        cancelPrefetch()
        cancelOCRWake()
        contentRevision += 1
        ocrTask?.cancel(); ocrTask = nil; ocrTaskRevision = nil
        delayedRefinementTask?.cancel(); delayedRefinementTask = nil
        lastRefinementEpoch = nil
        broker.setDirection(direction)
        mirror?.setTranslationDirection(direction)
        onTranslationDirectionChange?(direction)
        if let frame = latestCapturedFrame, acceptingFrames, !modeTransitionInProgress {
            lastRealtimeOCR = .now
            scheduleOCR(frame, mode: .realtime, roi: nil)
        }
    }

    func setProtectsNonSourceText(_ enabled: Bool) {
        guard protectsNonSourceText != enabled else { return }
        protectsNonSourceText = enabled
        bodyRetention.reset()
        imageOCRProcessor.reset()
        axPartialBaseline = nil
        yomiAlignment.clearRecognition()
        axRefreshSchedule = OCRRefreshSchedule()
        latestAXFrame = nil; latestAXTranslation = nil; latestAXRenderedFrame = nil
        TranslationTextProtection.save(enabled)
        cancelPrefetch()
        contentRevision += 1
        ocrTask?.cancel(); ocrTask = nil; ocrTaskRevision = nil
        delayedRefinementTask?.cancel(); delayedRefinementTask = nil
        lastRefinementEpoch = nil
        broker.setProtectsNonSourceText(enabled)
        mirror?.setProtectsNonSourceText(enabled)
        onNonSourceTextProtectionChange?(enabled)
        if let frame = latestCapturedFrame, acceptingFrames, !modeTransitionInProgress {
            lastRealtimeOCR = .now
            scheduleOCR(frame, mode: .realtime, roi: nil)
        }
    }

    func ocrProviderChanged() {
        for mode in [OCRMode.realtime, .refinement] {
            ocrSettings[mode] = OCRSettings.load(mode: mode)
        }
        partialRefreshSchedule = OCRRefreshSchedule()
        comparisonReference = nil
        scrollReference = nil
        partialSnapshot = nil
        comparisonDisabledKey = nil
        fullComparisonAfterFrame = nil
        capturePolicy = CapturePolicy.load()
        let captured = latestCapturedFrame
        invalidateCapturedContent()
        // Keep capture pixels (not OCR results) so a static paused session can
        // apply the selected provider on resume without waiting for a new frame.
        latestCapturedFrame = captured
        if let captured, acceptingFrames, !paused, !modeTransitionInProgress {
            if usesAXExtraction { scheduleAX(captured, origin: .userAction) }
            else if usesAutomaticHybrid { processMirrorFrame(captured) }
            else { scheduleOCR(captured, mode: .realtime, roi: nil) }
        }
    }

    func setOCRSettings(_ settings: OCRSettings, mode: OCRMode) {
        guard ocrSettings[mode] != settings else { return }
        ocrSettings[mode] = settings
        settings.save(mode: mode)
        if mode == .realtime, !usesAXExtraction {
            ocrProviderChanged()
        } else if mode == .realtime, usesAXExtraction {
            let captured = latestCapturedFrame
            invalidateCapturedContent()
            if let captured, acceptingFrames, !paused {
                scheduleAX(captured,origin:.userAction)
            }
        }
    }

    func setRefinementOCRPolicy(_ policy: RefinementOCRPolicy) {
        visionRefinementOCRPolicy = policy
        policy.save()
        delayedRefinementTask?.cancel()
        delayedRefinementTask = nil
        lastRefinementEpoch = nil
    }


    func setMirrorFollowsSelectionSize(_ enabled: Bool) {
        mirrorFollowsSelectionSize = enabled
        mirror?.setFollowSelectionSize(enabled)
        if enabled { mirror?.selectionSizeDidChange(selection.size) }
    }

    func setTargetApplicationTracking(_ enabled: Bool) {
        targetApplicationTracking = enabled
        TargetApplicationTracking.save(enabled)
        startWindowTrackingIfNeeded()
    }

    func refreshFontCorrection() {
        mirror?.refreshFontCorrection()
    }
    func setMirrorBackgroundOpacity(_ opacity: CGFloat) {
        MirrorBackgroundOpacity.save(opacity)
        mirror?.setBackgroundOpacity(opacity, notify: false)
    }
    func setOverlayControlBarOpacity(_ opacity: CGFloat) {
        overlaySettings.inactiveControlBarOpacity = OverlayControlBarOpacity.clamp(opacity)
        overlaySettings.save()
        mirror?.setOverlayPresentationSettings(overlaySettings)
        onOverlayPresentationChange?()
    }
    func setActiveOverlayControlBarOpacity(_ opacity: CGFloat) {
        overlaySettings.activeControlBarOpacity = OverlayControlBarActiveOpacity.clamp(opacity)
        overlaySettings.save()
        mirror?.setOverlayPresentationSettings(overlaySettings)
        onOverlayPresentationChange?()
    }
    func setOverlayIgnoresMouseEvents(_ enabled: Bool) {
        overlaySettings.ignoresMouseEvents = enabled
        overlaySettings.save()
        mirror?.setOverlayPresentationSettings(overlaySettings)
        onOverlayPresentationChange?()
    }

    func refreshShortcutToolTips() {
        mirror?.refreshShortcutToolTips()
    }
    func refreshLocalization() { mirror?.refreshLocalization() }
    func setDisplayMode(
        _ mode: TranslationDisplayMode,
        focusBehavior: DisplayModeFocusBehavior = .preserveKeyWindow
    ) {
        regionBorder?.setChromeVisible(mode == .mirror)
        guard displayMode != mode else { return }
        continuity = nil
        displayMode = mode
        mode.save()
        if mode == .mirror { setOverlayOriginalView(false) }
        mirror?.setDisplayMode(mode, focusBehavior: focusBehavior)
        updateWorkspaceVisibility()
        onDisplayModeChange?(mode)
    }

    func reloadDisplaySettings() {
        overlaySettings = OverlayPresentationSettings.load()
        mirror?.setOverlayPresentationSettings(overlaySettings)
        mirror?.setBackgroundOpacity(MirrorBackgroundOpacity.load(), notify: false)
        mirror?.refreshFontCorrection()
        regionBorder?.setOpacities(active: overlaySettings.regionBorderOpacity, inactive: overlaySettings.inactiveRegionBorderOpacity)
        onOverlayPresentationChange?()
    }

    func setOverlayOpacity(_ opacity: CGFloat) {
        let opacity = OverlayOpacity.clamp(opacity)
        overlaySettings.contentOpacity = opacity
        overlaySettings.save()
        if let mirror {
            mirror.setOverlayPresentationSettings(overlaySettings)
        }
        onOverlayPresentationChange?()
    }

    func setInactiveRegionBorderOpacity(_ opacity: CGFloat) {
        let opacity = RegionBorderInactiveOpacity.clamp(opacity)
        overlaySettings.inactiveRegionBorderOpacity = opacity
        overlaySettings.save()
        regionBorder?.setOpacities(active: overlaySettings.regionBorderOpacity, inactive: overlaySettings.inactiveRegionBorderOpacity)
        mirror?.setOverlayPresentationSettings(overlaySettings)
        onOverlayPresentationChange?()
    }

    func setRegionBorderOpacity(_ opacity: CGFloat) {
        overlaySettings.regionBorderOpacity = RegionBorderOpacity.clamp(opacity)
        overlaySettings.save()
        regionBorder?.setOpacities(active: overlaySettings.regionBorderOpacity, inactive: overlaySettings.inactiveRegionBorderOpacity)
        mirror?.setOverlayPresentationSettings(overlaySettings)
        onOverlayPresentationChange?()
    }
    func setMirrorAlwaysOnTop(_ enabled: Bool) { mirror?.setAlwaysOnTop(enabled) }
    func setDebugFeaturesEnabled(_ enabled: Bool) {
#if !LST_EXCLUDE_DEBUG_FEATURES
        if !enabled, RefreshTrace.shared.isRecording { RefreshTrace.shared.stop(reason:"debug_disabled"); return }
        if !enabled, RefreshTrace.shared.isFinishing { return }
#endif
        mirror?.setDebugFeaturesEnabled(enabled)
    }
    func setRefreshTracePresentation(title: String, url: URL?, recording: Bool, finishing: Bool) {
        mirror?.setRefreshTracePresentation(title:title, url:url, recording:recording, finishing:finishing)
    }

    func setCapturePolicy(_ policy: CapturePolicy) async {
        let previous = capturePolicy
        hybridOCR?.timing = .load()
        let nextRefinement = RefinementOCRPolicy.load()
        if visionRefinementOCRPolicy.delayMilliseconds != nextRefinement.delayMilliseconds {
            visionRefinementOCRPolicy = nextRefinement
            if delayedRefinementTask != nil, let frame = latestCapturedFrame, !paused, !usesAXExtraction {
                scheduleRefinementAfterDelay(frame, generation: generation, revision: contentRevision)
            }
        }
        if axIntervalWaiting {
            ocrTaskSequence &+= 1
            ocrTask?.cancel(); ocrTask = nil; ocrTaskRevision = nil
            axIntervalWaiting = false
            cancelProcessingStatus()
        }
        let partialChanged = axPartialSetting != AXPartialPreference.enabled() || axScrollSetting != AXScrollPreference.enabled()
        axScrollSetting = AXScrollPreference.enabled()
        axPartialSetting = AXPartialPreference.enabled()
        if partialChanged && usesAXExtraction {
            contentRevision += 1
            ocrTask?.cancel(); ocrTask = nil; ocrTaskRevision = nil
            axPartialBaseline = nil
            yomiAlignment.clearRecognition()
            axRefreshSchedule = OCRRefreshSchedule()
            cancelProcessingStatus()
        }
        cancelOCRWake()
        capturePolicy = policy
        if previous.sensitivity != policy.sensitivity {
            changes.resampleReference(policy.sensitivity)
            updateCaretExpiry()
            // ScreenCaptureKit can go quiet after an ignored edit. Recheck
            // that capture against the same accepted image at the new pitch.
            if let detectorReferenceID, let latestCapturedFrame,
               detectorReferenceID != latestCapturedFrame.id, latestFrame == nil {
                reconsiderLatestCapture()
            }
        }
        _ = processPendingAutomaticFrameIfPossible()
        if previous.axSettleInterval != policy.axSettleInterval ||
            previous.axRefreshIntervalMilliseconds != policy.axRefreshIntervalMilliseconds {
            axSettleTask?.cancel()
            axSettleTask = nil
            armAXSettle()
        }
        guard !captureSuspended else { return }
        do {
            try await capture.update(policy: policy)
        } catch {
            logger.error("Capture policy update failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func setRefreshMode(_ mode: RefreshMode) {
        diagnostics.event("refresh.change", ["mode":mode.rawValue])
        guard refreshMode != mode else { return }
        refreshMode = mode
        mode.save()
        if mode == .manual {
            if paused {
                paused = false
                mirror?.setPaused(false)
            }
            suspendAutomaticProcessing()
        }
        mirror?.setRefreshMode(mode)
        updateRegionBorderPresentation()
        if mode == .automatic, !paused {
            processLatestFrameImmediately(strategy: refinementOCRPolicy.automaticStrategy)
        }
    }

    func setPaused(_ value: Bool) {
        guard !overlayOriginalView else { return }
        diagnostics.event("pause.change", ["paused":String(value)])
        guard paused != value else { return }
        paused = value
        if value { suspendAutomaticProcessing() }
        mirror?.setPaused(value)
        updateRegionBorderPresentation()
        if !value, refreshMode == .automatic {
            processLatestFrameImmediately(strategy: refinementOCRPolicy.automaticStrategy)
        }
    }

    var currentRefreshMode: RefreshMode { refreshMode }
    var isPaused: Bool { paused }
    var isSessionActive: Bool { sessionState == .starting || sessionState == .running }
    var isMirrorAlwaysOnTop: Bool { MirrorAlwaysOnTop.load() }
    var isMirrorFollowsSelectionSize: Bool { mirrorFollowsSelectionSize }

    func copyAllText() { mirror?.copyAllText() }
    func copyImage() { mirror?.copyImage() }
    func saveImage() { mirror?.saveImage() }
    func showSearch() { mirror?.showSearch(selectQuery: true) }
    func showApplicationCapturePopup() { mirror?.showApplicationCapturePopup() }
    func isTranslationSessionKeyWindow(_ window: NSWindow?) -> Bool {
        guard sessionState == .running, selectionSuspension == nil else { return false }
        return (mirror?.ownsTranslationSessionWindow(window) ?? false)
            || (regionBorder?.ownsInteractionWindow(window) ?? false)
    }
    func performTranslationTextShortcut(_ character: String) -> Bool {
        mirror?.performTranslationTextShortcut(character) ?? false
    }
    func toggleSelectionMode() { _ = mirror?.toggleSelectionMode() }
    func toggleOverlayIgnoresMouseEvents() {
        let enabled = !overlaySettings.ignoresMouseEvents
        setOverlayIgnoresMouseEvents(enabled)
    }
    func toggleModeSpecificDisplayControl() {
        switch displayMode {
        case .mirror:
            let enabled = !isMirrorAlwaysOnTop
            setMirrorAlwaysOnTop(enabled)
            MirrorAlwaysOnTop.save(enabled)
        case .overlay:
            toggleOverlayIgnoresMouseEvents()
        }
    }
    func toggleOCRDebugOverlay() { mirror?.toggleOCRDebugOverlay() }
    func scaleMirrorContent(by factor: CGFloat) { mirror?.scaleContent(by: factor) }
    func restoreMirrorContentSize() { mirror?.restoreOriginalSize() }
    func fitMirrorWindowToContent() { mirror?.fitWindowToDisplayedContent() }
    func toggleMirrorDocking(_ state: MirrorDockingState) {
        mirror?.performDockingShortcut(state)
    }

    private func updateRegionBorderPresentation() {
        let state: RegionBorderController.PresentationState
        if overlayOriginalView {
            state = .originalView
        } else if refreshMode == .manual {
            state = .manual
        } else {
            state = paused ? .automaticPaused : .automatic
        }
        regionBorder?.setPresentationState(state)
        // The drag-time dock preview shares the border color so it reads as
        // part of the same selection UI.
        mirror?.setDockPreviewColor(regionPresentationColor(for: state))
    }

    @discardableResult
    func translateImmediately() -> Bool {
        guard selectedScreen != nil else { return false }
        return processLatestFrameImmediately(strategy: refinementOCRPolicy.manualStrategy)
    }

    func activateMirrorWindow() {
        mirror?.activateFromGlobalHotKey()
    }

    @discardableResult
    private func processLatestFrameImmediately(strategy: OCRExecutionStrategy) -> Bool {
        guard !captureSuspended, let frame = latestCapturedFrame, ocrTask == nil else { return false }
        hybridOCR?.cancelAutomaticRequests()
        hybridTarget = nil
        cancelOCRWake()
        comparisonTask?.cancel(); comparisonTask = nil; comparisonSequence &+= 1
        latestFrame = nil
        pendingAutomaticFrame.clear()
        resetDetection()
        var explicit = frame
        _ = prepareFrame(&explicit)
        PresentationTrace.shared.record("manual.request", [
            "frame": frame.id, "epoch": stabilityEpoch
        ])
        delayedRefinementTask?.cancel()
        delayedRefinementTask = nil
        lastRealtimeOCR = .now
        scheduleOCR(
            usesAXExtraction ? explicit : frame, mode: initialOCRMode(for: strategy), roi: nil,
            followWithRefinement: strategy == .realtimeThenRefinement,
            origin: .userAction
        )
        return true
    }

    private func recordDebugCaptureText(
        frameID: UInt64,
        mode: OCRMode,
        recognizedLines: [RecognizedLine],
        translatableLines: [RecognizedLine],
        translations: [TranslationResult]
    ) {
        guard let debugCaptureTranscript else { return }
        let translationByID = Dictionary(uniqueKeysWithValues: translations.map {
            ($0.line.id, $0.translated)
        })
        let translatableIDs = Set(translatableLines.map(\.id))
        let records = recognizedLines.map { line -> DebugCaptureTranscriptLine in
            let translatedText = translationByID[line.id]
            let status: DebugCaptureTranscriptLine.TranslationStatus
            if translatedText != nil {
                status = .translated
            } else if translatableIDs.contains(line.id) {
                status = .translationFailed
            } else {
                status = .notSourceLanguage
            }
            let rect = line.normalizedRect
            return DebugCaptureTranscriptLine(
                id: line.id.uuidString,
                sourceText: line.sourceText,
                translatedText: translatedText,
                translationStatus: status,
                confidence: Double(line.confidence),
                rect: [Double(rect.minX), Double(rect.minY), Double(rect.width), Double(rect.height)]
            )
        }
        debugCaptureTranscript.record(frameID: frameID, mode: mode, lines: records)
    }

#if !LST_EXCLUDE_DEBUG_FEATURES
    /// Measurement must not run code-signing queries or collect AX state on every poll.
    var diagnosticEventsForMeasurement: [DiagnosticEvent] { diagnostics.events }
#endif

    func diagnosticSnapshot() -> DiagnosticSnapshot {
        refreshDiagnosticState()
        // A stopped tracking task may never sample the target again. Keep the
        // export-time check separate from the observation that led to the wait.
        var current = WindowTrackingObservation()
        if let app = captureTarget.application,
           waitingForTargetWindow || captureSuspended || (createsOutputWindow && trackingBadgeReason != nil) {
            current = trackingProbe.corroborate(app, process: trackingProbe.process(app.processID))
        }
        diagnostics.update(["snapshotProcess": current.process.rawValue,
                            "snapshotPIDCheck": current.pid.rawValue,
                            "snapshotWindow": current.window.rawValue])
        diagnostics.event("ax.inflight",frame:diagnostics.current,ax.performanceProgress())
        var code:SecCode?
        if SecCodeCopySelf([], &code)==errSecSuccess,let code {
            var info:CFDictionary?
            var staticCode:SecStaticCode?
            if SecCodeCopyStaticCode(code,[],&staticCode)==errSecSuccess,let staticCode,SecCodeCopySigningInformation(staticCode,SecCSFlags(rawValue:kSecCSSigningInformation),&info)==errSecSuccess,let fields=info as? [String:Any] {
                diagnostics.update(["signingIdentifier":fields[kSecCodeInfoIdentifier as String] as? String ?? "unknown","signingTeam":fields[kSecCodeInfoTeamIdentifier as String] as? String ?? "unknown"])
                if let digest=fields[kSecCodeInfoUnique as String] as? Data { diagnostics.update(["codeDirectoryHash":digest.map { String(format:"%02x",$0) }.joined()]) }
            }
        }
        return diagnostics.snapshot()
    }
#if !LST_EXCLUDE_DEBUG_FEATURES
    var hasActiveRefreshTraceSession: Bool { acceptingFrames && !selection.isEmpty }
    func seedRefreshTrace() {
        let snapshot = diagnostics.snapshot()
        for frame in snapshot.frames {
            guard let image = frame.images["source.png"] else { continue }
            RefreshTrace.shared.register(id:frame.id,frame:frame.frameID,session:frame.session,generation:frame.generation,task:frame.task,source:image,active:false)
        }
    }
    func refreshTraceSettings() -> [String:String] {
        refreshDiagnosticState()
        var fields = diagnostics.state
        fields["ocrPartialEnabled"] = String(OCRPartialPreference.enabled())
        fields["ocrScrollEnabled"] = String(OCRScrollPreference.enabled())
        fields["ocrProvider"] = selectedOCRName
        fields["ocrPartialInterval"] = String(OCRProfile.active().partial())
        fields["axCoordinateCorrection"] = String(AXCoordinateCorrection.load())
        return fields
    }
#endif
    func exportDiagnostics() {
        DiagnosticExportController.shared.present(diagnosticSnapshot())
    }
    private func refreshDiagnosticState() {
        var state: [String:String] = [
            "ocrProvider": selectedOCRName,
            "appVersion":Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            "build":Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown",
            "sourceRevision":Bundle.main.infoDictionary?["RearviewSourceRevision"] as? String ?? "unknown",
            "buildDate":Bundle.main.infoDictionary?["RearviewBuildDate"] as? String ?? "unknown",
            "bundleID":Bundle.main.bundleIdentifier ?? "unknown",
            "os":ProcessInfo.processInfo.operatingSystemVersionString,
            "architecture":Self.diagnosticArchitecture,
            "requestedMode":textExtractionMode == .ax ? "ax":"ocr", "effectiveMode":usesAXExtraction ? "ax":"ocr",
            "accessibilityTrusted":String(AXIsProcessTrusted()), "screenCapturePreflight":String(CGPreflightScreenCaptureAccess()),
            "includesEnglish":String(includesEnglish),"translationDirection":translationDirection.rawValue,"protectsNonSourceText":String(protectsNonSourceText),
            "task":String(ocrTaskSequence),
            "paused":String(paused),"refreshMode":refreshMode.rawValue,"displayMode":displayMode.rawValue,
            "createsOutputWindow":String(createsOutputWindow),"mirrorWindowExists":String(mirror != nil),"mirrorWindowVisible":String(mirror?.isVisible ?? false),"mirrorWindowFrame":String(describing:mirror?.frame),
            "updateStyle":String(describing:mirrorUpdateStyle),"workInFlight":String(ocrTask != nil),
            "targetBundleID":captureTarget.application?.bundleIdentifier ?? "all",
            "changeSensitivity":capturePolicy.sensitivity.rawValue,
            "motionSearch":MotionSearch.selected.rawValue,
            "captureFPS":String(capturePolicy.targetFPS),"ocrIntervalMilliseconds":String(capturePolicy.realtimeOCRIntervalMilliseconds),
            "axIntervalMilliseconds":String(capturePolicy.axRefreshIntervalMilliseconds),
            "axPartialEnabled":String(AXPartialPreference.enabled()),
            "axScrollUpdatesEnabled":String(AXScrollPreference.enabled()),
            "axPartialIntervalMilliseconds":String(AXPartialPreference.interval()),
            "axSettleMilliseconds":String(capturePolicy.axSettleMilliseconds),
            "refinement":String(describing:refinementOCRPolicy),"selection":String(describing:selection),
            "screenFrame":String(describing:selectedScreen?.frame),"screenScale":String(describing:selectedScreen?.backingScaleFactor),
            "overlaySettings":String(describing:overlaySettings),"tracking":String(targetApplicationTracking),
            "ocrRealtime":String(describing:ocrSettings[.realtime]),"ocrRefinement":String(describing:ocrSettings[.refinement])]
        if let timing = startupTiming, let data = try? JSONEncoder().encode(timing) {
            state["startupTiming"] = String(data: data, encoding: .utf8)
        }
        if let timing = selectionTiming, let data = try? JSONEncoder().encode(timing) {
            state["selectionTiming"] = String(data: data, encoding: .utf8)
        }
        state.merge(trackingState) { _, current in current }
        if let broker=broker as? TranslationBroker {
            state["translationSessionReady"]=String(broker.isReadyForTranslation)
            state["translationPreparationFailed"]=String(broker.preparationError != nil)
            if let error=broker.preparationError { diagnostics.update([:],content:["translationPreparationError":error]) }
        }
        if let app=captureTarget.application,let process=NSRunningApplication(processIdentifier:app.processID),let url=process.bundleURL {
            state["targetVersion"]=Bundle(url:url)?.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        }
        diagnostics.update(state,content:["appPath":Bundle.main.bundlePath])
    }
    private static var diagnosticArchitecture:String {
#if arch(arm64)
        "arm64"
#else
        "x86_64"
#endif
    }
    private func beginDiagnosticFrame(_ frame: FrameEnvelope, task: UInt64, origin: MirrorStatusOrigin,
                                      settled: Bool = false, refinement: Bool = false) -> UUID? {
        diagnostics.update(["generation":String(generation),"revision":String(contentRevision),"task":String(task)])
        let id=diagnostics.startFrame(image:frame.image,frameID:frame.id,receivedAt:frame.receivedAt,generation:generation,revision:contentRevision,task:task,mode:usesAXExtraction ? "ax":"ocr")
        if diagnostics.enabled {
            let trigger = settled ? "ax_settle" : refinement ? "refinement" : origin == .userAction ? "user" :
                usesAutomaticHybrid ? "hybrid_confirmation" : "automatic"
            diagnostics.event("refresh.request", frame: id, [
                "frameID": String(frame.id), "trigger": trigger, "style": mirrorUpdateStyle.rawValue,
                "mode": usesAXExtraction ? "ax" : "ocr", "provider": selectedOCRName
            ])
        }
        diagnostics.mark("frame.geometry",id:id,["selection":String(describing:selection),"screenFrame":String(describing:selectedScreen?.frame),"screenScale":String(describing:selectedScreen?.backingScaleFactor),"targetBundleID":captureTarget.application?.bundleIdentifier ?? "all","targetProcessID":String(captureTarget.application?.processID ?? 0),"targetWindowID":String(captureTarget.application?.anchorWindowID ?? 0)])
        return id
    }
    private func recordAXAccessDiagnostic(_ access:AXCollectionDiagnostics?,requestID:UUID,id:UUID?) {
        guard let access else { diagnostics.omit("ax-access:provider_unavailable",to:id);return }
        // A cancelled traversal may finish after a newer one was queued. Never attach that newer traversal's diagnostics.
        guard access.fields["requestID"] == nil || access.fields["requestID"] == requestID.uuidString else {
            diagnostics.omit("ax-access:superseded_request",to:id);return
        }
        diagnostics.add("ax-access.json",document:.init(access,estimatedBytes:16384),to:id)
        // Structural timing survives payload eviction and stale-result discard.
        if diagnostics.matches(id) { diagnostics.mark("ax.access",id:id,access.fields.mapKeysWithAXPrefix()) }
        else { diagnostics.event("ax.access",frame:id,access.fields.mapKeysWithAXPrefix()) }
        if let failures=access.lineFailures {
            var fields=failures.aggregates.mapValues(String.init)
            fields.merge(["requestID":requestID.uuidString,"schemaVersion":String(failures.schemaVersion),
                "finalAttempt":String(failures.finalAttempt),"total":String(failures.total),"omitted":String(failures.omitted)]) { _,new in new }
            diagnostics.event("ax.line_failures",frame:id,fields)
            for (index,sample) in failures.samples.enumerated() {
                var fields=sample
                fields["requestID"]=requestID.uuidString;fields["sample"]=String(index)
                diagnostics.event("ax.line_failure",frame:id,fields)
            }
        }
        diagnostics.event("ax.api_results",frame:id,access.queryResults.reduce(into:[:]) { $0[$1.key.replacingOccurrences(of:":",with:".").replacingOccurrences(of:"-",with:"Negative")] = String($1.value) })
    }
    private func recordAXDiagnostic(_ result:AXExtractionSnapshot,id:UUID?) {
        for (name,data) in [("ax-nodes.json",result.nodes),("ax-selected.json",result.selected),("ax-paragraphs.json",result.paragraphs),("ax-metadata.json",result.metadata)] {
            diagnostics.add(name,document:.init(data:data),to:id)
        }
        if let metadata=(try? JSONSerialization.jsonObject(with:result.metadata)) as? [String:Any] {
            var counts:[String:String]=[:]
            for key in ["totalAXCalls","rangeCalls","rangeElapsed","rangeLimitReached","truncated","elapsed","initializationSeconds","windowMappingSeconds","traversalSeconds","visibleSearchElapsed","colorQuerySeconds","codeRangeSeconds","documentSurfaceSeconds","popupOcclusionSeconds","prefetchAXWaitSeconds","activationObservationDelaySeconds","treeVisitedNodes","treePrunedBranches"] {
                if let value=metadata[key] as? NSNumber { counts[key]=value.stringValue }
            }
            if let partial=metadata["partialCollection"] as? [String:Any] {
                diagnostics.mark("ax.partial.collection",id:id,partial.mapValues { String(describing:$0) })
            }
            diagnostics.mark("ax.counts",id:id,counts)
            var reasons: [String:Int] = [:]
            for paragraph in result.paragraphUnits where paragraph.lineRangeStatus != "complete_unverified" {
                reasons[paragraph.lineRangeStatus ?? "unavailable", default:0] += 1
            }
            for p in result.paragraphUnits {
                for part in p.inlineContent ?? [] where part.kind == "text" && part.lineRangeStatus != "complete_unverified" && part.lineRangeStatus != "nonrendering_text" {
                    reasons[part.lineRangeStatus ?? "unavailable",default:0] += 1
                }
            }
            counts["incompleteParagraphs"] = String(result.paragraphUnits.filter { $0.lineRangeStatus != "complete_unverified" }.count)
            counts["lines"] = String(result.paragraphUnits.reduce(0){$0+$1.lineRanges.count})
            counts["readinessAttempts"] = String((metadata["activationReadinessAttempts"] as? [Any])?.count ?? 0)
            let rawParagraphs = (try? JSONSerialization.jsonObject(with:result.paragraphs)) as? [String:Any]
            let codePartial = (rawParagraphs?["units"] as? [[String:Any]] ?? []).filter { p in
                (p["codeSegments"] as? [[String:Any]] ?? []).contains { $0["status"] as? String == "partial" }
            }.count
            reasons["code_partial"] = codePartial
            if (metadata["activationReadinessReasons"] as? [String] ?? []).contains("document_webarea_unavailable") { reasons["document_webarea_unavailable"] = 1 }
            for (key,value) in metadata["collectionStopReasons"] as? [String:Int] ?? [:] { reasons[key,default:0] += value }
            for key in ["truncated","rangeLimitReached"] where (metadata[key] as? Bool) == true { reasons[key,default:0] += 1 }
            diagnostics.event("ax.work_counts",frame:id,counts)
            diagnostics.event("ax.incomplete_reasons", frame:id, reasons.mapValues(String.init))
        }
        diagnostics.mark("ax.extracted",id:id,["nodes":String(result.observations.count),"paragraphs":String(result.paragraphUnits.count),"status":result.status.rawValue])
    }
    private func recordAXTranslationDiagnostic(_ value:AXTranslatedFrame,id:UUID?) {
        let estimate=value.entries.reduce(0) { $0+$1.source.utf8.count*12+4096 }
        diagnostics.add("ax-translations.json",document:.init(value.entries,estimatedBytes:estimate),to:id)
        diagnostics.add("image-ocr.json",document:.init(value.imageOCR.diagnostics,estimatedBytes:estimate),to:id)
        if let reuse=value.bodyReuseDiagnostic { diagnostics.add("body-reuse.json",document:.init(reuse,estimatedBytes:4096),to:id) }
        if let retained=value.retainedBody {
            diagnostics.recordReference(frameID: retained.body.frame.frameID, to: id)
            recordRetainedDiagnostic(retained,id:id)
        }
    }
    private func recordRetainedDiagnostic(_ value:AXBodyReuse,id:UUID?) {
        let snapshot=value.body.frame.snapshot
        for (name,data) in [("retained-nodes.json",snapshot.nodes),("retained-selected.json",snapshot.selected),("retained-paragraphs.json",snapshot.paragraphs),("retained-metadata.json",snapshot.metadata)] {
            diagnostics.add(name,document:.init(data:data),to:id)
        }
        diagnostics.image("retained-source.png",value.body.frame.image,to:id)
        if let aligned = value.body.frame.renderingSnapshot {
            diagnostics.add("retained-aligned-paragraphs.json",document:.init(data:aligned.paragraphs),to:id)
        }
        diagnostics.add("retained-translations.json",document:.init(value.body.entries,estimatedBytes:value.body.entries.count*8192),to:id)
        diagnostics.add("retained-regions.json",document:.init(value.regions,estimatedBytes:value.regions.count*128),to:id)
        diagnostics.add("retained-panels.json",document:.init(value.panels,estimatedBytes:value.panels.count*128),to:id)
    }
    private func recordOCRDiagnostic(_ batch:OCRService.RecognitionBatch,mode:OCRMode,roi:CGRect?,purpose:OCRDiagnosticPurpose,id:UUID?,seconds:Double) {
        let estimate=batch.lines.reduce(0) { $0+$1.sourceText.utf8.count*4+4096 }+batch.confidenceRejected.count*2048
        diagnostics.add("ocr-\(mode.rawValue)-\(purpose.rawValue).json",document:.init(DiagnosticOCRBatch(batch,mode:mode,roi:roi,direction:translationDirection),estimatedBytes:estimate),to:id)
        diagnostics.mark("ocr.finished",id:id,["ocrMode":mode.rawValue,"raw":String(batch.rawObservationCount),"accepted":String(batch.lines.count),"missingCandidate":String(batch.missingCandidateCount),"confidenceRejected":String(batch.confidenceRejected.count),"seconds":String(seconds)])
    }

    private func display(_ original: MirrorFrame, previewCapture: AXPreviewCapture? = nil,
                         ocrPresentation: OCRPreviewResult? = nil) {
        updateWorkspaceVisibility()
        guard !captureSuspended, selectionSuspension == nil else { return }
        if startupTiming?.firstResultAt == nil {
            startupTiming?.firstResultAt = DispatchTime.now().uptimeNanoseconds
            diagnostics.event("session.firstResult")
        }
        var frame=original
        if previewCapture != nil || ocrPresentation != nil {
            // An explicit refresh or a new presenter can supply the first
            // visible baseline before another stream change is admitted.
            if continuity == nil, usesTranslationContinuity { continuity = TranslationContinuity() }
            if frame.axPreview?.moved ?? 0 > 0 { continuity?.clear(frame.frameID, reason: "scroll") }
            frame.continuity = continuity
        }
        if let ocrPresentation, diagnostics.enabled {
            let fields = ["frameID": String(frame.frameID), "moved": String(ocrPresentation.moved),
                          "carried": String(ocrPresentation.carried),
                          "confirmed": String(ocrPresentation.hasCompleteMatch),
                          "yomi": String(frame.translatedItems.filter { $0.isTranslated && $0.ocrProvider == .yomi }.count)]
            frame.onOCRDraw = { [weak diagnostics] painted, held in
                diagnostics?.event("ocr.preview.drawn", fields.merging(
                    ["painted": String(painted), "held": String(held)]) { _, value in value })
            }
        }
        if let preview = frame.axPreview, preview.canonicalFrameID == nil, let capture = previewCapture {
            if diagnostics.enabled {
                let fields = ["frameID": String(capture.id), "receivedAt": String(capture.receivedAt),
                              "carried": String(preview.carried), "moved": String(preview.moved),
                              "painted": String(frame.axPaintCount)]
                diagnostics.event("ax.preview.submitted", fields)
                diagnostics.update(["axPreviewActive": "true", "axPreviewCaptureID": String(capture.id)])
                frame.axPreview?.onDraw = { [weak diagnostics] held in
                    diagnostics?.event("ax.preview.drawn", fields.merging(["held": String(held)]) { _, value in value })
                }
            }
        } else if ocrPresentation == nil || ocrPresentation?.canonicalID != nil {
            // The stream may issue another ID for identical pixels while
            // translating. Preserve the real job and diagnostic assets.
            let sourceID = ocrPresentation?.canonicalID ?? frame.axPreview?.canonicalFrameID ?? frame.frameID
            if previewCapture != nil { diagnostics.update(["axPreviewActive": "false"]) }
            let id=diagnostics.find(frameID:sourceID,generation:generation,revision:contentRevision)
            if let id { frame.diagnosticContext=DiagnosticFrameContext(diagnostics,id:id) }
            diagnostics.submitted(frame,id:id)
        }
        mirror?.display(frame)
        outputSink?.display(frame)
    }

    private func showProcessingStatus(
        _ status: MirrorProcessingStatus, frameID: UInt64,
        origin: MirrorStatusOrigin = .automatic
    ) {
        guard selectionSuspension == nil else { return }
        diagnostics.update(["processingStatus":String(describing:status)])
        var performanceStatus: [String:String] = ["frameID":String(frameID)]
        switch status {
        case .preparing: performanceStatus["phase"] = "preparing"
        case .recognizing: performanceStatus["phase"] = "recognizing"
        case let .translating(completed,total): performanceStatus = ["phase":"translating","completed":String(completed),"total":String(total),"frameID":String(frameID)]
        case .prefetching: performanceStatus["phase"] = "prefetch"
        case .completed, .axCompleted: performanceStatus["phase"] = "completed"
        case .failure: performanceStatus["phase"] = "failed"
        }
        diagnostics.event("processing.phase",frame:diagnostics.find(frameID:frameID,generation:generation,revision:contentRevision),performanceStatus)
        diagnostics.event("processing.status",frame:diagnostics.find(frameID:frameID,generation:generation,revision:contentRevision),["status":String(describing:status),"frameID":String(frameID)])
        mirror?.showProcessingStatus(status, frameID: frameID, origin: origin)
        outputSink?.showProcessingStatus(status, frameID: frameID)
    }

    private func cancelProcessingStatus() {
        diagnostics.update(["processingStatus":"cancelled"])
        diagnostics.event("processing.cancel")
        mirror?.cancelProcessingStatus()
        outputSink?.cancelProcessingStatus()
    }

    private func initialOCRMode(for strategy: OCRExecutionStrategy) -> OCRMode {
        strategy == .refinementImmediately ? .refinement : .realtime
    }

    private func suspendAutomaticProcessing() {
        resetDetection()
        cancelOCRWake()
        comparisonTask?.cancel(); comparisonTask = nil; comparisonSequence &+= 1
        clearAXSettle()
        bodyRetention.reset()
        imageOCRProcessor.reset()
        axPartialBaseline = nil
        yomiAlignment.clearRecognition()
        axRefreshSchedule = OCRRefreshSchedule()
        latestAXFrame = nil
        latestAXTranslation = nil; latestAXRenderedFrame = nil
        cancelPrefetch()
        contentRevision += 1
        ocrTask?.cancel()
        ocrTask = nil
        ocrTaskRevision = nil
        delayedRefinementTask?.cancel()
        delayedRefinementTask = nil
        latestFrame = nil
        pendingAutomaticFrame.clear()
        processingFrames = false
        cancelProcessingStatus()
    }

    private func createOutputWindow() {
        guard let selectedScreen else { return }
        if regionBorder == nil {
            let border = RegionBorderController(
                selection: selection, screen: selectedScreen,
                opacity: overlaySettings.regionBorderOpacity, initiallyActive: false
            )
            regionBorder = border
        }
        if let border = regionBorder {
            border.setScreen(selectedScreen)
            border.setSelection(selection)
            border.setOpacities(active: overlaySettings.regionBorderOpacity, inactive: overlaySettings.inactiveRegionBorderOpacity)
            border.setSessionActive(true)
            border.setWorkspaceVisible(!outsideActiveSpace)
            border.onChange = { [weak self] rect, screen, change, finished in
                guard let self else { return }
                self.handleInteractiveSelectionChange(
                    rect: rect, screen: screen, change: change,
                    finished: finished, synchronizeBorder: false
                )
            }
            // The border's end-translation button ends the session exactly
            // like the control bar's close button: the mirror window close
            // flow (or a direct stop when the window is gone) tears down the
            // whole session.
            border.onEndTranslation = { [weak self] in
                guard let self else { return }
                if let mirror = self.mirror {
                    mirror.close()
                } else {
                    Task { @MainActor [weak self] in await self?.stop() }
                }
            }
            regionBorder = border
            border.setChromeVisible(displayMode == .mirror)
            updateRegionBorderPresentation()
        }
        let window = reusableMirror ?? TranslationMirrorWindow(
            selection: selection,
            screen: selectedScreen,
            backgroundOpacity: MirrorBackgroundOpacity.load(),
            displayMode: displayMode,
            overlaySettings: overlaySettings,
            initialDockingState: mirrorDockingState, initiallyVisible: false
        )
        reusableMirror = window
        window.prepareForSession(selection: selection, screen: selectedScreen,
            displayMode: displayMode, overlaySettings: overlaySettings, docking: mirrorDockingState)
        window.onBackgroundOpacityChange = { opacity in
            MirrorBackgroundOpacity.save(opacity)
        }
        window.onOverlayPresentationChange = { [weak self] settings in
            guard let self else { return }
            let previous = self.overlaySettings
            self.overlaySettings = settings.normalized()
            self.overlaySettings.save()
            self.regionBorder?.setOpacities(active: self.overlaySettings.regionBorderOpacity, inactive: self.overlaySettings.inactiveRegionBorderOpacity)
            if previous != self.overlaySettings { self.onOverlayPresentationChange?() }
        }
        window.onDisplayModeChange = { [weak self] mode in
            guard let self else { return }
            self.displayMode = mode
            if mode == .mirror { self.setOverlayOriginalView(false) }
            self.regionBorder?.setChromeVisible(mode == .mirror)
            self.updateWorkspaceVisibility()
            mode.save()
            self.onDisplayModeChange?(mode)
        }
        window.onTranslationDirectionChange = { [weak self] direction in
            self?.setTranslationDirection(direction)
        }
        window.onEnglishTranslationChange = { [weak self] enabled in self?.setIncludesEnglish(enabled) }
        window.onNonSourceTextProtectionChange = { [weak self] enabled in
            self?.setProtectsNonSourceText(enabled)
        }
        window.onUserClose = { [weak self] in
            Task { @MainActor [weak self] in await self?.stop() }
        }
        window.onFollowSelectionSizeChange = { [weak self] enabled in
            MirrorFollowsSelectionSize.save(enabled)
            self?.setMirrorFollowsSelectionSize(enabled)
        }
        window.onDockingStateChange = { [weak self] state in
            guard let self else { return }
            self.mirrorDockingState = state
            state.save()
            self.regionBorder?.setMirrorDocking(state, seamFrame: self.mirror?.dockingSeamFrame)
        }
        window.onDockingGeometryChange = { [weak self] state, seamFrame in
            self?.regionBorder?.setMirrorDocking(state, seamFrame: seamFrame)
        }
        window.onApplicationCaptureChange = { [weak self] application in
            Task { @MainActor [weak self] in await self?.setApplicationCapture(application) }
        }
        window.onApplicationListRequest = { [weak self] in
            Task { @MainActor [weak self] in await self?.refreshApplicationList() }
        }
        window.onRefreshModeChange = { [weak self] mode in self?.setRefreshMode(mode) }
        window.onOriginalViewToggle = { [weak self] in self?.toggleOverlayOriginalView() }
        window.onPauseChange = { [weak self] paused in self?.setPaused(paused) }
        window.onImmediateTranslation = { [weak self] in self?.translateImmediately() }
        window.onExtractionModeToggle = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                await self.setTextExtractionMode(self.textExtractionMode == .ax ? .ocr : .ax)
            }
        }
        window.setExtractionMode(textExtractionMode)
        window.setIncludesEnglish(includesEnglish)
        window.setTranslationDirection(translationDirection)
        window.setProtectsNonSourceText(protectsNonSourceText)
        window.onOverlaySelectionDrag = { [weak self] rect, screen, change, finished in
            guard let self else { return }
            self.handleInteractiveSelectionChange(
                rect: rect, screen: screen, change: change,
                finished: finished, synchronizeBorder: true
            )
        }
        window.onOverlayControlBarGeometryChange = { [weak self] frame, docking in
            self?.regionBorder?.setOverlayControlBarFrame(frame, docking: docking)
        }
        window.onOpenSettings = { [weak self] in self?.onOpenSettings?() }
        window.onTextSelectionBegin = { [weak self] in
            guard self?.refreshMode == .automatic else { return }
            self?.setPaused(true)
        }
        window.setFollowSelectionSize(mirrorFollowsSelectionSize)
        window.setRefreshMode(refreshMode)
        window.setPaused(paused)
        updateTargetControl(window)
        mirror = window
        window.setOverlayWorkspaceVisible(!outsideActiveSpace)
        let request = startupTiming?.request
        window.onFirstSessionDraw = { [weak self] in
            guard let self, self.startupTiming?.request == request else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            self.startupTiming?.firstDrawAt = now
            if let timing = self.startupTiming {
                self.diagnostics.event("session.window.firstDraw", [
                    "elapsedMilliseconds": String(Double(now - timing.requestedAt) / 1_000_000)
                ])
            }
        }
        window.presentSession()
        // The window is created after the border's initial presentation
        // update, so push the current border color onto it now.
        updateRegionBorderPresentation()
        let requestedDockingState = mirrorDockingState
        mirrorDockingState = window.currentDockingState
        if mirrorDockingState == requestedDockingState { mirrorDockingState.save() }
        regionBorder?.setMirrorDocking(mirrorDockingState, seamFrame: window.dockingSeamFrame)
    }

    func handleInteractiveSelectionChange(
        rect: CGRect, screen: NSScreen, change: RegionBorderController.Change,
        finished: Bool, synchronizeBorder: Bool
    ) {
        guard selectionSuspension == nil, sessionState == .running,
              !outsideActiveSpace, accessibilityPermissionAvailable else { return }
        if !selectionInteractionActive {
            guard !finished || rect != selection || screen != selectedScreen else { return }
            selectionInteractionActive = true
            windowTrackingTask?.cancel()
            windowTrackingTask = nil
            selectionUpdateTask?.cancel()
            // The mirror transforms its last rendered image locally. Retire
            // work for the old region once, before publishing any drag geometry.
            invalidateCapturedContent()
        }
        selection = rect
        selectedScreen = screen
        regionBorder?.setScreen(screen)
        if synchronizeBorder { regionBorder?.setSelection(rect) }
        switch change {
        case let .move(delta):
            mirror?.selectionDidMove(delta)
        case let .resize(edge):
            mirror?.selectionSizeDidChange(
                rect.size, resizing: edge,
                followsSelectionSize: mirrorFollowsSelectionSize
            )
        }
        mirror?.setSelectionFrame(rect)
        guard finished else { return }
        // Close the gap between mouse-up and the serialized capture update.
        acceptingFrames = false
        finishSelectionInteraction()
        scheduleSelectionUpdate(rect, screen: screen, reevaluateTarget: false)
    }

    // Disabling or hiding the border can discard the drag's mouse-up event.
    private func finishSelectionInteraction() {
        guard selectionInteractionActive else { return }
        selectionInteractionActive = false
        mirror?.finishSelectionTransform()
    }

    private func scheduleSelectionUpdate(
        _ rect: CGRect, screen: NSScreen, reevaluateTarget: Bool
    ) {
        let previousTask = selectionUpdateTask
        selectionUpdateTask = Task { @MainActor [weak self] in
            _ = await previousTask?.result
            guard !Task.isCancelled else { return }
            await self?.applySelection(
                rect, screen: screen, reevaluateTarget: reevaluateTarget,
                finishingInteraction: true
            )
        }
    }

    func applySelection(
        _ rect: CGRect, screen: NSScreen? = nil, reevaluateTarget: Bool,
        trackingGeneration: Int? = nil, trackingRevision: Int? = nil,
        finishingInteraction: Bool = false
    ) async {
        guard let selectedScreen = screen ?? selectedScreen else { return }
        guard trackingGeneration == nil || trackingGeneration == generation else { return }
        guard trackingRevision == nil || trackingRevision == contentRevision else { return }
        let previousSelection = selection
        let previousScreen = self.selectedScreen
        self.selectedScreen = selectedScreen
        selection = rect
        if !finishingInteraction { invalidateCapturedContent() }
        let activeRevision = contentRevision
        let epoch = captureEpoch
        acceptingFrames = false
        do {
            if !captureSuspended {
                try await capture.updateRegion(
                    selection: rect, screenFrame: selectedScreen.frame,
                    backingScale: selectedScreen.backingScaleFactor,
                    displayID: Self.displayID(for: selectedScreen)
                )
            }
        } catch {
            guard !Task.isCancelled, captureEpoch == epoch else { return }
            logger.error("Capture region update failed: \(error.localizedDescription, privacy: .public)")
            let ownsState = trackingGeneration == nil
                || (generation == trackingGeneration && contentRevision == activeRevision)
            if ownsState {
                self.selectedScreen = previousScreen
                selection = previousSelection
                regionBorder?.setScreen(previousScreen ?? selectedScreen)
                regionBorder?.setSelection(previousSelection)
                mirror?.setSelectionFrame(previousSelection)
            }
            acceptingFrames = true
            return
        }
        guard !Task.isCancelled, captureEpoch == epoch else { return }
        guard generation == (trackingGeneration ?? generation),
              trackingRevision == nil || activeRevision == contentRevision else {
            acceptingFrames = true
            return
        }
        regionBorder?.setScreen(selectedScreen)
        regionBorder?.setSelection(rect)
        if previousSelection.size != rect.size {
            if trackingGeneration != nil { mirror?.trackedSelectionWillResize() }
            mirror?.selectionSizeDidChange(rect.size, followsSelectionSize: mirrorFollowsSelectionSize)
        }
        mirror?.setSelectionFrame(rect)
        acceptingFrames = !captureSuspended
        if finishingInteraction, case .application = captureTarget, !selectionInteractionActive {
            startWindowTrackingIfNeeded()
        }
    }

    func setApplicationCapture(_ application: CaptureApplication?) async {
        diagnostics.event("target.change", ["target":application?.bundleIdentifier ?? "all"])
        guard let selectedScreen else { return }
        let target = application.map(CaptureTarget.application) ?? .allContent
        guard target != captureTarget else { updateTargetControl(); return }
        failureDeduplicator.reset()
        modeTransitionID += 1
        modeTransitionInProgress = false
        pendingModeRefresh = false
        windowTrackingTask?.cancel()
        windowTrackingTask = nil
        windowTrackingAnchor = nil
        trackingObservation = .init()
        trackingLastPollUptime = nil
        setTrackingBadge(reason: nil)
        selectionUpdateTask?.cancel()
        selectionUpdateTask = nil
        invalidateCapturedContent()
        acceptingFrames = false
        let epoch = captureEpoch
        await modeTransition?.value
        await ax.endSession()
        guard captureEpoch == epoch, isSessionActive else { return }
        do {
            try await updateCaptureTarget(target, on: selectedScreen)
        } catch {
            logger.error("Capture target update failed: \(error.localizedDescription, privacy: .public)")
            updateTargetControl()
        }
        guard captureEpoch == epoch else { return }
        acceptingFrames = !captureSuspended
        startWindowTrackingIfNeeded()
        if !outsideActiveSpace { setWaitingForTargetWindow(false, reason: "target_changed") }
        else { waitingForTargetWindow = captureTarget.application?.anchorWindowID != nil }
    }

    private func startWindowTrackingIfNeeded() {
        guard accessibilityPermissionAvailable, selectionSuspension == nil else { return }
        windowTrackingTask?.cancel()
        windowTrackingTask = nil
        guard case .application(let application) = captureTarget else {
            windowTrackingAnchor = nil
            setTrackingBadge(reason: nil)
            return
        }
        rebuildWindowTrackingAnchor()
        if !targetApplicationTracking || windowTrackingAnchor == nil {
            setTrackingBadge(reason: targetApplicationTracking ? "no_anchor" : nil)
        }

        windowTrackingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                await self.updateTrackedWindowPosition(application: application)
            }
        }
    }

    private func rebuildWindowTrackingAnchor() {
        guard case .application(let application) = captureTarget,
              let windowID = application.anchorWindowID,
              let selectedScreen,
              let displayID = Self.displayID(for: selectedScreen) else {
            windowTrackingAnchor = nil
            windowTrackingTask = nil
            return
        }

        guard let initialFrame = application.anchorWindowFrame else {
            windowTrackingAnchor = nil
            return
        }
        let anchor: WindowTrackingAnchor
        if let existing = windowTrackingAnchor,
           existing.processID == application.processID, existing.windowID == windowID {
            anchor = existing
        } else {
            anchor = WindowTrackingAnchor(
                processID: application.processID, windowID: windowID, insets: nil,
                geometry: TrackedAXWindow(processID: application.processID, windowID: windowID),
                lastKnownWindowFrame: initialFrame
            )
        }
        windowTrackingAnchor = makeWindowTrackingAnchor(
            anchor, frame: anchor.lastKnownWindowFrame, screen: selectedScreen, displayID: displayID
        )
    }

    private func makeWindowTrackingAnchor(
        _ anchor: WindowTrackingAnchor, frame: CGRect,
        screen: NSScreen, displayID: CGDirectDisplayID
    ) -> WindowTrackingAnchor {
        let rect = screenCaptureRect(
            for: selection, screenFrame: screen.frame, displayBounds: CGDisplayBounds(displayID)
        )
        return WindowTrackingAnchor(
            processID: anchor.processID, windowID: anchor.windowID,
            insets: WindowTrackingInsets(captureRect: rect, windowFrame: frame),
            geometry: anchor.geometry,
            lastKnownWindowFrame: frame
        )
    }

    private func updateTrackedWindowPosition(application: CaptureApplication) async {
        guard accessibilityPermissionAvailable else { return }
        updateWorkspaceVisibility()
        guard selectionSuspension == nil, !outsideActiveSpace,
              case .application = captureTarget,
              application.processID == captureTarget.application?.processID else {
            return
        }
        trackingLastPollUptime = ProcessInfo.processInfo.systemUptime
        let process = trackingProbe.process(application.processID)
        guard process == .running else {
            observeTracking(trackingProbe.corroborate(application, process: process))
            await waitForTerminatedTarget()
            return
        }
        guard let anchor = windowTrackingAnchor else {
            observeTracking(.init(process: process, window: .noAnchor))
            return
        }
        switch lookupTrackedWindow(anchor: anchor) {
        case .queryFailed:
            observeTracking(.init(process: process, window: .queryFailed))
            returningWindowFrame = nil
        case .unavailable(let reason):
            observeTracking(.init(process: process, window: reason))
            guard createsOutputWindow else { return }
            selectionUpdateTask?.cancel()
            returningWindowFrame = nil
            setWaitingForTargetWindow(true, reason: reason.rawValue)
        case .visible(let windowFrame):
            if waitingForTargetWindow, returningWindowFrame != windowFrame {
                observeTracking(.init(process: process, window: .stabilizing))
                returningWindowFrame = windowFrame
                return
            }
            let wasWaiting = waitingForTargetWindow
            let epoch = captureEpoch
            let revision = contentRevision
            let geometry: TrackedAXWindow.Measurement = createsOutputWindow
                ? await anchor.geometry.logicalFrame(matching: windowFrame) : (nil, .notChecked)
            updateWorkspaceVisibility()
            guard !Task.isCancelled, epoch == captureEpoch, revision == contentRevision,
                  !outsideActiveSpace, windowTrackingAnchor?.geometry === anchor.geometry else { return }
            let confirmed = lookupTrackedWindow(anchor: anchor)
            observeTracking(.init(process: process, window: confirmed.state, geometry: geometry.state))
            guard case .visible = confirmed else { return }
            setTrackingBadge(reason: targetApplicationTracking && geometry.frame == nil ? geometry.state.rawValue : nil)
            if let logicalFrame = geometry.frame { await applyTrackedWindowFrame(logicalFrame) }
            guard !Task.isCancelled, epoch == captureEpoch, !outsideActiveSpace else { return }
            if wasWaiting { setWaitingForTargetWindow(false, reason: "window_returned") }
        }
    }

    private func applyTrackedWindowFrame(_ windowFrame: CGRect) async {
        guard selectionSuspension == nil, var anchor = windowTrackingAnchor,
              let selectedScreen,
              let selectedDisplayID = Self.displayID(for: selectedScreen) else { return }
        let insets = anchor.insets
        anchor.lastKnownWindowFrame = windowFrame
        windowTrackingAnchor = anchor
        guard targetApplicationTracking, !selectionInteractionActive else { return }
        guard let insets else {
            windowTrackingAnchor = makeWindowTrackingAnchor(
                anchor, frame: windowFrame, screen: selectedScreen, displayID: selectedDisplayID
            )
            return
        }
        let displays = NSScreen.screens.compactMap { screen -> WindowTrackingDisplay? in
            guard let displayID = Self.displayID(for: screen) else { return nil }
            return WindowTrackingDisplay(displayID: displayID, bounds: CGDisplayBounds(displayID))
        }
        guard let projection = projectTrackedSelection(
            insets: insets,
            windowFrame: windowFrame,
            displays: displays,
            preferredDisplayID: selectedDisplayID
        ),
        let newScreen = NSScreen.screens.first(where: {
            Self.displayID(for: $0) == projection.displayID
        }) else { return }
        let newCaptureRect = projection.captureRect
        let newSelection = appKitSelectionRect(
            for: newCaptureRect,
            screenFrame: newScreen.frame,
            displayBounds: CGDisplayBounds(projection.displayID)
        )
        guard abs(newSelection.minX - selection.minX) > 0.01
                || abs(newSelection.minY - selection.minY) > 0.01
                || abs(newSelection.width - selection.width) > 0.01
                || abs(newSelection.height - selection.height) > 0.01
                || projection.displayID != selectedDisplayID else { return }
        let activeGeneration = generation
        let activeRevision = contentRevision
        let previousTask = selectionUpdateTask
        let updateTask = Task { @MainActor [weak self] in
            _ = await previousTask?.result
            guard !Task.isCancelled, let self, self.targetApplicationTracking,
                  !self.selectionInteractionActive else { return }
            await self.applySelection(
                newSelection,
                screen: newScreen,
                reevaluateTarget: false,
                trackingGeneration: activeGeneration,
                trackingRevision: activeRevision
            )
        }
        selectionUpdateTask = updateTask
        await updateTask.value
    }

    private func lookupTrackedWindow(anchor: WindowTrackingAnchor) -> TrackedWindowLookup {
        trackingProbe.window(anchor.processID, anchor.windowID)
    }

    private func waitForTerminatedTarget() async {
        guard case .application = captureTarget else { return }
        windowTrackingTask?.cancel()
        windowTrackingTask = nil
        // Keep the explicit target when its process disappears. Falling back
        // to all-content capture could capture unrelated windows on recovery.
        setWaitingForTargetWindow(true, reason: trackingObservation.process.rawValue)
        setTrackingBadge(reason: trackingObservation.process.rawValue)
    }

    private func refreshApplicationList() async {
        guard let selectedScreen else { return }
        do {
            availableApplications = try await targetResolver.applications(for: selection, on: selectedScreen)
            updateTargetControl()
        } catch {
            logger.error("Capture application list failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func updateCaptureTarget(_ target: CaptureTarget, on screen: NSScreen) async throws {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            throw TranslatorError.noDisplay
        }
        let epoch = captureEpoch
        if !captureSuspended {
            try await capture.updateTarget(displayID: number.uint32Value, target: target)
        }
        guard captureEpoch == epoch else { return }
        if captureSuspended { contentRevision += 1 }
        captureTarget = target
        refreshDiagnosticState()
        updateTargetControl()
    }

    private func invalidateCapturedContent() {
        cancelOCRWake()
        comparisonTask?.cancel(); comparisonTask = nil; comparisonSequence &+= 1
        diagnostics.event("content.invalidate", ["generation":String(generation),"revision":String(contentRevision)])
        bodyRetention.reset()
        imageOCRProcessor.reset()
        axPartialBaseline = nil
        yomiAlignment.clearRecognition()
        axRefreshSchedule = OCRRefreshSchedule()
        latestAXFrame = nil
        latestAXTranslation = nil; latestAXRenderedFrame = nil
        cancelPrefetch()
        contentRevision += 1
        ocrTask?.cancel()
        ocrTask = nil
        ocrTaskRevision = nil
        delayedRefinementTask?.cancel()
        delayedRefinementTask = nil
        latestFrame = nil
        latestCapturedFrame = nil
        pendingAutomaticFrame.clear()
        clearAXSettle()
        resetDetection()
        cancelProcessingStatus()
    }

    private func updateTargetControl(_ window: TranslationMirrorWindow? = nil) {
        let targetWindow = window ?? mirror
        targetWindow?.setApplicationCapture(
            applications: availableApplications, selected: captureTarget.application
        )
    }

    private func receive(_ image: CGImage, frameID: UInt64, receivedAt: UInt64, captureScale: Double, stamp: UUID? = nil) {
#if !LST_EXCLUDE_DEBUG_FEATURES
        if RefreshTrace.shared.isRecording {
            RefreshTrace.shared.update(["mode":usesAXExtraction ? "ax":"ocr","provider":selectedOCRName,
                "ocrPartial":String(OCRPartialPreference.enabled()),"ocrScroll":String(OCRScrollPreference.enabled()),
                "axPartial":String(AXPartialPreference.enabled()),"axScroll":String(AXScrollPreference.enabled()),
                "coordinateCorrection":String(AXCoordinateCorrection.load()),"axSettleMS":String(capturePolicy.axSettleMilliseconds),
                "axFullMS":String(capturePolicy.axRefreshIntervalMilliseconds),"axPartialMS":String(capturePolicy.axPartialIntervalMilliseconds),
                "ocrFullMS":String(capturePolicy.realtimeOCRIntervalMilliseconds),"ocrPartialMS":String(OCRProfile.active().partial())])
        }
        RefreshTrace.shared.capture(image, id: frameID, session:diagnostics.session, generation:generation,
            stream:"\(captureEpoch):\(String(describing:stamp))", fields:["scale":String(captureScale),
                "mode":usesAXExtraction ? "ax":"ocr", "provider":selectedOCRName, "selection":String(describing:selection),
                "style": mirrorUpdateStyle.rawValue, "refreshMode":String(describing:refreshMode),
                "partial":String(usesAXExtraction ? axPartialUpdatesEnabled : OCRPartialPreference.enabled()),
                "scroll":String(usesAXExtraction ? AXScrollPreference.enabled() : OCRScrollPreference.enabled())])
#endif
        let enabled = OCRPartialPreference.enabled()
        if lastPartialPreference != enabled || lastScrollPreference != OCRScrollPreference.enabled() {
            lastScrollPreference = OCRScrollPreference.enabled()
            cancelOCRWake()
            lastPartialPreference = enabled
            comparisonTask?.cancel(); comparisonTask = nil; comparisonSequence &+= 1
            comparisonReference = nil; scrollReference = nil; partialSnapshot = nil; comparisonDisabledKey = nil
            fullComparisonAfterFrame = nil
        }
        if lastReceivedCaptureFrameID.map({ frameID <= $0 }) == true ||
            latestCapturedFrame.map({ frameID < $0.id }) == true {
#if !LST_EXCLUDE_DEBUG_FEATURES
            RefreshTrace.shared.event("capture.skipped", fields:["frameID":String(frameID),"reason":"out_of_order"])
#endif
            return
        }
        lastReceivedCaptureFrameID = frameID
        comparisonStreamIdentity = stamp
        updateWorkspaceVisibility()
        guard acceptingFrames, !captureSuspended, selectionSuspension == nil, !selectionInteractionActive else {
#if !LST_EXCLUDE_DEBUG_FEATURES
            RefreshTrace.shared.event("capture.skipped",fields:["frameID":String(frameID),"reason":"capture_or_selection_suspended"])
#endif
            return
        }
        if startupTiming?.firstFrameAt == nil {
            startupTiming?.firstFrameAt = DispatchTime.now().uptimeNanoseconds
            diagnostics.event("session.firstFrame")
        }
        let received = FrameEnvelope(image: image, id: frameID, receivedAt: receivedAt, captureScale: captureScale)
        latestCapturedFrame = received
        diagnostics.event("capture.received", ["frameID":String(frameID),"receivedAt":String(receivedAt),"width":String(image.width),"height":String(image.height)])
        if diagnostics.current == nil { _ = diagnostics.startFrame(image:image,frameID:frameID,receivedAt:receivedAt,generation:generation,revision:contentRevision,task:ocrTaskSequence,mode:usesAXExtraction ? "ax":"ocr") }
        guard !modeTransitionInProgress else {
#if !LST_EXCLUDE_DEBUG_FEATURES
            RefreshTrace.shared.event("capture.skipped",fields:["frameID":String(frameID),"reason":"mode_transition"])
#endif
            return
        }
        if pendingModeRefresh {
            pendingModeRefresh = false
            translateImmediately()
            return
        }
        guard refreshMode == .automatic, !paused else {
#if !LST_EXCLUDE_DEBUG_FEATURES
            RefreshTrace.shared.event("capture.skipped",fields:["frameID":String(frameID),"reason":paused ? "paused":"manual_refresh"])
#endif
            return
        }
        if let previous = latestFrame {
#if !LST_EXCLUDE_DEBUG_FEATURES
            RefreshTrace.shared.event("capture.replaced",fields:["frameID":String(previous.id),"replacementFrameID":String(frameID)])
#endif
            PerformanceProfiler.shared.increment("frame.overwritten")
        }
        latestFrame = received
        if !usesAXExtraction, benchmarkDiagnostics, !initialComparisonStarted, frameID >= 3 {
            initialComparisonStarted = true
            scheduleInitialOCRComparison(received)
        }
        guard !processingFrames else {
            diagnostics.event("frame.queued", ["frameID":String(frameID),"reason":"frame_processing_in_progress"])
            return
        }
        processingFrames = true
        let activeGeneration = generation
        Task { [weak self] in await self?.processFrames(generation: activeGeneration) }
    }

    private func processFrames(generation activeGeneration: Int) async {
        while generation == activeGeneration, let frame = latestFrame {
            latestFrame = nil
            processMirrorFrame(frame)
        }
        processingFrames = false
        if let frame = latestFrame, generation == activeGeneration {
            latestFrame = nil
            receive(frame.image, frameID: frame.id, receivedAt: frame.receivedAt, captureScale: frame.captureScale)
        }
    }

    private func clearAXSettle(reason: String = #function) {
        if axSettleEpoch != nil { diagnostics.event("ax.settle.cleared", ["reason": reason]) }
        deferredAtomicAX = nil
        axSettleEpoch = nil
        axSettleTask?.cancel()
        axSettleTask = nil
    }

    private func armAXSettle() {
        guard let epoch = axSettleEpoch, axSettleTask == nil, usesAXExtraction,
              acceptingFrames, !captureSuspended, !modeTransitionInProgress,
              refreshMode == .automatic, !paused else { return }
        let clock = ContinuousClock()
        let deadline = max(lastMotion.advanced(by: capturePolicy.axSettleInterval),
                           (axRefreshSchedule.lastFull ?? lastRealtimeOCR).advanced(by: capturePolicy.refreshInterval(usesAX: true)))
        let activeGeneration = generation, revision = contentRevision
        diagnostics.event("ax.settle.armed", ["delay": String(describing: clock.now.duration(to: deadline))])
        axSettleTask = Task { [weak self] in
            do { try await clock.sleep(until: deadline) } catch { return }
            guard let self, self.axSettleEpoch == epoch else { return }
            self.diagnostics.event("ax.settle.ready", ["workInFlight": String(self.ocrTask != nil)])
            guard self.ocrTask == nil else {
                self.axSettleTask = nil
                return
            }
            var frame = self.admittedFrame
            // At 12 fps the last identical input often precedes the settle
            // deadline by a few milliseconds. Prefer a post-change stream
            // confirmation within one capture period of the deadline.
            let period = 1_000_000_000 / UInt64(self.capturePolicy.targetFPS)
            if let previous = frame, previous.receivedAt < self.axSettleFrameTime,
               previous.receivedAt <= self.axSettleMotionTime || self.axSettleFrameTime - previous.receivedAt > period,
               self.changes.candidateDeadline == nil {
                do {
                    if let (image, id, receivedAt, captureScale) = try await self.capture.captureStill() {
                        frame = FrameEnvelope(image: image, id: id, receivedAt: receivedAt, captureScale: captureScale)
                    } else { frame = nil }
                } catch { frame = nil }
            }
            guard !Task.isCancelled, self.generation == activeGeneration, self.contentRevision == revision,
                  self.axSettleEpoch == epoch else { return }
            self.axSettleTask = nil
            guard self.ocrTask == nil else { return }
            if let newer = self.admittedFrame, self.changes.candidateDeadline != nil ||
                (newer.receivedAt >= self.axSettleFrameTime && (frame.map({ newer.id > $0.id }) ?? true)) {
                frame = newer
            }
            self.axSettleEpoch = nil
            let deferred = self.deferredAtomicAX
            self.deferredAtomicAX = nil
            self.pendingAutomaticFrame.clear()
            guard let frame else {
                self.diagnostics.event("ax.settle.capture_failed", [:])
                // A failed still capture must not leave an older screen frozen.
                if let deferred, let value = self.latestAXTranslation, value.frame.frameID == deferred.frameID {
                    await self.presentAX(deferred, value: value, presenter: nil, task: self.ocrTaskSequence, final: true)
                }
                return
            }
            if self.latestCapturedFrame.map({ $0.id < frame.id }) ?? true { self.latestCapturedFrame = frame }
            self.lastRealtimeOCR = .now
            self.diagnostics.event("ax.settle.started", ["frameID": String(frame.id),
                "input": frame.id == self.admittedFrame?.id ? "stream" : "still"])
            self.scheduleAX(frame, origin: .automatic, settled: true)
        }
    }

    private func resetDetection() {
        continuity = nil
        changes.reset()
        detectorScope = nil
        detectorReferenceID = nil
        admittedFrame = nil
        recognitionReference = nil
        caretExpiry?.cancel()
        caretExpiry = nil
        caretDeadline = nil
    }

    /// A single outstanding candidate may turn out to be a typed vertical
    /// stroke. Re-evaluate it even when the capture stream goes quiet.
    private func updateCaretExpiry() {
        let deadline = changes.candidateDeadline
        guard caretDeadline != deadline else { return }
        caretDeadline = deadline
        caretExpiry?.cancel()
        caretExpiry = nil
        guard let deadline else { return }
        caretExpiry = Task { [weak self] in
            let now = DispatchTime.now().uptimeNanoseconds
            if deadline > now {
                do { try await Task.sleep(nanoseconds: deadline - now) } catch { return }
            }
            guard !Task.isCancelled, let self, self.caretDeadline == deadline else { return }
            self.reconsiderLatestCapture()
        }
    }

    private func reconsiderLatestCapture() {
        guard acceptingFrames, !captureSuspended, selectionSuspension == nil,
              !modeTransitionInProgress, refreshMode == .automatic, !paused,
              let latestCapturedFrame else { return }
        processMirrorFrame(latestCapturedFrame)
    }

    private func prepareFrame(_ frame: inout FrameEnvelope) -> FrameChange {
        let scope = previewScope(for: frame)
        let scopeChanged = detectorScope.map { $0 != scope } ?? false
        if scopeChanged { resetDetection() }
        detectorScope = scope
        let id = frame.id
        let previousSamples = changes.samples
#if !LST_EXCLUDE_DEBUG_FEATURES
        let trace = RefreshTrace.shared
        let change = changes.analyze(frame.image, scale: frame.captureScale, sensitivity: capturePolicy.sensitivity, observation: trace.isRecording ? { current, previous in
            trace.detail("grid",frame:id,fields:["threshold":"18","columns":"32","rows":"24"],
                values:["current":current.map(Double.init),"previous":(previous ?? []).map(Double.init)])
        } : nil)
#else
        let change = changes.analyze(frame.image, scale: frame.captureScale, sensitivity: capturePolicy.sensitivity)
#endif
        updateCaretExpiry()
        frame.samples = usesAXExtraction ? changes.observedSamples : changes.samples
        var fields = ["frameID": String(id), "ratio": String(change.changedRatio),
                      "kind": String(describing: change.motion.kind), "reason": change.reason,
                      "detailRegions": String(change.damage.count), "sensitivity": capturePolicy.sensitivity.rawValue]
        if let sample = frame.samples {
            fields["sampleWidth"] = String(sample.width)
            fields["sampleHeight"] = String(sample.height)
            fields["sampleThreshold"] = String(change.sampleThreshold ?? sample.sensitivity.threshold)
        }
        if let previous = detectorReferenceID {
            fields["referenceFrameID"] = String(previous)
            if !change.damage.isEmpty { frame.damage = CaptureDamage(referenceID: previous, boxes: change.damage) }
        }
        if change.changedRatio > 0 {
            frame.hasChangeReference = change.motion.kind != .initial
            detectorReferenceID = frame.id
            admittedFrame = frame
            if usesTranslationContinuity {
                if continuity == nil { continuity = TranslationContinuity() }
                continuity?.admit(LocalPaintChange(change, size: scope.size, previous: previousSamples,
                                                   current: frame.samples), id: id, at: frame.receivedAt)
            } else { continuity = nil }
        } else if change.confirmsReference {
            // A matching capture may replace a pending frame during cooldown.
            // It must preserve whether that refresh had a comparison baseline.
            frame.hasChangeReference = admittedFrame?.hasChangeReference ?? false
            admittedFrame = frame
        }
        fields["shiftX"] = String(change.motion.shift.x)
        fields["shiftY"] = String(change.motion.shift.y)
        fields["residual"] = String(change.motion.residual)
        diagnostics.event("change.analyzed", fields)
#if !LST_EXCLUDE_DEBUG_FEATURES
        if trace.isRecording, !change.damage.isEmpty || change.heldCaret != nil {
            var boxes = change.damage.map { RefreshTraceBox($0, kind:"detail", label:"원본 픽셀 변화") }
            if let bar = change.heldCaret { boxes.append(RefreshTraceBox(bar, kind:"caret", label:"커서 후보 보류")) }
            trace.detail("change.regions", frame:id, fields:["reason":change.reason], boxes:boxes)
        }
#endif
        PerformanceProfiler.shared.increment("change.tilesPercent", by: Int(change.changedRatio * 100))
        if change.changedRatio > 0 {
            lastMotion = .now
            stabilityEpoch &+= 1
            PresentationTrace.shared.record("visual.change", [
                "frame": frame.id, "epoch": stabilityEpoch,
                "ratio": change.changedRatio,
                "motion": String(describing: change.motion.kind),
                "inFlight": ocrTask != nil
            ])
        }
        return change
    }

    private func processMirrorFrame(_ input: FrameEnvelope) {
        var frame = input
        let scopeChanged = detectorScope.map { $0 != previewScope(for: frame) } ?? false
        let change = prepareFrame(&frame)
        guard change.changedRatio > 0 else {
            diagnostics.event("capture.skipped", ["frameID": String(frame.id), "reason": "unchanged",
                                                  "decision": change.reason])
            // Unchanged input may let existing work finish. It cannot submit
            // a new preview, withdraw a translation, or start a comparison.
            if pendingAutomaticFrame.value != nil {
                if !usesAutomaticHybrid, admittedFrame?.id == frame.id { storePendingAutomaticFrame(frame) }
                _ = processPendingAutomaticFrameIfPossible()
            } else if !usesAXExtraction, comparisonTask == nil, ocrWakeTask == nil, let admittedFrame {
                scheduleIdleOCRRefinement(admittedFrame)
            }
            return
        }
        if usesAXExtraction, change.motion.kind == .scroll || change.motion.kind == .sceneChange {
            axFullCollectionEpoch &+= 1
        }
        if !usesAXExtraction {
            if scopeChanged || change.motion.kind == .sceneChange {
                // A superseded OCR job must not publish its old background or
                // consume the translation queue after a scene replacement.
                cancelSupersededOCR()
                if scopeChanged {
                    contentRevision += 1
                    comparisonReference = nil
                    scrollReference = nil
                    partialSnapshot = nil
                    fullComparisonAfterFrame = frame.id
                }
            }
            if usesAutomaticHybrid {
                let extent = change.damage.reduce(CGRect.null) { $0.union($1) }
                let local = !extent.isNull && extent.height <= CGFloat(frame.image.height) / 5
                admitHybrid(frame, scene: scopeChanged || change.motion.kind == .sceneChange, local: local)
                return
            }
            if usesOCRPreview { projection(for: frame).receive(frame.previewCapture) }
        }
        let partialEnabled = !usesAXExtraction && OCRPartialPreference.enabled()
        if partialEnabled, comparisonDisabledKey != comparisonKey(frame) {
            if change.motion.kind == .scroll || change.motion.kind == .sceneChange {
                fullComparisonAfterFrame = frame.id
                if usesPartialRefreshSchedule, case .partial? = ocrWakeKind { cancelOCRWake() }
            }
            if ocrTask != nil || comparisonTask != nil || ocrWakeTask != nil || (!usesPartialRefreshSchedule && lastRealtimeOCR.duration(to: .now) < capturePolicy.refreshInterval(usesAX: false)) {
                diagnostics.event("frame.queued", ["frameID":String(frame.id),"reason":
                    ocrTask != nil ? "refresh_in_progress" : comparisonTask != nil ? "comparison_in_progress" : "refresh_interval"])
                storePendingAutomaticFrame(frame)
            } else {
                pendingAutomaticFrame.clear()
                scheduleImageComparison(frame)
            }
            return
        }
        let newScene = change.motion.kind == .sceneChange || scopeChanged
        if usesAXPreview, !newScene {
            preview(for: frame, project: true)
        }
        let needsAXSettle = usesAXExtraction && frame.hasChangeReference
        if needsAXSettle {
            clearAXSettle()
            axSettleEpoch = stabilityEpoch
            axSettleMotionTime = DispatchTime.now().uptimeNanoseconds
        }
        defer {
            if needsAXSettle { armAXSettle() }
        }
        let now = ContinuousClock.now
        cancelPrefetch()
        if newScene {
            pendingAutomaticFrame.clear()
            delayedRefinementTask?.cancel()
            delayedRefinementTask = nil
            if usesAXExtraction {
                axPreview?.revealNewScene(frame.previewCapture)
                if scopeChanged { bodyRetention.reset() }
                cancelAXScene()
            } else if ocrTask != nil {
                cancelPrefetch()
                contentRevision += 1
                ocrTask?.cancel()
                ocrTask = nil
                ocrTaskRevision = nil
                cancelProcessingStatus()
            }
            lastRealtimeOCR = now
            scheduleOCR(
                frame, mode: initialOCRMode(for: refinementOCRPolicy.automaticStrategy), roi: nil
            )
            return
        }
        guard lastRealtimeOCR.duration(to: now) >= automaticRefreshInterval else {
            diagnostics.event("frame.queued", ["frameID":String(frame.id),"reason":"refresh_interval"])
            storePendingAutomaticFrame(frame)
            return
        }
        guard ocrTask == nil, ocrWakeTask == nil else {
            diagnostics.event("frame.queued", ["frameID":String(frame.id),"reason":"refresh_in_progress"])
            storePendingAutomaticFrame(frame)
            PerformanceProfiler.shared.increment("ocr.realtimeSkippedInFlight")
            return
        }
        pendingAutomaticFrame.clear()
        lastRealtimeOCR = now
        scheduleOCR(frame, mode: initialOCRMode(for: refinementOCRPolicy.automaticStrategy), roi: nil)
    }

    private func scheduleOCR(
        _ frame: FrameEnvelope, mode: OCRMode, roi: CGRect?, followWithRefinement: Bool = false,
        origin: MirrorStatusOrigin = .automatic, allowPartial: Bool = true, bypassInterval: Bool = false
    ) {
        guard !modeTransitionInProgress else { return }
        if usesAXExtraction { scheduleAX(frame, origin:origin, bypassInterval:bypassInterval); return }
        if origin == .userAction { continuity = nil }
        let activeGeneration = generation
        let activeRevision = contentRevision
        ocrTaskSequence &+= 1
        let taskSequence = ocrTaskSequence
        let diagnosticID = beginDiagnosticFrame(frame, task:taskSequence, origin:origin, refinement:mode == .refinement)
        PresentationTrace.shared.record("schedule", [
            "frame": frame.id, "mode": mode.rawValue,
            "origin": String(describing: origin), "generation": activeGeneration,
            "revision": activeRevision, "epoch": stabilityEpoch
        ])
        if let roi {
            PerformanceProfiler.shared.increment("ocr.roiPercent", by: Int(roi.width * roi.height * 100))
        } else {
            PerformanceProfiler.shared.increment("ocr.fullFrame")
        }
        ocrTaskRevision = activeRevision
        showProcessingStatus(.recognizing, frameID: frame.id, origin: origin)
        if usesOCRPreview { projection(for: frame).receive(frame.previewCapture) }
        ocrTask = Task { [weak self] in
            guard let self else { return }
            await self.executeOCR(
                frame, mode: mode, roi: roi, generation: activeGeneration,
                revision: activeRevision, origin: origin, diagnosticID:diagnosticID, allowPartial: allowPartial, bypassInterval: bypassInterval
            )
            if self.generation == activeGeneration, self.ocrTaskRevision == activeRevision,
               self.ocrTaskSequence == taskSequence {
                self.ocrTask = nil
                self.ocrTaskRevision = nil
                if self.processPendingAutomaticFrameIfPossible() { return }
                if followWithRefinement, self.contentRevision == activeRevision {
                    self.scheduleRefinementAfterDelay(
                        frame, generation: activeGeneration, revision: activeRevision
                    )
                }
            }
        }
    }

    private func scheduleRefinementAfterDelay(
        _ frame: FrameEnvelope, generation activeGeneration: Int, revision activeRevision: Int
    ) {
        guard OCRProviderChoice.load() == .vision else { return }
        delayedRefinementTask?.cancel()
        let policy = refinementOCRPolicy
        delayedRefinementTask = Task { [weak self] in
            try? await Task.sleep(for: policy.delay)
            guard !Task.isCancelled,
                  let self,
                  self.generation == activeGeneration,
                  self.contentRevision == activeRevision,
                  self.ocrTask == nil else { return }

            if self.pendingAutomaticFrame.value != nil {
                _ = self.processPendingAutomaticFrameIfPossible()
                self.delayedRefinementTask = nil
                return
            }

            switch decideRefinementOCR(
                observationCount: self.lastRealtimeObservationCount,
                japaneseLines: self.lastRealtimeLines,
                policy: policy
            ) {
            case .skipHighConfidence:
                PerformanceProfiler.shared.increment("ocr.refinementSkippedHighConfidence")
            case .fullFrameFallback, .lowConfidenceROI:
                self.scheduleOCR(frame, mode: .refinement, roi: nil, allowPartial: false, bypassInterval: true)
            }
            self.delayedRefinementTask = nil
        }
    }

    private func scheduleInitialOCRComparison(_ frame: FrameEnvelope) {
        let activeGeneration = generation
        let activeRevision = contentRevision
        ocrTaskSequence &+= 1
        let taskSequence = ocrTaskSequence
        ocrTaskRevision = activeRevision
        ocrTask = Task { [weak self] in
            guard let self else { return }
            do {
                let realtime = try await self.performOCR(
                    frame, mode: .realtime, roi: nil, purpose: .initialComparison
                )
                guard self.generation == activeGeneration else { return }
                self.lastRealtimeObservationCount = realtime.lines.count
                self.lastRealtimeLines = realtime.lines.filter {
                    ($0.translationSource ?? EnglishSentencePolicy.classify($0.sourceText, direction: self.translationDirection, enabled: self.includesEnglish)) != .excluded
                }
                _ = try await self.performOCR(
                    frame, mode: .refinement, roi: nil, purpose: .initialComparison
                )
            } catch {
                self.logger.error("Initial OCR comparison failed: \(error.localizedDescription, privacy: .public)")
            }
            if self.generation == activeGeneration, self.ocrTaskRevision == activeRevision,
               self.ocrTaskSequence == taskSequence {
                self.ocrTask = nil
                self.ocrTaskRevision = nil
                _ = self.processPendingAutomaticFrameIfPossible()
            }
        }
    }

    private func storePendingAutomaticFrame(_ frame: FrameEnvelope) {
#if !LST_EXCLUDE_DEBUG_FEATURES
        if let old=pendingAutomaticFrame.value, old.id != frame.id {
            RefreshTrace.shared.event("capture.replaced",fields:["frameID":String(old.id),"replacementFrameID":String(frame.id)])
        }
#endif
        pendingAutomaticFrame.store(frame)
    }

    private func processPendingAutomaticFrameIfPossible() -> Bool {
        let now = ContinuousClock.now
        let intervalElapsed = lastRealtimeOCR.duration(to: now) >= automaticRefreshInterval
        guard refreshMode == .automatic, !paused, ocrTask == nil, ocrWakeTask == nil else { return false }
        if axSettleEpoch != nil, lastMotion.duration(to: now) >= capturePolicy.axSettleInterval {
            armAXSettle()
            return true
        }
        guard let frame = pendingAutomaticFrame.take(when: usesPartialRefreshSchedule || intervalElapsed) else { return false }
        PresentationTrace.shared.record("pending.consume", [
            "frame": frame.id, "epoch": stabilityEpoch
        ])
        if !usesAXExtraction, OCRPartialPreference.enabled(), comparisonDisabledKey != comparisonKey(frame) {
            guard comparisonTask == nil else { storePendingAutomaticFrame(frame); return false }
            scheduleImageComparison(frame)
        } else {
            lastRealtimeOCR = now
            scheduleOCR(frame, mode: initialOCRMode(for: refinementOCRPolicy.automaticStrategy), roi: nil)
        }
        return true
    }

    private func performOCR(
        _ frame: FrameEnvelope, mode: OCRMode, roi: CGRect?, purpose: OCRDiagnosticPurpose, diagnosticID:UUID? = nil, requestContext: OCRRequestContext? = nil, requestSettings: OCRSettings? = nil
    ) async throws -> OCRService.RecognitionBatch {
        let diagnosticStart=DispatchTime.now().uptimeNanoseconds
        let stage: ProfileStage = mode == .realtime ? .ocrRealtime : .ocrRefinement
        let span = PerformanceProfiler.shared.begin(
            stage, frameID: frame.id, mode: mode.rawValue
        )
        do {
            let settings = requestSettings ?? ocrSettings[mode] ?? OCRSettings.defaultProfile(for: mode)
            let context = requestContext ?? OCRRequestContext(captureScale: frame.captureScale)
            diagnostics.mark("ocr.request", id:diagnosticID, ["provider":context.provider.rawValue,
                "model":context.provider == .yomi ? YomiOCR.modelVersion : "vision",
                "scale":String(context.captureScale),"roi":String(describing:roi)])
#if !LST_EXCLUDE_DEBUG_FEATURES
            if RefreshTrace.shared.isRecording || RefreshTrace.shared.isFinishing {
                let rect = roi.map { OCRPartialSnapshot.pixels($0,size:CGSize(width:frame.image.width,height:frame.image.height)) } ?? CGRect(x:0,y:0,width:frame.image.width,height:frame.image.height)
                RefreshTrace.shared.detail("ocr.actual",id:diagnosticID,fields:["strategy":roi == nil ? "full":"partial","purpose":String(describing:purpose),"provider":context.provider.rawValue],boxes:[RefreshTraceBox(rect,kind:"actual")])
            }
#endif
            let batch = try await DiagnosticTaskScope.$context.withValue(diagnosticID.map { DiagnosticFrameContext(diagnostics,id:$0) }) {
                try await ocr.recognize(
                    image: frame.image, mode: mode, regionOfInterest: roi,
                    includeRejectedAlternatives: benchmarkDiagnostics && purpose == .initialComparison,
                    settings: settings, direction: translationDirection, includesEnglish: includesEnglish,
                    context: context
                )
            }
            recordOCRDiagnostic(batch,mode:mode,roi:roi,purpose:purpose,id:diagnosticID,seconds:Double(DispatchTime.now().uptimeNanoseconds-diagnosticStart)/1e9)
            PerformanceProfiler.shared.end(span)
            PerformanceProfiler.shared.increment("ocr.rawObservations", by: batch.rawObservationCount)
            PerformanceProfiler.shared.increment("ocr.missingCandidate", by: batch.missingCandidateCount)
            PerformanceProfiler.shared.increment("ocr.confidenceRejected", by: batch.confidenceRejected.count)
            PerformanceProfiler.shared.recordOCRDiagnostics(
                batch.lines, frameID: frame.id, mode: mode,
                regionOfInterest: roi, purpose: purpose
            )
            if purpose == .initialComparison {
                PerformanceProfiler.shared.recordOCRDiagnostics(
                    batch.confidenceRejected.map {
                        RecognizedLine(
                            sourceText: $0.text, normalizedRect: $0.normalizedRect,
                            confidence: $0.confidence, background: .lightBackground, foreground: .darkText
                        )
                    },
                    frameID: frame.id, mode: mode,
                    regionOfInterest: roi, purpose: .confidenceRejected
                )
                PerformanceProfiler.shared.recordOCRDiagnostics(
                    batch.confidenceRejected.flatMap { rejected in
                        rejected.alternatives.map {
                            RecognizedLine(
                                sourceText: $0.text, normalizedRect: rejected.normalizedRect,
                                confidence: $0.confidence,
                                background: .lightBackground, foreground: .darkText
                            )
                        }
                    },
                    frameID: frame.id, mode: mode,
                    regionOfInterest: roi, purpose: .alternativeCandidate
                )
            }
            return batch
        } catch {
            PerformanceProfiler.shared.end(span)
            throw error
        }
    }

    private func comparisonKey(_ frame: FrameEnvelope) -> String {
        let context = OCRRequestContext(captureScale: frame.captureScale)
        let profiles = context.provider == .vision ? "\(String(reflecting: ocrSettings[.realtime])):\(String(reflecting: ocrSettings[.refinement])):\(refinementOCRPolicy.automaticStrategy)" : "yomi"
        return "\(generation):\(contentRevision):\(captureEpoch):\(String(describing: comparisonStreamIdentity)):\(frame.image.width)x\(frame.image.height):\(selectedOCRName):\(context.cacheIdentity):\(profiles):\(translationDirection):\(includesEnglish):\(protectsNonSourceText):\(OCRPartialPreference.enabled()):\(OCRScrollPreference.enabled())"
    }

    private func cancelOCRWake() {
        ocrWakeSequence &+= 1
        ocrWakeTask?.cancel(); ocrWakeTask = nil; ocrWakeKind = nil
    }

    private func deferAutomaticOCR(_ frame: FrameEnvelope, kind: OCRRefreshSchedule.Kind, diagnosticID: UUID? = nil) -> Bool {
        let remaining = partialRefreshSchedule.remaining(for: kind,
            fullMilliseconds: capturePolicy.realtimeOCRIntervalMilliseconds,
            partialMilliseconds: OCRProfile.active().partial(), now: .now)
        guard remaining > .zero else { return false }
        storePendingAutomaticFrame(usesAutomaticHybrid ? frame : (admittedFrame ?? frame))
        cancelOCRWake()
        ocrWakeKind = kind
        let sequence = ocrWakeSequence, activeGeneration = generation, revision = contentRevision
        diagnostics.event("ocr.interval.wait", ["frameID":String(frame.id),"reason":"refresh_interval","kind":String(describing:kind),"remaining":String(describing:remaining)])
#if !LST_EXCLUDE_DEBUG_FEATURES
        let traceWait = RefreshTrace.shared.beginWait(frame:frame.id,task:diagnosticID,reason:"refresh_interval")
#endif
        ocrWakeTask = Task { [weak self] in
#if !LST_EXCLUDE_DEBUG_FEATURES
            defer { RefreshTrace.shared.endWait(traceWait) }
#endif
            do { try await Task.sleep(for: remaining) } catch { return }
            guard let self, self.ocrWakeSequence == sequence else { return }
            self.ocrWakeTask = nil; self.ocrWakeKind = nil
            guard self.generation == activeGeneration, self.contentRevision == revision,
                  self.acceptingFrames, !self.captureSuspended, self.selectionSuspension == nil else { return }
            _ = self.processPendingAutomaticFrameIfPossible()
        }
        return true
    }

    private func scheduleImageComparison(_ frame: FrameEnvelope) {
        guard comparisonTask == nil, ocrTask == nil, !modeTransitionInProgress else { return }
        // Idle refinement has its own delay. Let it verify unchanged pixels without
        // waiting for the automatic OCR interval; changed pixels still go through
        // scheduleOCR's normal interval gate.
        if usesPartialRefreshSchedule, !idleOCRRefinementIsDue,
           let kind = partialRefreshSchedule.comparisonWaitKind(
               fullMilliseconds: capturePolicy.realtimeOCRIntervalMilliseconds,
               partialMilliseconds: OCRProfile.active().partial(), now: .now),
           deferAutomaticOCR(frame, kind: kind) { return }
        let key = comparisonKey(frame)
        let reference = comparisonReference?.key == key ? comparisonReference?.image : nil
        let baselineFrame = comparisonReference?.image.frameID
        let rawReference = scrollReference?.key == key ? scrollReference?.image : nil
        let snapshotFrame = partialSnapshot?.frameID
        let needsScroll = fullComparisonAfterFrame != nil
        comparisonSequence &+= 1
        let sequence = comparisonSequence
        comparisonTask = Task { [weak self] in
            guard let self else { return }
            let result = await self.comparisonWorker.compare(frame.image, frameID: frame.id, reference: reference)
#if !LST_EXCLUDE_DEBUG_FEATURES
            RefreshTrace.shared.comparison(result,reference:reference,frame:frame.id)
#endif
            let broadChange = (result.regions ?? []).reduce(CGFloat.zero) { $0 + $1.width * $1.height } > CGFloat(frame.image.width * frame.image.height) * 0.25
            let scroll = OCRScrollPreference.enabled() && (needsScroll || result.regions?.isEmpty != true) ? await self.comparisonWorker.scroll(frame.image,
                frameID: frame.id, reference: rawReference?.frameID == snapshotFrame ? rawReference : nil,
                coarseReference: reference, coarseCurrent: result.current, attempt: needsScroll || broadChange) : nil
            let regions = scroll?.plan == nil ? await self.comparisonWorker.planRegions(
                result.regions, capture: frame.image, referenceID: snapshotFrame,
                reference: self.recognitionReference, damage: frame.damage, samples: frame.samples) : result.regions
            guard self.comparisonSequence == sequence else { return }
            self.comparisonTask = nil
            guard !Task.isCancelled, self.comparisonKey(frame) == key,
                  self.comparisonReference?.image.frameID == baselineFrame,
                  self.ocrTask == nil, self.refreshMode == .automatic, !self.paused,
                  self.acceptingFrames, !self.captureSuspended, self.selectionSuspension == nil else { return }
            self.diagnostics.event("ocr.comparison", ["frameID": String(frame.id),
                "renderSeconds": String(result.renderSeconds), "differenceSeconds": String(result.differenceSeconds),
                "regions": String(result.regions?.count ?? -1), "divisor": String(FrameComparisonProfile.divisor),
                "threshold": String(FrameComparisonProfile.threshold)])
            guard let current = result.current else {
                self.comparisonDisabledKey = key
                self.lastRealtimeOCR = .now
                self.scheduleOCR(frame, mode: self.initialOCRMode(for: self.refinementOCRPolicy.automaticStrategy), roi: nil, allowPartial: false)
                return
            }
            let needsConfirmation = self.hybridOCR?.needsConfirmationForEmptyComparison == true
            if regions?.isEmpty == true && !needsConfirmation &&
               !(self.usesPartialRefreshSchedule && self.fullComparisonAfterFrame != nil) {
                self.diagnostics.event("capture.skipped", ["frameID":String(frame.id),"reason":"comparison_unchanged"])
                if !self.processPendingAutomaticFrameIfPossible() { self.scheduleIdleOCRRefinement(frame) }
                return
            }
            var candidate = frame
            candidate.comparison = current
            // Exact source pixels may have revoked a translation that the
            // downscaled comparison missed. Never acknowledge an empty patch.
            candidate.changedRegions = regions?.isEmpty == true ? nil : regions
            candidate.scrollPlan = scroll?.plan; candidate.scrollPixels = scroll?.current
            if candidate.scrollPlan != nil { self.continuity?.clear(frame.id, reason: "scroll") }
#if !LST_EXCLUDE_DEBUG_FEATURES
            if let scroll {
                RefreshTrace.shared.detail("scroll",frame:frame.id,fields:["accepted":String(scroll.plan != nil),"deltaY":String(scroll.plan?.geometry.deltaY ?? 0),"referenceFrameID":String(rawReference?.frameID ?? 0)],
                    boxes:(scroll.plan.map { [RefreshTraceBox($0.geometry.body,kind:"body")] + $0.dirty.map { RefreshTraceBox($0,kind:"dirty") } } ?? []))
            }
#endif
            if let scroll {
                self.diagnostics.event("ocr.scroll.comparison", ["frameID": String(frame.id),
                    "seconds": String(scroll.seconds), "accepted": String(scroll.plan != nil),
                    "deltaY": String(scroll.plan?.geometry.deltaY ?? 0),
                    "support": String(scroll.plan?.geometry.support ?? 0),
                    "reason": scroll.plan != nil ? "validated" : (needsScroll || broadChange ? "unresolved_motion" : "local_update")])
            }
            self.lastRealtimeOCR = .now
            self.scheduleOCR(candidate, mode: self.initialOCRMode(for: self.refinementOCRPolicy.automaticStrategy), roi: nil)
        }
    }

    private var idleOCRRefinementIsDue: Bool {
        OCRProviderChoice.load() == .vision && refinementOCRPolicy.automaticStrategy == .realtimeThenRefinement
            && lastMotion.duration(to: .now) >= refinementOCRPolicy.delay
            && lastRefinementEpoch != stabilityEpoch
    }

    private func scheduleIdleOCRRefinement(_ frame: FrameEnvelope) {
        guard idleOCRRefinementIsDue, ocrTask == nil else { return }
        lastRefinementEpoch = stabilityEpoch
        switch decideRefinementOCR(observationCount: lastRealtimeObservationCount, japaneseLines: lastRealtimeLines, policy: refinementOCRPolicy) {
        case .skipHighConfidence: break
        case .fullFrameFallback, .lowConfidenceROI: scheduleOCR(frame, mode: .refinement, roi: nil, allowPartial: false, bypassInterval: true)
        }
    }

    private func partialKey(_ frame: FrameEnvelope, mode: OCRMode) -> String {
        let context = OCRRequestContext(captureScale: frame.captureScale)
        return "\(generation):\(contentRevision):\(captureEpoch):\(String(describing: comparisonStreamIdentity)):\(frame.image.width)x\(frame.image.height):\(selectedOCRName):\(context.cacheIdentity):\(mode):\(String(reflecting: ocrSettings[mode])):\(translationDirection):\(includesEnglish):\(protectsNonSourceText):\(context.recognitionLanguageChoice):\(OCRPartialPreference.enabled()):\(OCRScrollPreference.enabled())"
    }

    private func planPartialOCR(_ frame: FrameEnvelope, mode: OCRMode, roi: CGRect?,
        origin: MirrorStatusOrigin, allowPartial: Bool, key: String,
        context: OCRRequestContext, diagnosticID: UUID?) -> (OCRPartialSnapshot, OCRRegionPlan)? {
        guard OCRPartialPreference.enabled() else { return nil }
        let started = DispatchTime.now().uptimeNanoseconds
        var reason = "not_automatic_update"
        var selected: OCRRegionPlan?
        defer {
            diagnostics.event("ocr.partial.plan", frame: diagnosticID, ["reason": reason,
                "strategy": selected == nil ? "full" : "partial", "regions": String(selected?.regions.count ?? 0),
                "seconds": String(Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9)])
        }
        guard allowPartial, origin == .automatic, roi == nil else { return nil }
        reason = "no_compatible_baseline"
        guard var snapshot = partialSnapshot, snapshot.key == key, snapshot.frameID <= frame.id else { return nil }
        reason = "unknown_damage"
        guard var dirty = frame.changedRegions else { return nil }
        if let scroll = frame.scrollPlan {
            guard scroll.alignedReference.frameID == snapshot.frameID else { reason = "stale_scroll_reference"; return nil }
            (snapshot, dirty) = scroll.project(snapshot, scale: frame.captureScale)
        } else if let required = fullComparisonAfterFrame, required <= frame.id {
            reason = "motion_requires_full"; return nil
        }
        reason = "uncalibrated_profile"
        let settings = ocrSettings[mode] ?? OCRSettings.defaultProfile(for: mode)
        guard context.provider == .yomi || settings == OCRSettings.defaultProfile(for: .realtime) else { return nil }
        reason = "cost_area_or_planning_budget"
        guard let plan = OCRRegionCost.plan(dirty: dirty, snapshot: snapshot,
            provider: context.provider, settings: settings, scale: frame.captureScale) else { return nil }
#if !LST_EXCLUDE_DEBUG_FEATURES
        if RefreshTrace.shared.isRecording {
            let removed = Set(plan.replaced)
            let boxes = snapshot.batch.lines.enumerated().map { index,line in
                RefreshTraceBox(OCRPartialSnapshot.pixels(line.normalizedRect,size:snapshot.size),kind:removed.contains(index) ? "invalidated":"reused",label:line.id.uuidString)
            } + plan.regions.map { RefreshTraceBox($0,kind:"planned") }
            RefreshTrace.shared.detail("ocr.plan",id:diagnosticID,fields:["referenceFrameID":String(snapshot.frameID)],boxes:boxes)
        }
#endif
        selected = plan; reason = "estimated_saving"
        return (snapshot, plan)
    }

    private func executeOCR(
        _ frame: FrameEnvelope, mode: OCRMode, roi: CGRect?, generation activeGeneration: Int,
        revision activeRevision: Int, origin: MirrorStatusOrigin, diagnosticID:UUID?, allowPartial: Bool, bypassInterval: Bool
    ) async {
#if !LST_EXCLUDE_DEBUG_FEATURES
        RefreshTrace.shared.taskStarted(diagnosticID)
        defer {
            RefreshTrace.shared.taskEnded(diagnosticID,cancelled:Task.isCancelled,
                superseded:generation != activeGeneration || contentRevision != activeRevision)
            RefreshTrace.shared.event("processing.finished",id:diagnosticID)
        }
#endif
        let key = partialKey(frame, mode: mode)
        let context = OCRRequestContext(captureScale: frame.captureScale)
        let requestSettings = ocrSettings[mode] ?? OCRSettings.defaultProfile(for: mode)
        let referenceKey = comparisonKey(frame)
        var candidateComparison = frame.comparison
        if OCRPartialPreference.enabled(), candidateComparison == nil, comparisonDisabledKey != referenceKey {
            candidateComparison = await comparisonWorker.compare(frame.image, frameID: frame.id, reference: nil).current
            if candidateComparison == nil { comparisonDisabledKey = referenceKey }
        }
        var nativePixels = frame.scrollPixels
        if OCRScrollPreference.enabled(), nativePixels == nil {
            nativePixels = await comparisonWorker.scroll(frame.image, frameID: frame.id, reference: nil,
                coarseReference: nil, coarseCurrent: nil, attempt: false).current
        }
        var appliedRegions: [CGRect]?
        var retainedTranslations: [UUID: String] = [:]
        var addedIDs: Set<UUID>?
        var batch: OCRService.RecognitionBatch
        do {
            let prepared = planPartialOCR(frame, mode: mode, roi: roi, origin: origin,
                allowPartial: allowPartial, key: key, context: context, diagnosticID: diagnosticID)
            guard !Task.isCancelled, generation == activeGeneration, contentRevision == activeRevision,
                  key == partialKey(frame, mode: mode) else { return }
            if usesPartialRefreshSchedule, !bypassInterval, origin == .automatic, partialRefreshSchedule.lastFull != nil,
               deferAutomaticOCR(frame, kind: prepared == nil ? .full : .partial, diagnosticID:diagnosticID) { return }
            if let (snapshot, plan) = prepared {
                partialRefreshSchedule.started(.partial, at: .now)
                let dirty = frame.changedRegions ?? []
                do {
                    var fresh: [OCRService.RecognitionBatch] = []
                    for region in plan.regions {
                        try Task.checkCancellation()
                        let result = try await performOCR(frame, mode: mode,
                            roi: OCRPartialSnapshot.normalized(region, size: snapshot.size),
                            purpose: .runtime, diagnosticID: diagnosticID, requestContext: context, requestSettings: requestSettings)
                        // An empty crop cannot distinguish deletion from a recognition miss.
                        // Verify with full OCR before removing previously recognized content.
                        if result.lines.isEmpty && plan.replaced.contains(where: {
                            region.intersects(OCRPartialSnapshot.pixels(snapshot.batch.lines[$0].normalizedRect, size: snapshot.size))
                        }) { throw OCRPartialError.emptyRecognition }
                        guard OCRRegionBoundary.accepts(result.lines, region: region, size: snapshot.size) else { throw OCRPartialError.boundary }
                        fresh.append(result)
                    }
                    let removed = Set(plan.replaced.map { snapshot.batch.lines[$0].id })
                    let kept = snapshot.batch.lines.filter { !removed.contains($0.id) }
                    let added = fresh.flatMap(\.lines)
                    addedIDs = Set(added.map(\.id))
                    appliedRegions = plan.regions
                    retainedTranslations = snapshot.translations.filter { !removed.contains($0.key) }
                    let keptDebug = snapshot.batch.debugItems.filter { item in
                        !plan.regions.contains { $0.intersects(OCRPartialSnapshot.pixels(item.normalizedRect, size: snapshot.size)) }
                    }
                    batch = OCRService.RecognitionBatch(lines: kept + added,
                        debugItems: keptDebug + fresh.flatMap(\.debugItems),
                        rawObservationCount: keptDebug.count + fresh.reduce(0) { $0 + $1.rawObservationCount },
                        missingCandidateCount: keptDebug.filter { $0.status == .noCandidate }.count + fresh.reduce(0) { $0 + $1.missingCandidateCount },
                        confidenceRejected: snapshot.batch.confidenceRejected.filter { rejected in
                            !plan.regions.contains { $0.intersects(OCRPartialSnapshot.pixels(rejected.normalizedRect, size: snapshot.size)) }
                        } + fresh.flatMap(\.confidenceRejected))
                    diagnostics.add("ocr-partial-plan.json", document: .init([
                        "dirtyPixels": dirty.map { [$0.minX, $0.minY, $0.width, $0.height] },
                        "regionsPixels": plan.regions.map { [$0.minX, $0.minY, $0.width, $0.height] }
                    ], estimatedBytes: (dirty.count + plan.regions.count) * 128), to: diagnosticID)
                    diagnostics.add("ocr-partial-replacement-ids.json", document: .init(plan.replaced.map {
                        snapshot.batch.lines[$0].id.uuidString
                    }, estimatedBytes: plan.replaced.count * 48), to: diagnosticID)
                    diagnostics.event("ocr.partial.prepared", frame: diagnosticID, [
                        "regions": String(plan.regions.count), "removed": String(removed.count),
                        "added": String(added.count), "retained": String(kept.count)])
                } catch {
                    try Task.checkCancellation()
                    diagnostics.event("ocr.partial.fallback", frame: diagnosticID, ["domain": (error as NSError).domain, "code": String((error as NSError).code)])
                    if usesPartialRefreshSchedule {
                        fullComparisonAfterFrame = frame.id
                        if origin == .automatic, deferAutomaticOCR(frame, kind: .full, diagnosticID:diagnosticID) { return }
                    }
                    partialRefreshSchedule.started(.full, at: .now)
                    batch = try await performOCR(frame, mode: mode, roi: nil, purpose: .runtime,
                        diagnosticID: diagnosticID, requestContext: context, requestSettings: requestSettings)
                }
            } else {
                diagnostics.event("ocr.partial.selection", frame: diagnosticID, ["strategy": "full"])
                partialRefreshSchedule.started(.full, at: .now)
                batch = try await performOCR(frame, mode: mode, roi: roi, purpose: .runtime,
                    diagnosticID: diagnosticID, requestContext: context, requestSettings: requestSettings)
            }
        } catch {
            guard !Task.isCancelled else { return }
            diagnostics.error(error,stage:"ocr",id:diagnosticID)
            logger.error("OCR failed: \(error.localizedDescription, privacy: .public)")
            if generation == activeGeneration, contentRevision == activeRevision {
                if !(error is CancellationError) {
                    reportFailure(error, stage: .ocr, userInitiated: origin == .userAction, frameID: frame.id)
                    if origin == .automatic, hybridOCR?.visionFailed(frameID: frame.id) != true {
                        continuity?.finish(frame.id, failed: true)
                    }
                }
            }
            return
        }
        guard !Task.isCancelled, generation == activeGeneration, contentRevision == activeRevision,
              key == partialKey(frame, mode: mode) else {
            diagnostics.event("result.discarded",frame:diagnosticID,["reason":"stale_ocr"])
            PerformanceProfiler.shared.increment("ocr.staleResult")
            return
        }

        let nextScrollReference: FrameComparisonImage?
        if OCRScrollPreference.enabled(), let nativePixels {
            if let appliedRegions, let old = scrollReference, old.key == referenceKey {
                nextScrollReference = await comparisonWorker.patchScrollReference(
                    frame.scrollPlan?.alignedReference ?? old.image, current: nativePixels, regions: appliedRegions)
            } else { nextScrollReference = nativePixels }
        } else { nextScrollReference = nil }
        guard !Task.isCancelled, generation == activeGeneration, contentRevision == activeRevision,
              key == partialKey(frame, mode: mode) else { return }
        failureDeduplicator.succeeded(.ocr)
        hybridOCR?.visionRecognized(frameID: frame.id)
        if let evidence = hybridOCR?.evidence, evidence.id == frame.id, context.provider == .vision,
           origin == .automatic, mode == .realtime {
            let result = HybridOCRReconciliation.merge(vision: batch, yomi: evidence.batch,
                size: CGSize(width: frame.image.width, height: frame.image.height), regions: appliedRegions,
                direction: translationDirection, includesEnglish: includesEnglish)
            batch = result.batch
            addedIDs?.subtract(result.replaced)
            addedIDs?.formUnion(result.added)
            diagnostics.event("ocr.hybrid.reconciled", frame: diagnosticID, ["frameID": String(frame.id),
                "replaced": String(result.replaced.count), "filled": String(result.added.count - result.replaced.count)])
        }
        let recognized = batch.lines
        if PresentationTrace.shared.enabled {
            PresentationTrace.shared.record("ocr.result", [
                "frame": frame.id, "mode": mode.rawValue,
                "lines": recognized.map { line in
                    [
                        "id": line.id.uuidString,
                        "rect": PresentationTrace.rect(line.normalizedRect),
                        "confidence": line.confidence
                    ] as [String: Any]
                }
            ])
        }
        let debugItems = batch.debugItems

        let languageStarted = DispatchTime.now().uptimeNanoseconds
        let languageSpan = PerformanceProfiler.shared.begin(
            .languageFiltering, frameID: frame.id, itemCount: recognized.count,
            characterCount: recognized.reduce(0) { $0 + $1.sourceText.count }
        )
        let lines = recognized.compactMap { original -> RecognizedLine? in
            var line = original
            line.translationSource = original.translationSource ?? EnglishSentencePolicy.classify(original.sourceText,
                direction: translationDirection, enabled: includesEnglish)
            return line.translationSource == .excluded ? nil : line
        }
        let requestProtection = protectsNonSourceText
        continuity?.recognizeOCR(lines, id: frame.id,
                                 bounds: CGRect(x: 0, y: 0, width: frame.image.width, height: frame.image.height))
        PerformanceProfiler.shared.end(languageSpan)
        diagnostics.event("ocr.language_filter",frame:diagnosticID,["seconds":String(Double(DispatchTime.now().uptimeNanoseconds-languageStarted)/1e9)])
        PerformanceProfiler.shared.increment("ocr.observations", by: recognized.count)
        PerformanceProfiler.shared.increment("ocr.sourceLanguageLines", by: lines.count)
        if mode == .realtime {
            lastRealtimeObservationCount = recognized.count
            lastRealtimeLines = lines
        }

        showProcessingStatus(
            .translating(completed: 0, total: lines.count), frameID: frame.id, origin: origin
        )

        let retained = lines.compactMap { line in
            retainedTranslations[line.id].map { TranslationResult(line: line, translated: $0) }
        }
        func commitPartialState(_ translations: [TranslationResult]) {
            guard !Task.isCancelled, key == partialKey(frame, mode: mode) else { return }
            guard OCRPartialPreference.enabled() else {
                partialSnapshot = nil
                comparisonReference = nil
                scrollReference = nil
                return
            }
            let translated = Dictionary(uniqueKeysWithValues: translations.map { ($0.line.id, $0.translated) })
            if partialSnapshot?.frameID == frame.id, partialSnapshot?.key == key {
                partialSnapshot?.translations = translated
                return
            }
            partialSnapshot = OCRPartialSnapshot(batch: batch, key: key, frameID: frame.id,
                size: CGSize(width: frame.image.width, height: frame.image.height), scale: frame.captureScale,
                translations: translated, previous: frame.scrollPlan == nil ? partialSnapshot : nil)
            recognitionReference = .init(id: frame.id, image: frame.image, samples: frame.samples)
            if let candidateComparison {
                if let appliedRegions, var reference = comparisonReference, reference.key == referenceKey {
                    reference.image = frame.scrollPlan?.comparison ?? reference.image
                    reference.image.apply(candidateComparison, inside: appliedRegions)
                    comparisonReference = reference
                } else { comparisonReference = (referenceKey, candidateComparison) }
            } else { comparisonReference = nil }
            scrollReference = nextScrollReference.map { (referenceKey, $0) }
            if (addedIDs == nil || frame.scrollPlan != nil), let required = fullComparisonAfterFrame, required <= frame.id { fullComparisonAfterFrame = nil }
            diagnostics.event("ocr.partial.committed", frame: diagnosticID, ["kind": addedIDs == nil ? "full" : "partial",
                "strategy": addedIDs == nil ? "full" : (frame.scrollPlan == nil ? "partial" : "scroll"),
                "frameID": String(frame.id), "lines": String(batch.lines.count)])
        }
        let presenter = usesOCRPreview ? ocrProjection : nil
        var completed = retained
        completed.reserveCapacity(lines.count)
        var flush: Task<Void, Never>?
        defer { flush?.cancel() }

        func publish(final: Bool) {
            let byID = Dictionary(uniqueKeysWithValues: completed.map { ($0.line.id, $0.translated) })
            let items = makeMirrorItems(frameID: frame.id, recognizedLines: recognized, translations: completed.map {
                MirrorTranslation(frameID: frame.id, line: $0.line, translatedText: $0.translated)
            })
            let debug = debugItems.map { item in
                guard item.status == .translationPending else { return item }
                let text = byID[item.id]
                guard final || text != nil else { return item }
                return OCRDebugItem(id: item.id, status: text == nil ? .translationFailed : .success,
                    rawText: item.rawText, confidence: item.confidence, recognitionLanguages: item.recognitionLanguages,
                    translatedText: text, normalizedRect: item.normalizedRect)
            }
            let result = MirrorFrame(image: frame.image, translatedItems: items, ocrDebugItems: debug,
                                     frameID: frame.id, ocrProvider: context.provider)
            if let presenter {
                presenter.submit(.init(frame: result, final: final, complete: final && completed.count == lines.count))
            } else {
                display(result)
                if usesAutomaticHybrid, final {
                    ocrProjection?.submit(.init(frame: result, final: true, complete: completed.count == lines.count))
                }
            }
        }

        // Child tasks inherit cancellation. Old scene requests leave the
        // broker even when the underlying framework batch is already running.
        await withTaskGroup(of: TranslationResult?.self) { group in
            for line in lines where addedIDs?.contains(line.id) ?? true {
                group.addTask {
                    await self.translateOCRLine(line, protection: requestProtection, diagnosticID: diagnosticID)
                }
            }
            var finished = retained.count
            while let next = await group.next() {
                guard !Task.isCancelled, generation == activeGeneration, contentRevision == activeRevision,
                      key == partialKey(frame, mode: mode) else { group.cancelAll(); return }
                finished += 1
                if let next {
                    completed.append(next)
                    if presenter != nil, finished < lines.count, flush == nil {
                        let sequence = ocrTaskSequence
                        flush = Task { @MainActor in
                            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                            guard self.ocrTaskSequence == sequence, self.ocrProjection === presenter,
                                  self.contentRevision == activeRevision else { return }
                            publish(final: false)
                            flush = nil
                        }
                    }
                }
                showProcessingStatus(.translating(completed: finished, total: lines.count),
                                     frameID: frame.id, origin: origin)
            }
        }
        guard !Task.isCancelled, generation == activeGeneration, contentRevision == activeRevision,
              key == partialKey(frame, mode: mode) else { return }
        commitPartialState(completed)
        if let hybridOCR {
            for result in completed { hybridOCR.remember(result.line, translation: result.translated) }
            diagnostics.event("ocr.hybrid.confirmed", frame: diagnosticID, ["frameID": String(frame.id),
                "translated": String(completed.count), "failures": String(lines.count - completed.count)])
        }
        publish(final: true)
        showProcessingStatus(.completed(failures: lines.count - completed.count), frameID: frame.id, origin: origin)
        if lines.contains(where: { $0.translationSource == .english }),
           (broker as? TranslationBroker)?.englishBroker?.preparationError != nil {
            reportFailure(TranslatorError.englishLanguageModelUnavailable, stage: .translation, userInitiated: origin == .userAction)
        } else if !lines.isEmpty && completed.isEmpty {
            reportFailure(nil, stage: .translation, userInitiated: origin == .userAction)
        } else { failureDeduplicator.succeeded(.translation) }
        PerformanceProfiler.shared.increment(presenter == nil ? "mirror.atomicFrame" : "mirror.progressiveFrame")
        PerformanceProfiler.shared.recordElapsed(.endToEnd, startedAt: frame.receivedAt, frameID: frame.id,
            itemCount: completed.count, mode: presenter == nil ? "mirror" : MirrorUpdateStyle.progressive.rawValue)
        recordDebugCaptureText(frameID: frame.id, mode: mode, recognizedLines: recognized,
                               translatableLines: lines, translations: completed)
    }

    private func translateOCRLine(_ line: RecognizedLine, protection: Bool, diagnosticID: UUID?) async -> TranslationResult? {
        do {
            try Task.checkCancellation()
            let started = Date()
            let translated = try await DiagnosticTaskScope.$context.withValue(
                diagnosticID.map { DiagnosticFrameContext(diagnostics, id: $0) }) {
                try await broker.translate(line.sourceText, options: .init(protectsNonSourceText: protection,
                    context: "ocr", sourceLanguage: line.translationSource ?? .primary))
            }
            try Task.checkCancellation()
            diagnostics.add("translation-\(line.id).json", document: .init(
                ["source": line.sourceText, "translation": translated, "status": "translated",
                 "seconds": String(Date().timeIntervalSince(started))],
                estimatedBytes: (line.sourceText.utf8.count + translated.utf8.count) * 4 + 256), to: diagnosticID)
            return TranslationResult(line: line, translated: translated)
        } catch {
            guard !Task.isCancelled else { return nil }
            diagnostics.error(error, stage: "translation", id: diagnosticID)
            diagnostics.add("translation-\(line.id).json", document: .init(
                ["source": line.sourceText, "status": "failed", "error": String(describing: error)],
                estimatedBytes: line.sourceText.utf8.count * 4 + 4096), to: diagnosticID)
            PerformanceProfiler.shared.increment("translation.lineFailure")
            PerformanceProfiler.shared.increment("translation.failure")
            return nil
        }
    }

}

private enum SessionCollectionFailure: Error { case failed }
