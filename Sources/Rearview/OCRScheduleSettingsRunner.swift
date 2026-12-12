#if !LST_EXCLUDE_DEBUG_FEATURES
import AppKit

/// Two separate signed app invocations verify real preference persistence and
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
            let settings=SettingsWindowController();controller=settings
            let window=settings.window!
            window.orderFrontRegardless()
            func require(_ condition:Bool,_ message:String) throws {if !condition {throw Failure(message:message)}}
            func rootView() -> NSView {window.contentView!}
            func category(_ title:String) throws {
                guard let button=views(rootView()).compactMap({$0 as? NSButton}).first(where:{$0.title == L10n.text(title)}) else {throw Failure(message:"Category missing: \(title)")}
                button.performClick(nil)
            }
            func row(_ title:String) throws -> NSView {
                guard let label=views(rootView()).compactMap({$0 as? NSTextField}).first(where:{$0.stringValue == L10n.text(title)}),let row=label.superview?.superview else {throw Failure(message:"Row missing: \(title)")}
                return row
            }
            func field(_ title:String) throws -> NSTextField {
                guard let field=views(try row(title)).compactMap({$0 as? NSTextField}).first(where:{$0.isEditable}) else {throw Failure(message:"Editable control missing: \(title)")}
                return field
            }
            func set(_ field:NSTextField,_ value:Int) throws {
                field.integerValue=value
                guard let action=field.action else {throw Failure(message:"Missing field action")}
                try require(field.sendAction(action,to:field.target),"Field action did not dispatch")
            }
            func enginePopup() throws -> NSPopUpButton {
                guard let popup=views(rootView()).compactMap({$0 as? NSPopUpButton}).first(where:{$0.itemTitles == OCRProviderChoice.allCases.map(\.title)}) else {throw Failure(message:"Engine popup missing")}
                return popup
            }
            func select(_ choice: OCRProviderChoice) throws {
                let popup = try enginePopup()
                popup.selectItem(withTitle: choice.title)
                try require(popup.sendAction(popup.action!,to:popup.target),"Engine action did not dispatch")
                try require(OCRProviderChoice.load() == choice, "OCR choice did not save")
            }
            try category("OCR")
            let defaults=UserDefaults.standard
            var result:[String:Any]=["phase":phase,"bundle":Bundle.main.bundleIdentifier!]
            if phase == "write" {
                try select(.vision)
                try set(field("전체 OCR 최소 간격"),750)
                defaults.set(true,forKey:OCRPartialPreference.key)
                settings.refresh()
                try set(field("부분 OCR 최소 간격"),350)
                try select(.yomi)
                try set(field("전체 OCR 최소 간격"),260)
                guard let toggle=views(try row("변경 영역만 갱신")).compactMap({$0 as? NSSwitch}).first else {throw Failure(message:"Partial switch missing")}
                toggle.state = .on
                _ = toggle.sendAction(toggle.action!,to:toggle.target)
                try set(field("부분 OCR 최소 간격"),0)
                try require(OCRProviderSettings.load(provider:.vision).minimumIntervalMilliseconds == 750,"Vision setting changed")
                try require(OCRProviderSettings.load(provider:.yomi).minimumIntervalMilliseconds == 260,"Yomi full setting did not save")
                try require(OCRProviderSettings.partialInterval() == 0 && OCRPartialPreference.enabled(),"Yomi partial setting did not save")
                result["visionPartialMS"]=350;result["visionFullMS"]=750;result["yomiFullMS"]=260;result["yomiPartialMS"]=0
            } else if phase == "write-hybrid" || phase == "verify-hybrid" {
                if phase == "write-hybrid" { try select(.hybrid) }
                try require(OCRProviderChoice.load() == .hybrid && OCRProvider.load() == .vision, "Hybrid engine mapping failed")
                try require(try enginePopup().titleOfSelectedItem == OCRProviderChoice.hybrid.title, "Hybrid was not selected")
                try require(try field("전체 OCR 최소 간격").integerValue == 750, "Hybrid must edit the Vision full interval")
                try require(try field("부분 OCR 최소 간격").integerValue == 350, "Hybrid must edit the Vision partial interval")
                try require(OCRProviderSettings.load(provider: .yomi).minimumIntervalMilliseconds == 260 &&
                            OCRProviderSettings.partialInterval(provider: .yomi) == 0, "Hybrid changed Yomi settings")
                result["hybridVerified"] = true
            } else if phase == "verify-reset" {
                try require(OCRProvider.load() == .yomi,"Engine did not survive app relaunch")
                try require(try field("전체 OCR 최소 간격").integerValue == 260,"Full interval did not survive app relaunch")
                try require(try field("부분 OCR 최소 간격").integerValue == 0,"Partial interval did not survive app relaunch")
                try require(OCRProviderSettings.load(provider:.vision).minimumIntervalMilliseconds == 750,"Vision interval did not survive app relaunch")
                try require(OCRPartialPreference.enabled(),"Shared preference did not survive app relaunch")
                try require(OCRProviderSettings.partialInterval(provider:.vision) == 350,"Vision partial did not survive relaunch")
                try select(.vision)
                try require(try field("부분 OCR 최소 간격").integerValue == 350,"Vision UI partial mismatch")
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
                try require(OCRProviderChoice.load() == .vision && OCRPartialPreference.enabled(),"Reset did not restore engine/shared defaults")
                try require(defaults.object(forKey:OCRProviderSettings.partialIntervalKey) == nil,"Reset retained the new partial setting")
                try require(OCRProviderSettings.load(provider:.vision).minimumIntervalMilliseconds == 500 && OCRProviderSettings.load(provider:.yomi).minimumIntervalMilliseconds == 250,"Reset did not clear both engine intervals")
                try require(defaults.object(forKey:OCRProviderSettings.visionPartialIntervalKey) == nil,"Reset retained Vision partial")
                result["resetDefaultProvider"]="vision";result["resetSharedPartialEnabled"]=true
                try category("OCR");try select(.yomi)
                try require(try field("전체 OCR 최소 간격").integerValue == 250,"Reset UI full value mismatch")
                let partial=try field("부분 OCR 최소 간격")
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
