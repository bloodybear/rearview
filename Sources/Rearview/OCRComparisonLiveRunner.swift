#if !LST_EXCLUDE_DEBUG_FEATURES
import AppKit
import Darwin
@preconcurrency import ScreenCaptureKit
@preconcurrency import Translation

/// A burst of full OCR requests can evict its first captures from the
/// diagnostic ring before the final audit. Keep just the events used by
/// the benchmark for the duration of this run. The app's limits stay fixed.
struct OCRBurstTimeline {
    private var retained: [DiagnosticEvent] = []
    private(set) var lastSequence: UInt64 = 0
    private(set) var incomplete = false

    mutating func record(_ event: DiagnosticEvent) {
        guard event.sequence > lastSequence else { return }
        if lastSequence > 0, event.sequence != lastSequence + 1 { incomplete = true }
        lastSequence = event.sequence
        switch event.name {
        case "session.start", "capture.received", "change.analyzed", "display.drawn",
             "ocr.preview.drawn", "ocr.request", "ocr.hybrid.yomi",
             "ocr.comparison", "ocr.scroll.comparison":
            retained.append(event)
        default: break
        }
    }

    func merging(_ recent: [DiagnosticEvent]) -> [DiagnosticEvent] {
        guard let first = recent.first else { return retained }
        return Array(retained.prefix { $0.sequence < first.sequence }) + recent
    }
}

