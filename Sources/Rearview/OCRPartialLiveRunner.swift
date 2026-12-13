#if !LST_EXCLUDE_DEBUG_FEATURES
import AppKit
@preconcurrency import ScreenCaptureKit

/// Developer harness: real product capture/OCR/merge, deterministic local translation stub.
/// It measures OCR response, not native translation quality or latency.
@MainActor enum OCRPartialLiveRunner {
    private final class Translator: SessionTranslationProvider {
        func setDirection(_ direction: TranslationDirection) {}
        func setProtectsNonSourceText(_ enabled: Bool) {}
        func translate(_ source: String) async throws -> String { source }
        func translate(_ source: String, options: TranslationRequestOptions) async throws -> String { source }
    }
    private final class Output: SessionOutputSink {
        var frames: [[String: Any]] = []
        var image: CGImage?
        func display(_ frame: MirrorFrame) {
            image = frame.image
            frames.append(["frameID": frame.frameID, "displayedAt": DispatchTime.now().uptimeNanoseconds,
                "items": frame.translatedItems.count, "ids": frame.translatedItems.map { $0.id.uuidString }])
        }
        func showProcessingStatus(_ status: MirrorProcessingStatus, frameID: UInt64) {}
        func cancelProcessingStatus() {}
    }
    static func run() async -> Int32 {
        let defaults = UserDefaults.standard
        let keys = OCRProfile.resetKeys + [ OCRProvider.defaultsKey, RefinementOCRPolicy.automaticStrategyKey,
            CapturePolicy.targetFPSKey, "realtimeOCRIntervalMilliseconds", "ocr.yomi.minimumIntervalMilliseconds", RefreshMode.defaultsKey]
        // Launch arguments override UserDefaults reads, but are not user preferences.
        guard let domain = Bundle.main.bundleIdentifier else { return 1 }
        let stored = defaults.persistentDomain(forName: domain) ?? [:]
        let saved = keys.map { stored[$0] }
        defer { for (key, value) in zip(keys, saved) { if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) } } }
        var active: SessionCoordinator?
        do {
            let args = CommandLine.arguments
            guard let index = args.firstIndex(of: "--verify-partial-live"), index + 2 < args.count,
                  let pid = Int32(args[index + 1]), let screen = NSScreen.main else { return 2 }
            let destination = URL(fileURLWithPath: args[index + 2])
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let window = content.windows.filter({ $0.owningApplication?.processID == pid }).max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }),
                  let display = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { return 1 }
            defaults.set(12, forKey: CapturePolicy.targetFPSKey)
            defaults.set(100, forKey: "realtimeOCRIntervalMilliseconds")
            defaults.set(100, forKey: "ocr.yomi.minimumIntervalMilliseconds")
            defaults.set(OCRExecutionStrategy.realtimeImmediately.rawValue, forKey: RefinementOCRPolicy.automaticStrategyKey)
            var reports: [[String: Any]] = []
            for provider in OCRProvider.allCases {
                for enabled in [false, true] {
                    provider.save(); defaults.set(enabled, forKey: OCRPartialPreference.key)
                    let output = Output()
                    let coordinator = SessionCoordinator(broker: Translator(), outputSink: output,
                        createsOutputWindow: false, initialTranslationDirection: .japaneseToKorean, initialTextExtractionMode: .ocr)
                    active = coordinator
                    let selection = appKitSelectionRect(for: window.frame, screenFrame: screen.frame, displayBounds: CGDisplayBounds(display))
                    try await coordinator.start(screen: screen, selection: selection, mirrorUpdateStyle: .atomic,
                        captureTarget: args.contains("--application-capture") ? .application(.init(processID: pid, bundleIdentifier: window.owningApplication?.bundleIdentifier ?? "fixture",
                            name: "Partial OCR Fixture", anchorWindowID: window.windowID, anchorWindowFrame: window.frame)) : .allContent)
                    coordinator.setRefreshMode(.automatic); coordinator.setPaused(false)
                    try await Task.sleep(for: .seconds(12))
                    coordinator.setPaused(true)
                    try await Task.sleep(for: .milliseconds(150))
                    if let image = output.image {
                        try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: destination.appendingPathComponent("\(provider.rawValue)-\(enabled).png"))
                    }
                    let snapshot = coordinator.diagnosticSnapshot()
                    let events = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot.events))
                    reports.append(["provider": provider.rawValue, "partialEnabled": enabled,
                        "frames": output.frames, "events": events])
                    await coordinator.stop(); active = nil
                    try JSONSerialization.data(withJSONObject: ["runs": reports, "translation": "local echo stub", "captureFPS": 12], options: [.prettyPrinted, .sortedKeys])
                        .write(to: destination.appendingPathComponent("live.json"), options: .atomic)
                }
            }
            print(destination.path); return 0
        } catch {
            if let active { await active.stop() }
            fputs("Partial live verification failed: \(error)\n", stderr); return 1
        }
    }
}
#endif
