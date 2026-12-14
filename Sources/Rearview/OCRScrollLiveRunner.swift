#if !LST_EXCLUDE_DEBUG_FEATURES
import AppKit

/// Replays deterministic capture images at 12fps through the real coordinator,
/// OCR engines and output sink. Excludes OS capture and native translation cost.
@MainActor enum OCRScrollLiveRunner {
    private final class Capture: SessionCaptureProvider, @unchecked Sendable {
        var callback: (@Sendable (CGImage, UInt64, UInt64, Double) -> Void)?
        func start(displayID: CGDirectDisplayID, screenFrame: CGRect, backingScale: CGFloat,
                   selection: CGRect, target: CaptureTarget, policy: CapturePolicy,
                   onFrame: @escaping @Sendable (CGImage, UInt64, UInt64, Double) -> Void) async throws { callback = onFrame }
        func update(policy: CapturePolicy) async throws {}
        func updateRegion(selection: CGRect, screenFrame: CGRect, backingScale: CGFloat, displayID: CGDirectDisplayID?) async throws {}
        func updateTarget(displayID: CGDirectDisplayID, target: CaptureTarget) async throws {}
        func stop() async { callback = nil }
        func emit(_ image: CGImage, id: UInt64) { callback?(image, id, DispatchTime.now().uptimeNanoseconds, 2) }
    }
    private final class Resolver: SessionTargetResolver {
        func applications(for selection: CGRect, on screen: NSScreen) async throws -> [CaptureApplication] { [] }
        func resolveTarget(for selection: CGRect, on screen: NSScreen) async throws -> CaptureTargetResolution {
            .init(target: .allContent,candidate: nil)
        }
    }
    private final class Translator: SessionTranslationProvider {
        func setDirection(_ direction: TranslationDirection) {}
        func setProtectsNonSourceText(_ enabled: Bool) {}
        func translate(_ source: String) async throws -> String { source }
        func translate(_ source: String, options: TranslationRequestOptions) async throws -> String { source }
    }
    private final class Output: SessionOutputSink {
        var frames: [[String: Any]] = []
        var latestID: UInt64 = 0
        var times: [UInt64: UInt64] = [:]
        func display(_ frame: MirrorFrame) {
            latestID = frame.frameID
            let elapsed = times[frame.frameID].map { OCRScrollVerificationRunner.milliseconds($0) } ?? -1
            frames.append(["id":frame.frameID,"milliseconds":elapsed,"items":frame.translatedItems.count])
        }
        func showProcessingStatus(_ status: MirrorProcessingStatus, frameID: UInt64) {}
        func cancelProcessingStatus() {}
    }
    static func run() async -> Int32 {
        let defaults = UserDefaults.standard
        let keys = OCRProfile.resetKeys + [ OCRScrollPreference.key, OCRProvider.defaultsKey,
            RefinementOCRPolicy.automaticStrategyKey, RefreshMode.defaultsKey,
            OCRProviderSettings.intervalKey(for: .vision), OCRProviderSettings.intervalKey(for: .yomi),
            OCRProviderSettings.partialIntervalKey(for: .vision), OCRProviderSettings.partialIntervalKey(for: .yomi)]
        // Launch arguments override UserDefaults reads, but are not user preferences.
        guard let domain = Bundle.main.bundleIdentifier else { return 1 }
        let stored = defaults.persistentDomain(forName: domain) ?? [:]
        let saved = keys.map { stored[$0] }
        defer { for (key,value) in zip(keys,saved) {
            if let value { defaults.set(value,forKey:key) } else { defaults.removeObject(forKey:key) }
        } }
        var active: SessionCoordinator?
        do {
            guard let index = CommandLine.arguments.firstIndex(of: "--verify-scroll-live"),
                  index+1 < CommandLine.arguments.count, let screen = NSScreen.main else { return 2 }
            let destination = URL(fileURLWithPath: CommandLine.arguments[index+1])
            try FileManager.default.createDirectory(at: destination,withIntermediateDirectories: true)

            for provider in OCRProvider.allCases {
                defaults.set(500,forKey: OCRProviderSettings.intervalKey(for:provider))
                defaults.set(provider == .vision ? 100 : 50,forKey: OCRProviderSettings.partialIntervalKey(for:provider))
            }
            defaults.set(OCRExecutionStrategy.realtimeImmediately.rawValue,forKey: RefinementOCRPolicy.automaticStrategyKey)
            var reports: [[String:Any]] = []
            let cases: [(String,[Int],Bool,Bool)] = [
                ("small-reverse",[240,220,200,180,200,220,240,220,200,180],false,false),
                ("fast",[240,300,360,420,480,540,600,660,720,780],false,false),
                ("repeated",[240,260,280,300,320,340,360,380,400,420],true,false),
                ("fixed-edit",[240,260,280,300,320,340,360,380,400,420],false,true)]
            let smoke = CommandLine.arguments.contains("--refresh-trace-smoke")
            for (name,offsets,repeated,changed) in cases where !smoke || name == "small-reverse" {
                // Render outside the timed capture/processing phase.
                let images = offsets.enumerated().map { index, offset in
                    OCRScrollFixture.image(offset: offset,repeated: repeated,changed: changed && index >= 4)
                }
                for provider in OCRProvider.allCases {
                    provider.save()
                    defaults.set(true,forKey: OCRPartialPreference.key)
                    for enabled in (smoke ? [true] : [false,true]) {
                        defaults.set(enabled,forKey: OCRScrollPreference.key)
                        let capture = Capture(), output = Output()
                        let coordinator = SessionCoordinator(broker: Translator(),capture: capture,targetResolver: Resolver(),
                            outputSink: output,createsOutputWindow: false,initialTranslationDirection: .japaneseToKorean,
                            initialTextExtractionMode: .ocr)
                        active = coordinator
                        try await coordinator.start(screen: screen,
                            selection: CGRect(x: screen.frame.minX+20,y: screen.frame.minY+20,width:1200,height:800),
                            mirrorUpdateStyle: .atomic,captureTarget: .allContent)
                        coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
                        output.times[1] = DispatchTime.now().uptimeNanoseconds; capture.emit(images[0],id:1)
                        let initialDeadline = ContinuousClock.now + .seconds(10)
                        while (output.latestID != 1 || !coordinator.automaticOCRSettled), ContinuousClock.now < initialDeadline {
                            try await Task.sleep(for:.milliseconds(10))
                        }
                        guard output.latestID == 1 else { throw CocoaError(.coderReadCorrupt) }
                        output.frames = []
                        let cpu = OCRScrollVerificationRunner.cpuMilliseconds(), started = DispatchTime.now().uptimeNanoseconds
                        let clock = ContinuousClock(), epoch = ContinuousClock.now
                        for i in 1..<images.count {
                            try await clock.sleep(until: epoch + .nanoseconds(Int64(i)*83_333_333))
                            output.times[UInt64(i+1)] = DispatchTime.now().uptimeNanoseconds
                            capture.emit(images[i],id:UInt64(i+1))
                        }
                        let deadline = ContinuousClock.now + .seconds(10)
                        while (output.latestID != UInt64(images.count) || !coordinator.automaticOCRSettled), ContinuousClock.now < deadline {
                            try await Task.sleep(for:.milliseconds(10))
                        }
                        let events = coordinator.diagnosticSnapshot().events
                        reports.append(["case":name,"provider":provider.rawValue,"enabled":enabled,
                            "frames":output.frames,"completed":output.latestID == UInt64(images.count),
                            "wallMS":OCRScrollVerificationRunner.milliseconds(started),
                            "cpuMS":OCRScrollVerificationRunner.cpuMilliseconds()-cpu,
                            "fullIntervalMS":OCRProviderSettings.load(provider:provider).minimumIntervalMilliseconds,
                            "partialIntervalMS":OCRProviderSettings.partialInterval(provider:provider),
                            "partialUpdates":events.filter {$0.name == "ocr.partial.prepared"}.count,
                            "fullUpdates":events.filter {$0.name == "ocr.partial.selection" && $0.fields["strategy"] == "full"}.count-1,
                            "approvedScrolls":events.filter {$0.name == "ocr.scroll.comparison" && $0.fields["accepted"] == "true"}.count,
                            "fallbacks":events.filter {$0.name == "ocr.partial.fallback"}.count])
                        await coordinator.stop(); coordinator.disposeOutputWindows(); active = nil
                        try JSONSerialization.data(withJSONObject:["runs":reports,"captureFPS":12,
                            "capture":"deterministic image replay; excludes OS capture cost","translation":"local echo stub"],
                            options:[.prettyPrinted,.sortedKeys]).write(to:destination.appendingPathComponent("live.json"))
                    }
                }
            }
            print(destination.path); return 0
        } catch {
            if let active { await active.stop(); active.disposeOutputWindows() }
            fputs("Scroll replay failed: \(error)\n",stderr); return 1
        }
    }
}
#endif