/// Controlled A/B: source changes -> installed native translation -> actual mirror draw.
@MainActor enum OCRComparisonLiveRunner {
    private final class Output: SessionOutputSink {
        var current: MirrorFrame?
        var observe: ((MirrorFrame) -> Void)?
        func display(_ frame: MirrorFrame) { current = frame; observe?(frame) }
        func showProcessingStatus(_ status: MirrorProcessingStatus, frameID: UInt64) {}
        func cancelProcessingStatus() {}
    }
    private final class Echo: SessionTranslationProvider {
        func setDirection(_ direction: TranslationDirection) {}
        func setProtectsNonSourceText(_ enabled: Bool) {}
        func translate(_ source: String) async throws -> String { source }
        func translate(_ source: String, options: TranslationRequestOptions) async throws -> String { source }
    }
    private struct BurstInput: Sendable { let index: Int; let serial: Int; let changed: Bool; let payload: Data }
    private struct BurstRecord: Sendable { let input: BurstInput; let started: UInt64; let lateMS: Double }
    private struct BurstProduction: Sendable { let records: [BurstRecord]; let ended: UInt64; let cpu: Double }
    static func run() async -> Int32 {
        guard #available(macOS 26.0, *) else { return 1 }
        let defaults = UserDefaults.standard
        let profileKeys = [OCRMode.realtime, .refinement].flatMap { mode in
            ["engine", "level", "minimumTextHeight", "revision", "languageCorrection", "autoLanguage", "imageScale"].map { "ocr.\(mode.rawValue)." + $0 }
        }
        let keys = profileKeys + OCRProfile.resetKeys + [OCRProviderSettings.visionPartialIntervalKey, OCRProviderSettings.partialIntervalKey, OCRPartialPreference.key, OCRProvider.defaultsKey, RefinementOCRPolicy.automaticStrategyKey,
            CapturePolicy.targetFPSKey, MirrorFollowsSelectionSize.defaultsKey, TranslationDisplayMode.defaultsKey, MirrorDockingState.defaultsKey, MirrorDockingState.undockedFrameKey, "realtimeOCRIntervalMilliseconds", "ocr.yomi.minimumIntervalMilliseconds", RefreshMode.defaultsKey]
        // Launch arguments override UserDefaults reads, but are not user preferences.
        guard let domain = Bundle.main.bundleIdentifier else { return 1 }
        let stored = defaults.persistentDomain(forName: domain) ?? [:]
        let saved = keys.map { stored[$0] }
        defer {
            for (key,value) in zip(keys,saved) {if let value {defaults.set(value,forKey:key)} else {defaults.removeObject(forKey:key)}}
            defaults.synchronize()
        }
        var coordinator: SessionCoordinator?
        var installed: TranslationSession?
        var translationWorker: Task<Void,Never>?
        do {
            let args = CommandLine.arguments
            guard let i=args.firstIndex(of:"--verify-comparison-live"),i+3<args.count,
                  let pid=Int32(args[i+1]),let screen=NSScreen.main else { return 2 }
            let control=URL(fileURLWithPath:args[i+2]),root=URL(fileURLWithPath:args[i+3])
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            func option(_ name: String, _ fallback: Int) -> Int {
                guard let i = args.firstIndex(of: name), i+1 < args.count, let value = Int(args[i+1]) else { return fallback }
                return value
            }
            let interval = option("--interval", 500), repetitions = option("--repeats", 12)
            let burstPeriodMS = option("--burst-period-ms", 150)
            guard (50...500).contains(burstPeriodMS) else { throw CocoaError(.coderInvalidValue) }
            let verifyRevisions = args.contains("--burst-period-ms") && args.contains("--fresh-text")
            let partialInterval = option("--partial-interval", OCRProviderSettings.defaultPartialIntervalMilliseconds)
            defaults.set(min(2000,max(0,partialInterval)),forKey:OCRProviderSettings.partialIntervalKey)
            defaults.set(min(2000,max(0,partialInterval)),forKey:OCRProviderSettings.visionPartialIntervalKey)
            let compact = args.contains("--compact-document"), freshText = args.contains("--fresh-text")
            let scenario = args.firstIndex(of:"--scenario").flatMap { $0+1<args.count ? args[$0+1] : nil } ?? "distant"
            let periodMS = freshText ? 2000 : 1000
            let document = args.contains("--document")
            let stress = args.contains("--stress-document")
            let native = !args.contains("--echo")
            let content=try await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly:true)
            guard let window=content.windows.filter({$0.owningApplication?.processID==pid}).max(by:{$0.frame.width*$0.frame.height<$1.frame.width*$1.frame.height}),
                  let display=(screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { return 1 }

            let fps = min(CapturePolicy.targetFPSRange.upperBound, max(CapturePolicy.targetFPSRange.lowerBound, option("--capture-fps", 12)))
            let overlay = args.contains("--overlay")
            let hybrid = args.contains("--hybrid-only")
            let progressive = args.contains("--progressive")
            defaults.set(fps,forKey:CapturePolicy.targetFPSKey)
            defaults.set(interval,forKey:"realtimeOCRIntervalMilliseconds");defaults.set(hybrid ? option("--yomi-interval",250) : interval,forKey:"ocr.yomi.minimumIntervalMilliseconds")
            defaults.set(OCRExecutionStrategy.realtimeImmediately.rawValue,forKey:RefinementOCRPolicy.automaticStrategyKey)
            if document { defaults.set(false,forKey:MirrorFollowsSelectionSize.defaultsKey) }
            var serial=Int(Date().timeIntervalSince1970)*1000, rows:[[String:Any]]=[], runs:[[String:Any]]=[]
            func commandData(_ changed:Bool) throws -> Data {
                serial += 1
                let last = document ? (stress ? 239 : (compact ? 39 : 43)) : (args.contains("--dense") ? 51 : 25)
                let ids = scenario == "sentence" ? [0] : (scenario == "broad" ? Array(0...last) : (scenario == "many" ? [0,3,7,last/2,last-3,last] : [0,last]))
                var state:[String:Any] = ["serial":serial,"font":document ? (stress ? 14 : 16) : (args.contains("--dense") ? 12:18),"kind":scenario == "scroll" && changed ? "scroll":"sentence","rows":changed ? ids:[]]
                if scenario == "add-delete" {state["empty"] = changed ? [2,3,4]:[]}
                if freshText && changed {state["revision"] = serial % 1000}
                return try JSONSerialization.data(withJSONObject:state)
            }
            func command(_ changed:Bool) async throws -> UInt64 {
                let payload = try commandData(changed)
                let start = DispatchTime.now().uptimeNanoseconds
                try payload.write(to:control,options:.atomic)
                return start
            }
            func write() throws {
                try JSONSerialization.data(withJSONObject:["rows":rows,"runs":runs,"nativeTranslation":native,"progressive":progressive,
                    "direction":"ja-ko","protectsNonSourceText":TranslationTextProtection.load(),"captureFPS":fps,"overlay":overlay,"minimumIntervalMS":interval,"partialMinimumIntervalMS":partialInterval,"legacySchedule":args.contains("--legacy-ocr-schedule"),"scenario":scenario,"freshText":freshText,"compact":compact,"changePeriodMS":periodMS, "document":document, "stress":stress, "mirrorSizePoints":document ? [1100,650] : [], "repetitions":repetitions,
                    "burstPeriodMS":burstPeriodMS, "sensitivity":ChangeSensitivity.load().rawValue,
                    "scrollEnabled":OCRScrollPreference.enabled(),
                    "hybridTiming":try JSONSerialization.jsonObject(with:JSONEncoder().encode(HybridTiming.load())),
                    "profile":"\(FrameComparisonProfile.divisor):\(FrameComparisonProfile.threshold)"],options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("live.json"),options:.atomic)
            }
            let partialModes: [Bool]
            switch (args.contains("--only-enabled"), args.contains("--only-disabled")) {
            case (true, true): throw CocoaError(.coderInvalidValue)
            case (true, false): partialModes = [true]
            case (false, true): partialModes = [false]
            case (false, false): partialModes = [false, true]
            }
            for provider in OCRProvider.allCases where !args.contains("--yomi-only") || provider == .yomi {
                if (args.contains("--vision-only") || hybrid) && provider != .vision { continue }
                let choice = hybrid ? OCRProviderChoice.hybrid : (provider == .vision ? .vision : .yomi)
                for enabled in partialModes {
                    choice.save()
                    for mode in [OCRMode.realtime, .refinement] { OCRSettings.defaultProfile(for: mode).save(mode: mode) }
                    if hybrid {
                        let plan: HybridTiming = args.contains("--responsive") ? .responsive :
                            (args.contains("--efficient") ? .efficient : .balanced)
                        HybridTiming(full: interval, partial: partialInterval, previewFull: option("--yomi-interval", 250),
                                     previewPartial: partialInterval, previewFloor: plan.previewFloor,
                                     localDelay: plan.localDelay, motionDelay: plan.motionDelay).save(to: defaults)
                    }
                    defaults.set(enabled,forKey:OCRPartialPreference.key)
                    guard OCRPartialPreference.enabled() == enabled else { throw CocoaError(.coderInvalidValue) }
                    _ = try await command(false)
                    try await Task.sleep(for:.milliseconds(250))
                    let broker: any SessionTranslationProvider
                    if native {
                        let translation=TranslationBroker(direction:.japaneseToKorean,protectsNonSourceText:TranslationTextProtection.load())
                        let session:TranslationSession
                        if #available(macOS 26.4,*) {session=TranslationSession(installedSource:Locale.Language(identifier:"ja"),target:Locale.Language(identifier:"ko"),preferredStrategy:TranslationStrategyPolicy.preferred())}
                        else {session=TranslationSession(installedSource:Locale.Language(identifier:"ja"),target:Locale.Language(identifier:"ko"))}
                        installed=session;translationWorker=Task { await translation.run(session:session) }
                        let deadline=ContinuousClock.now + .seconds(20)
                        while !translation.isReadyForTranslation,translation.preparationError==nil,ContinuousClock.now<deadline {try await Task.sleep(for:.milliseconds(20))}
                        guard translation.isReadyForTranslation else {
                            fputs("Native translation not ready: \(String(describing: translation.preparationError))\n",stderr)
                            throw CocoaError(.coderValueNotFound)
                        }
                        broker=translation
                    } else {broker=Echo()}
                    let output=Output(), c=SessionCoordinator(broker:broker,outputSink:output,createsOutputWindow:true,
                        initialTranslationDirection:.japaneseToKorean,initialTextExtractionMode:.ocr)
                    coordinator=c
                    NSApplication.shared.setActivationPolicy(.regular)
                    try await c.start(screen:screen,selection:appKitSelectionRect(for:window.frame,screenFrame:screen.frame,displayBounds:CGDisplayBounds(display)),initialDockingState:document ? .undocked : nil, initialDisplayMode:overlay ? .overlay : (document ? .mirror : nil), mirrorUpdateStyle:progressive ? .progressive : .atomic,
                        captureTarget:.application(.init(processID:pid,bundleIdentifier:window.owningApplication?.bundleIdentifier ?? "fixture",name:"Comparison Fixture",anchorWindowID:window.windowID,anchorWindowFrame:window.frame)))
                    if document && !overlay {
                        c.setMirrorFollowsSelectionSize(false)
                        for case let window as TranslationMirrorWindow in NSApplication.shared.windows {
                            window.setFrame(NSRect(x:screen.visibleFrame.maxX-1120,y:screen.visibleFrame.maxY-700,width:1100,height:650),display:true)
                        }
                    }
                    c.setRefreshMode(.automatic);c.setPaused(false)
                    let startDeadline=ContinuousClock.now + .seconds(15)
                    while output.current == nil || (progressive && !c.automaticOCRSettled), ContinuousClock.now < startDeadline {try await Task.sleep(for:.milliseconds(20))}
                    guard output.current != nil, !progressive || c.automaticOCRSettled else {
                        throw CocoaError(.coderValueNotFound)
                    }
                    func cpu() -> Double {
                        var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
                        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec)/1e6
                    }
                    let idleStart = DispatchTime.now().uptimeNanoseconds, idleCPU = cpu()
                    try await Task.sleep(for: .seconds(1))
                    let idlePercent = (cpu()-idleCPU)/(Double(DispatchTime.now().uptimeNanoseconds-idleStart)/1e9)*100
                    let firstReceived = c.diagnosticEventsForMeasurement.first(where: {$0.name == "capture.received"}).flatMap { UInt64($0.fields["receivedAt"] ?? "") } ?? idleStart
                    let now = DispatchTime.now().uptimeNanoseconds
                    let anchor = firstReceived + UInt64(ceil(Double(now-firstReceived)/1e9)+2)*1_000_000_000
                    let offsets: [UInt64] = [7,41,73,23,59,13,67,31,79,47,3,53]
                    let target=CGRect(x:25/window.frame.width,y:(scenario == "scroll" ? 0:30)/window.frame.height,width:475/window.frame.width,height:(scenario == "scroll" ? 55 : (document ? (stress ? 20 : 25) : (args.contains("--dense") ? 23:35)))/window.frame.height)
                    for iteration in -2..<repetitions {
                        // Input schedule is independent of the previous draw latency and
                        // dithered across the 12fps capture period, identically in both modes.
                        let targetTime = anchor + UInt64(iteration+2)*UInt64(periodMS)*1_000_000 + offsets[(iteration+2)%offsets.count]*1_000_000
                        let now = DispatchTime.now().uptimeNanoseconds
                        if targetTime > now { try await Task.sleep(for: .nanoseconds(Int64(targetTime-now))) }
                        let before=output.current!.frameID, changed=iteration.isMultiple(of:2)
                        let inputCPUStart = cpu()
                        let started=try await command(changed)
                        let deadline=ContinuousClock.now + .seconds(8)
                        var drawnAt:Double?, frameID:UInt64?, submittedAt:Double?
                        while ContinuousClock.now<deadline {
                            if let frame=output.current,frame.frameID>before,
                               frame.ocrDebugItems.contains(where:{(!progressive || $0.status == .success) && target.intersects($0.normalizedRect) && ($0.rawText?.filter { !$0.isWhitespace }.contains(changed ? "変更した":(document ? "設計":"設定")) == true)}) {
                                if submittedAt==nil {submittedAt=Double(DispatchTime.now().uptimeNanoseconds)/1e9}
                                // Identical pixels can restore a confirmed screen after the
                                // original job and its diagnostic context have been evicted.
                                // The preview callback runs only for a real, visible composite.
                                if let event = c.diagnosticEventsForMeasurement.first(where: { event in
                                    let fields = event.fields
                                    if progressive {
                                        return event.name == "ocr.preview.drawn" && fields["frameID"] == String(frame.frameID)
                                            && fields["confirmed"] == "true" && (Int(fields["painted"] ?? "") ?? 0) > 0
                                    }
                                    return event.name == "display.drawn"
                                        && (fields["shownCaptureID"] ?? fields["processingFrameID"]) == String(frame.frameID)
                                        && fields["hasComposite"] == "true" && fields["windowVisible"] == "true"
                                }) {
                                    drawnAt=event.uptime;frameID=frame.frameID;break
                                }
                            }
                            try await Task.sleep(for:.milliseconds(10))
                        }
                        if iteration>=0 {
                            let startSeconds = Double(started)/1e9
                            var row: [String: Any] = ["provider":choice.rawValue,"enabled":enabled,"repeat":iteration,"changed":changed]
                            row["cpuTimeMS"] = (cpu()-inputCPUStart)*1000
                            row["serial"] = serial
                            row["inputStarted"] = Double(started)/1e9
                            row["drawnAt"] = drawnAt
                            row["drawLatencyMS"] = drawnAt.map { ($0-startSeconds)*1000 } ?? -1
                            row["submitLatencyMS"] = submittedAt.map { ($0-startSeconds)*1000 } ?? -1
                            row["frameID"] = frameID ?? 0
                            row["timeout"] = drawnAt == nil
                            row["scheduleLateMS"] = Double(started > targetTime ? started-targetTime : 0)/1e6
                            let matching = c.diagnosticEventsForMeasurement.filter {$0.fields["processingFrameID"] == String(frameID ?? 0)}
                            if let first = matching.first(where:{$0.name == "ocr.request"}),let last = matching.last(where:{$0.name == "ocr.finished"}) {
                                row["ocrMS"] = (last.uptime-first.uptime)*1000
                                row["ocrActiveMS"] = matching.filter {$0.name == "ocr.finished"}.reduce(0.0) {$0 + (Double($1.fields["seconds"] ?? "0") ?? 0)*1000}
                                row["preOCRMS"] = (first.uptime-startSeconds)*1000
                                row["postOCRMS"] = drawnAt.map {($0-last.uptime)*1000}
                            }
                            rows.append(row)
                            try write()
                        }
                        guard drawnAt != nil else {
                            let snapshot = c.diagnosticSnapshot()
                            let events = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot.events))
                            try JSONSerialization.data(withJSONObject: ["events":events,"texts":output.current?.ocrDebugItems.compactMap(\.rawText) ?? []],options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("failure.json"))
                            throw CocoaError(.coderValueNotFound)
                        }
                    }
                    // Burst producer runs independently of draw completion. Intermediate
                    // inputs may be coalesced; retain all commands and visible events.
                    var burstCommands: [[String: Any]] = []
                    var burstDisplays:[[String:Any]] = [], eligibleFrames=Set<String>(), seenDraws=Set<String>()
                    var targetStates: [String: Bool] = [:]
                    var revisionSubmissions: [[String: Any]] = []
                    output.observe = { frame in
                        let submittedAt = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
                        // A complete atomic frame may restore a verified screen without
                        // issuing OCR. Count only a submitted translation that actually
                        // reaches the visible window, never an OCR request by itself.
                        if !progressive, frame.translatedItems.contains(where: { $0.isTranslated && !$0.translatedText.isEmpty }) {
                            eligibleFrames.insert(String(frame.frameID))
                        }
                        if verifyRevisions {
                            // Keep only numeric fixture revisions. A later translation
                            // of the same capture must not validate an earlier preview.
                            var revisions = [Int]()
                            for item in frame.ocrDebugItems where target.intersects(item.normalizedRect) && item.status == .success {
                                guard let raw = item.rawText, let output = item.translatedText,
                                      raw.filter({ !$0.isWhitespace }).contains("変更した"),
                                      let range = raw.range(of:"改訂"),
                                      let revision = Int(raw[range.upperBound...].trimmingCharacters(in:.whitespaces).prefix(while: \.isNumber)),
                                      output.split(whereSeparator: { !$0.isNumber }).contains(where: { Int($0) == revision }),
                                      frame.translatedItems.contains(where: {
                                          $0.id == item.id && $0.isTranslated && $0.translatedText == output
                                      }) else { continue }
                                revisions.append(revision)
                            }
                            revisionSubmissions.append(["frameID":String(frame.frameID),"uptime":submittedAt,"revisions":revisions])
                        }
                        let words = frame.ocrDebugItems.filter { target.intersects($0.normalizedRect) }
                            .compactMap { $0.rawText?.filter { !$0.isWhitespace } }
                        let changed = words.contains { $0.contains("変更した") }
                        let original = words.contains { $0.contains(document ? "設計" : "設定") }
                        let hasTranslation = frame.translatedItems.contains {
                            $0.presentation == .translated && !$0.translatedText.isEmpty && target.intersects($0.normalizedRect)
                        }
                        if hasTranslation && changed != original { targetStates[String(frame.frameID)] = changed }
                    }
                    var timeline = OCRBurstTimeline()
                    let burstCPU = cpu(), burstStart = DispatchTime.now().uptimeNanoseconds
                    func collectBurstDisplays() {
                        for event in c.diagnosticEventsForMeasurement where event.sequence > timeline.lastSequence {
                            timeline.record(event)
                            guard event.uptime >= Double(burstStart)/1e9 else {continue}
                            let fields = event.fields
                            if progressive, event.name == "ocr.preview.drawn", let shown = fields["frameID"],
                               (Int(fields["painted"] ?? "") ?? 0) > 0, seenDraws.insert(shown).inserted {
                                var draw: [String: Any] = ["frameID":shown,"uptime":event.uptime,"painted":fields["painted"] ?? "0",
                                    "carried":fields["carried"] ?? "0","moved":fields["moved"] ?? "0","confirmed":fields["confirmed"] ?? "false"]
                                draw["targetChanged"] = targetStates[shown]
                                burstDisplays.append(draw)
                            }
                            if !progressive, event.name == "display.drawn", fields["hasComposite"] == "true",
                               fields["windowVisible"] == "true", let id = fields["shownCaptureID"] ?? fields["processingFrameID"],
                               eligibleFrames.contains(id), seenDraws.insert(id).inserted {
                                var draw: [String: Any] = ["frameID":id,"uptime":event.uptime]
                                draw["targetChanged"] = targetStates[id]
                                burstDisplays.append(draw)
                            }
                        }
                    }
                    var burstInputCPUPercent = 0.0
                    var burstWindowCPUSeconds = 0.0, burstWindowSeconds = 0.0
                    if args.contains("--burst") {
                        let inputs: [BurstInput] = try (0..<40).map { index in
                            let changed = index.isMultiple(of: 2), data = try commandData(index.isMultiple(of: 2))
                            return BurstInput(index:index,serial:serial,changed:changed,payload:data)
                        }
                        let burstAnchor = DispatchTime.now().uptimeNanoseconds
                        // Source inputs must not wait behind mirror drawing on the main actor.
                        let producer = Task.detached(priority:.userInitiated) { () throws -> BurstProduction in
                            var records:[BurstRecord] = []
                            for input in inputs {
                                let due = burstAnchor + UInt64(input.index * burstPeriodMS) * 1_000_000
                                let now = DispatchTime.now().uptimeNanoseconds
                                if due > now {try await Task.sleep(for:.nanoseconds(Int64(due-now)),tolerance:.zero)}
                                let started = DispatchTime.now().uptimeNanoseconds
                                try input.payload.write(to:control,options:.atomic)
                                records.append(BurstRecord(input:input,started:started,lateMS:Double(started > due ? started-due : 0)/1e6))
                            }
                            var usage = rusage();getrusage(RUSAGE_SELF,&usage)
                            let cpu = Double(usage.ru_utime.tv_sec+usage.ru_stime.tv_sec)+Double(usage.ru_utime.tv_usec+usage.ru_stime.tv_usec)/1e6
                            return BurstProduction(records:records,ended:DispatchTime.now().uptimeNanoseconds,cpu:cpu)
                        }
                        while DispatchTime.now().uptimeNanoseconds < burstAnchor + UInt64(inputs.count * burstPeriodMS) * 1_000_000 {
                            collectBurstDisplays()
                            try await Task.sleep(for:.milliseconds(100))
                        }
                        burstWindowCPUSeconds = cpu()-burstCPU
                        burstWindowSeconds = Double(DispatchTime.now().uptimeNanoseconds-burstStart)/1e9
                        let production = try await producer.value
                        burstCommands = production.records.map { record in
                            ["index":record.input.index,"started":Double(record.started)/1e9,"changed":record.input.changed,"serial":record.input.serial,"scheduleLateMS":record.lateMS]
                        }
                        collectBurstDisplays()
                        burstInputCPUPercent = (production.cpu-burstCPU)/(Double(production.ended-burstStart)/1e9)*100
                        try await Task.sleep(for: .seconds(2))
                        let settleDeadline = ContinuousClock.now + .seconds(6)
                        while ContinuousClock.now < settleDeadline {
                            let showsFinal = output.current?.ocrDebugItems.contains(where: {
                                target.intersects($0.normalizedRect) && ($0.rawText?.filter { !$0.isWhitespace }.contains(document ? "設計" : "設定") == true)
                            }) == true
                            if showsFinal && c.automaticOCRSettled { break }
                            collectBurstDisplays()
                            try await Task.sleep(for: .milliseconds(20))
                        }
                    }
                    collectBurstDisplays()
                    output.observe = nil
                    let burstCPUPercent = (cpu()-burstCPU)/(Double(DispatchTime.now().uptimeNanoseconds-burstStart)/1e9)*100
                    let burstSettled = !args.contains("--burst") || (c.automaticOCRSettled && output.current?.ocrDebugItems.contains(where: {
                        target.intersects($0.normalizedRect) && ($0.rawText?.filter { !$0.isWhitespace }.contains(document ? "設計" : "設定") == true)
                    }) == true)
                    c.setPaused(true)
                    let composite = output.current.flatMap { visibleComposite(frameID: $0.frameID) }
                    if args.contains("--audit-final"), let final = output.current {
                        guard let image = composite else { throw CocoaError(.coderValueNotFound) }
                        try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                            .write(to: root.appendingPathComponent("final-composite.png"))
                        try await auditFinal(final, provider:provider, scale:Double(screen.backingScaleFactor), output:root)
                    } else if let composite {
                        try NSBitmapImageRep(cgImage: composite).representation(using: .png, properties: [:])?
                            .write(to: root.appendingPathComponent("\(choice.rawValue)-\(enabled)-composite.png"))
                    }
                    let snapshot=c.diagnosticSnapshot()
                    let events=try JSONSerialization.jsonObject(with:JSONEncoder().encode(timeline.merging(snapshot.events)))
                    runs.append(["provider":choice.rawValue,"enabled":enabled,"events":events,"idleCPUPercent":idlePercent,"burstInputCPUPercent":burstInputCPUPercent,"burstWindowCPUSeconds":burstWindowCPUSeconds,"burstWindowSeconds":burstWindowSeconds,"burstCPUPercent":burstCPUPercent,"burstDisplays":burstDisplays,"burstCommands":burstCommands,"burstSettled":burstSettled])
                    runs[runs.count - 1]["burstTimelineIncomplete"] = timeline.incomplete
                    if verifyRevisions { runs[runs.count - 1]["revisionSubmissions"] = revisionSubmissions }
                    try write()
                    guard burstSettled else { throw CocoaError(.coderValueNotFound) }
                    await c.stop();c.disposeOutputWindows();coordinator=nil
                    translationWorker?.cancel();installed?.cancel();translationWorker=nil;installed=nil
                }
            }
            print(root.path);return 0
        } catch {
            if let coordinator {await coordinator.stop();coordinator.disposeOutputWindows()}
            translationWorker?.cancel();installed?.cancel()
            fputs("Comparison live verification failed: \(error)\n",stderr);return 1
        }
    }
    // A restored frame can have no diagnostic images of its own. The last
    // stored job may even belong to a different scroll position.
    private static func visibleComposite(frameID: UInt64) -> CGImage? {
        func composite(in view: NSView) -> CGImage? {
            guard !view.isHidden else { return nil }
            if let mirror = view as? NativeTranslationMirrorView, mirror.showsCapturedImage,
               mirror.frameSnapshot?.frameID == frameID {
                return mirror.compositedImage()?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            }
            for child in view.subviews {
                if let image = composite(in: child) { return image }
            }
            return nil
        }
        for window in NSApplication.shared.windows where window.isVisible {
            if let content = window.contentView, let image = composite(in: content) { return image }
        }
        return nil
    }

    /// Audit against independent full recognition of the same final captured image.
    /// Model text differences are retained; this never corrects product output.
    private static func auditFinal(_ frame:MirrorFrame, provider:OCRProvider, scale:Double, output:URL) async throws {
        let reference = try await OCRService().recognize(image:frame.image,mode:.realtime,
            settings:OCRSettings.load(mode:.realtime),direction:.japaneseToKorean,
            context:OCRRequestContext(captureScale:scale))
        func normalize(_ text:String) -> String {String(text.filter {!$0.isWhitespace})}
        func distance(_ a:String,_ b:String) -> Int {
            let left=Array(a),right=Array(b);var previous=Array(0...right.count)
            for (i,c) in left.enumerated() {
                var current=[i+1]
                for (j,d) in right.enumerated() {current.append(min(current[j]+1,previous[j+1]+1,previous[j]+(c==d ? 0:1)))}
                previous=current
            }
            return previous.last!
        }
        let actual=frame.ocrDebugItems.filter {$0.rawText != nil}
        var checks:[[String:Any]]=[]
        // Include non-target observations too: they must not retain stale OCR
        // merely because the translation language filter excludes them.
        for line in reference.lines {
            let rect=line.normalizedRect
            let candidates=actual.filter {item in
                let intersection=rect.intersection(item.normalizedRect)
                return !intersection.isNull && intersection.width>0 && intersection.height>=min(rect.height,item.normalizedRect.height)*0.5 && abs(rect.midY-item.normalizedRect.midY)<=max(rect.height,item.normalizedRect.height)*0.75
            }.sorted {$0.normalizedRect.minX<$1.normalizedRect.minX}
            let intervals=candidates.map {(max(rect.minX,$0.normalizedRect.minX),min(rect.maxX,$0.normalizedRect.maxX))}.sorted {$0.0<$1.0}
            var covered:CGFloat=0,end=rect.minX
            for (left,right) in intervals {covered+=max(0,right-max(end,left));end=max(end,right)}
            let coverage=rect.width>0 ? Double(covered/rect.width):0
            let expected=normalize(line.sourceText),observed=candidates.compactMap(\.rawText).map(normalize).joined()
            let prefixDistance=distance(String(expected.prefix(4)),String(observed.prefix(4)))
            checks.append(["expectedFullText":line.sourceText,"mergedText":observed,"coverage":coverage,
                "prefixDistance":prefixDistance,"rect":[rect.minX,rect.minY,rect.width,rect.height],
                "passed":coverage>=0.95 && prefixDistance<=1])
        }
        let translationFailures=frame.ocrDebugItems.filter {$0.status == .translationFailed}.count
        let passed = !checks.isEmpty && checks.allSatisfy {$0["passed"] as? Bool == true} && translationFailures==0
        let rawItems = try JSONSerialization.jsonObject(with:JSONEncoder().encode(frame.ocrDebugItems))
        try NSBitmapImageRep(cgImage:frame.image).representation(using:.png,properties:[:])?.write(to:output.appendingPathComponent("final-source.png"))
        let result:[String:Any] = ["rawMergedItems":rawItems,"passed":passed,"provider":provider.rawValue,"referenceLines":checks.count,
            "translationFailures":translationFailures,"checks":checks,
            "criterion":"95% horizontal geometric coverage and first-four-character edit distance <=1; all raw differences retained; not a translation-quality score"]
        try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys]).write(to:output.appendingPathComponent("final-content-audit.json"))
        guard passed else {throw CocoaError(.coderValueNotFound)}
    }

}
#endif
