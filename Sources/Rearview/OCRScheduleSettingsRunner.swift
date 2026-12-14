#if !LST_EXCLUDE_DEBUG_FEATURES
import AppKit

/// Separate signed app invocations verify real preference persistence and
/// the actual reset confirmation. Only an isolated validation bundle may run it.
@MainActor enum OCRScheduleSettingsRunner {
    private struct Failure: Error { let message: String }
    @MainActor private final class Confirmation { var clicked = false }
    private static func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { views($0) } }
    static func run() -> Int32 {
        var controller: SettingsWindowController?
        defer {controller?.close()}
        do {
            let args = CommandLine.arguments
            guard let index=args.firstIndex(of:"--verify-ocr-settings"),index+2<args.count,
                  Bundle.main.bundleIdentifier?.hasSuffix(".schedule-validation") == true else {
                throw Failure(message:"An isolated .schedule-validation bundle and phase/output arguments are required")
            }
            let phase=args[index+1], root=URL(fileURLWithPath:args[index+2])
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            OCRProfile.migrate()
            let settings=SettingsWindowController();controller=settings
            let window=settings.window!
            window.orderFrontRegardless()
            func require(_ condition:Bool,_ message:String) throws {if !condition {throw Failure(message:message)}}
            func rootView() -> NSView {window.contentView!}
            func category(_ title:String) throws {
                guard let button=views(rootView()).compactMap({$0 as? NSButton}).first(where:{$0.title == L10n.text(title)}) else {throw Failure(message:"Category missing: \(title)")}
                button.performClick(nil)
            }
            func field(_ key: String) throws -> NSTextField {
                try category("갱신 및 성능")
                let buttons = views(rootView()).compactMap { $0 as? NSButton }
                if let button = buttons.first(where: { $0.identifier?.rawValue == "performance.advanced" }),
                   button.state != .on { button.performClick(nil) }
                guard let field = views(rootView()).compactMap({ $0 as? NSTextField }).first(where: { $0.identifier?.rawValue == key })
                else { throw Failure(message: "Editable control missing: \(key)") }
                field.scrollToVisible(field.bounds)
                return field
            }
            func set(_ field:NSTextField,_ value:Int) throws {
                field.integerValue=value
                guard let action=field.action else {throw Failure(message:"Missing field action")}
                try require(field.sendAction(action,to:field.target),"Field action did not dispatch")
            }
            func enginePopup() throws -> NSPopUpButton {
                try category("번역 및 인식")
                guard let popup=views(rootView()).compactMap({$0 as? NSPopUpButton}).first(where:{$0.itemTitles == OCRProviderChoice.allCases.map(\.title)}) else {throw Failure(message:"Engine popup missing")}
                return popup
            }
            func select(_ choice: OCRProviderChoice) throws {
                let popup = try enginePopup()
                popup.selectItem(withTitle: choice.title)
                try require(popup.sendAction(popup.action!,to:popup.target),"Engine action did not dispatch")
                try require(OCRProviderChoice.load() == choice, "OCR choice did not save")
            }
            try category("번역 및 인식")
            let defaults=UserDefaults.standard
            var result:[String:Any]=["phase":phase,"bundle":Bundle.main.bundleIdentifier!]
            if phase == "overlay" {
                let panel = TranslationOverlayPanel(selection: window.frame.insetBy(dx: 160, dy: 160), opacity: 1, ignoresMouseEvents: true)
                defer { panel.close() }
                panel.translationView.setRenderingActive(true)
                panel.orderFrontRegardless()
                guard let content = panel.contentView else { throw Failure(message: "No overlay") }
                content.layoutSubtreeIfNeeded()
                let center = CGPoint(x: content.bounds.midX, y: content.bounds.midY)
                for requires in [false, true] {
                    defaults.set(requires, forKey: RegionInteractionPreference.modeKey)
                    defaults.set(Int(NSEvent.ModifierFlags.option.rawValue), forKey: RegionInteractionPreference.modifiersKey)
                    NotificationCenter.default.post(name: RegionInteractionPreference.changed, object: nil)
                    try require(panel.observesInputForTesting, "Missing input observer")
                    panel.refreshInteractionForTesting(flags: [])
                    try require(panel.ignoresMouseEvents && content.hitTest(center) == nil, "Pass-through failed")
                    panel.refreshInteractionForTesting(flags: .option, pressedButtons: 1)
                    try require(panel.ignoresMouseEvents, "Must not steal an existing drag")
                    panel.refreshInteractionForTesting(flags: .option)
                    try require(!panel.ignoresMouseEvents && content.hitTest(center) === panel.translationView, "Modifier failed")
                    panel.refreshInteractionForTesting(flags: [])
                    try require(panel.ignoresMouseEvents && content.hitTest(center) == nil, "Release failed")
                }
                panel.orderOut(nil)
                try require(!panel.observesInputForTesting, "Observer still active")
                result["overlayVerified"] = true
            } else if phase == "write" {
                try select(.vision)
                try set(field(OCRProfile.active().fullKey),750)
                defaults.set(true,forKey:OCRPartialPreference.key)
                settings.refresh()
                try set(field(OCRProfile.active().partialKey),350)
                try select(.yomi)
                try set(field(OCRProfile.active().fullKey),260)
                guard let toggle=views(rootView()).compactMap({$0 as? NSSwitch}).first(where: { $0.identifier?.rawValue == OCRPartialPreference.key }) else {throw Failure(message:"Partial switch missing")}
                toggle.state = .on
                _ = toggle.sendAction(toggle.action!,to:toggle.target)
                try set(field(OCRProfile.active().partialKey),0)
                try require(OCRProviderSettings.load(provider:.vision).minimumIntervalMilliseconds == 750,"Vision setting changed")
                try require(OCRProviderSettings.load(provider:.yomi).minimumIntervalMilliseconds == 260,"Yomi full setting did not save")
                try require(OCRProviderSettings.partialInterval() == 0 && OCRPartialPreference.enabled(),"Yomi partial setting did not save")
                result["visionPartialMS"]=350;result["visionFullMS"]=750;result["yomiFullMS"]=260;result["yomiPartialMS"]=0
            } else if phase == "write-hybrid" || phase == "verify-hybrid" {
                if phase == "write-hybrid" { try select(.hybrid) }
                try require(OCRProviderChoice.load() == .hybrid && OCRProvider.load() == .vision, "Hybrid engine mapping failed")
                try require(try enginePopup().titleOfSelectedItem == OCRProviderChoice.hybrid.title, "Hybrid was not selected")
                if phase == "write-hybrid" {
                    try set(field(OCRProfile.confirmation.fullKey), 610)
                    try set(field(OCRProfile.confirmation.partialKey), 75)
                    try set(field(OCRProfile.preview.fullKey), 280)
                    try set(field(OCRProfile.preview.partialKey), 85)
                }
                for (key, expected) in [(OCRProfile.confirmation.fullKey,610), (OCRProfile.confirmation.partialKey,75),
                                        (OCRProfile.preview.fullKey,280), (OCRProfile.preview.partialKey,85),
                                        (OCRProfile(.vision).fullKey,750), (OCRProfile(.vision).partialKey,350)] {
                    try require(try field(key).integerValue == expected, "Profile isolation failed for \(key)")
                }
                try require(OCRProviderSettings.load(provider: .yomi).minimumIntervalMilliseconds == 260 &&
                            OCRProviderSettings.partialInterval(provider: .yomi) == 0, "Hybrid changed Yomi settings")
                result["hybridVerified"] = true
                if phase == "verify-hybrid" { try select(.yomi) }
            } else if phase == "verify-reset" {
                try require(OCRProvider.load() == .yomi,"Engine did not survive app relaunch")
                try require(try field(OCRProfile.active().fullKey).integerValue == 260,"Full interval did not survive app relaunch")
                try require(try field(OCRProfile.active().partialKey).integerValue == 0,"Partial interval did not survive app relaunch")
                try require(OCRProviderSettings.load(provider:.vision).minimumIntervalMilliseconds == 750,"Vision interval did not survive app relaunch")
                try require(OCRPartialPreference.enabled(),"Partial update setting did not survive app relaunch")
                try require(OCRProviderSettings.partialInterval(provider:.vision) == 350,"Vision partial did not survive relaunch")
                try select(.vision)
                try require(try field(OCRProfile.active().partialKey).integerValue == 350,"Vision UI partial mismatch")
                try select(.yomi)
                result["relaunchVerified"]=true
                try category("일반")
                guard let reset=views(rootView()).compactMap({$0 as? NSButton}).first(where:{$0.title == L10n.text("기본값으로 초기화…")}) else {throw Failure(message:"Reset button missing")}
                let confirmation=Confirmation()
                let clickTimer = Timer(timeInterval:0.15,repeats:false) { _ in
                    MainActor.assumeIsolated {
                        guard let content=NSApplication.shared.modalWindow?.contentView,
                              let button=views(content).compactMap({$0 as? NSButton}).first(where:{$0.title == L10n.text("초기화")}) else {NSApplication.shared.abortModal();return}
                        confirmation.clicked=true;button.performClick(nil)
                    }
                }
                let timeoutTimer = Timer(timeInterval:3,repeats:false) { _ in
                    MainActor.assumeIsolated {if !confirmation.clicked {NSApplication.shared.abortModal()}}
                }
                RunLoop.main.add(clickTimer,forMode:.modalPanel)
                RunLoop.main.add(timeoutTimer,forMode:.modalPanel)
                reset.performClick(nil)
                clickTimer.invalidate();timeoutTimer.invalidate()
                try require(confirmation.clicked,"Reset confirmation was not clicked")
                try require(OCRProviderChoice.load() == .hybrid && OCRPartialPreference.enabled(),"Reset did not restore engine/shared defaults")
                try require(defaults.object(forKey:OCRProviderSettings.partialIntervalKey) == nil,"Reset retained the new partial setting")
                try require(OCRProviderSettings.load(provider:.vision).minimumIntervalMilliseconds == 500 && OCRProviderSettings.load(provider:.yomi).minimumIntervalMilliseconds == 250,"Reset did not clear both engine intervals")
                try require(defaults.object(forKey:OCRProviderSettings.visionPartialIntervalKey) == nil,"Reset retained Vision partial")
                try require(HybridTiming.load() == .balanced && MirrorUpdateStyle.load() == .progressive, "Reset retained hybrid settings or the old display style")
                result["resetDefaultProvider"]=OCRProviderChoice.load().rawValue;result["resetSharedPartialEnabled"]=true
                try category("번역 및 인식");try select(.yomi)
                try require(try field(OCRProfile.active().fullKey).integerValue == 250,"Reset UI full value mismatch")
                let partial=try field(OCRProfile.active().partialKey)
                try require(partial.integerValue == OCRProviderSettings.defaultPartialIntervalMilliseconds && partial.isEnabled,"Reset UI partial value/state mismatch")
                result["resetConfirmationClicked"]=true;result["resetVerified"]=true
                result["resetPartialMS"]=partial.integerValue
            } else {throw Failure(message:"Unknown phase")}
            rootView().layoutSubtreeIfNeeded()
            if let bitmap=rootView().bitmapImageRepForCachingDisplay(in:rootView().bounds) {
                rootView().cacheDisplay(in:rootView().bounds,to:bitmap)
                try bitmap.representation(using:.png,properties:[:])?.write(to:root.appendingPathComponent("settings-\(phase).png"))
            }
            result["layoutViolations"]=settings.layoutContractViolationsForSelfTest()
            try require((result["layoutViolations"] as? [String])?.isEmpty == true,"Settings layout contract failed")
            defaults.synchronize()
            try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("settings-\(phase).json"))
            return 0
        } catch {
            fputs("Settings UI verification failed: \(error)\n",stderr)
            return 1
        }
    }
}
#endif
