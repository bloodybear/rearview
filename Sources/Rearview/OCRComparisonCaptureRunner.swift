#if !LST_EXCLUDE_DEBUG_FEATURES
import AppKit
@preconcurrency import ScreenCaptureKit

@MainActor enum OCRComparisonCaptureRunner {
    private final class Store: @unchecked Sendable {
        let lock = NSLock()
        var value: (CGImage, UInt64)?
        func put(_ image: CGImage) { lock.withLock { value = (image, DispatchTime.now().uptimeNanoseconds) } }
        func latest(after time: UInt64) -> CGImage? { lock.withLock { value.flatMap { $0.1 > time ? $0.0 : nil } } }
    }
    static func run() async -> Int32 {
        let engine = ScreenCaptureEngine()
        do {
            let args = CommandLine.arguments
            guard let i = args.firstIndex(of: "--capture-comparison-corpus"), i+3 < args.count,
                  let pid = Int32(args[i+1]), let screen = NSScreen.main else { return 2 }
            let control = URL(fileURLWithPath: args[i+2]), root = URL(fileURLWithPath: args[i+3])
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let window = content.windows.filter({ $0.owningApplication?.processID == pid }).max(by: {$0.frame.width*$0.frame.height < $1.frame.width*$1.frame.height}),
                  let display = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { return 1 }
            let selection = appKitSelectionRect(for: window.frame, screenFrame: screen.frame, displayBounds: CGDisplayBounds(display))
            let store = Store()
            try await engine.start(displayID: display, screenFrame: screen.frame, backingScale: screen.backingScaleFactor,
                selection: selection, target: .application(.init(processID: pid, bundleIdentifier: window.owningApplication?.bundleIdentifier ?? "fixture", name: "Comparison Fixture")), policy: CapturePolicy()) { image,_,_,_ in store.put(image) }
            let document = args.contains("--document")
            let stress = args.contains("--stress-document")
            let rowCount = document ? (stress ? 60 : 22) : 13, spacing = document ? (stress ? 21 : 36) : 50
            let fieldHeight = document ? (stress ? 20 : 25) : 35, columnWidth = document ? (stress ? 590 : 700) : 490, textWidth = document ? (stress ? 570 : 650) : 475
            var serial = 1000
            func capture(_ state: [String: Any], name: String) async throws -> CGImage {
                serial += 1
                let commandStart = DispatchTime.now().uptimeNanoseconds
                var command = state; command["serial"] = serial
                try JSONSerialization.data(withJSONObject: command).write(to: control, options: .atomic)
                let deadline = ContinuousClock.now + .seconds(4)
                while (try? String(contentsOfFile: control.path + ".ready", encoding: .utf8)) != String(serial), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                guard (try? String(contentsOfFile: control.path + ".ready", encoding: .utf8)) == String(serial) else { throw CocoaError(.coderValueNotFound) }
                try await Task.sleep(for: .milliseconds(200))
                // Corpus correctness is independent of whether a static stream emits
                // another sample. This still capture uses the same active SCK filter.
                if document, let (image, _, _, _) = try await engine.captureStill() {
                    try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent(name))
                    return image
                }
                let after = commandStart
                while ContinuousClock.now < deadline {
                    if let image = store.latest(after: after) {
                        try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent(name))
                        return image
                    }
                    try await Task.sleep(for: .milliseconds(15))
                }
                throw CocoaError(.coderValueNotFound)
            }
            var pairs: [[String: Any]] = []
            let cases: [(String,[String:Any],[String:Any],[Int],Bool)] = [
                ("sentence", [:], ["rows":[2]], [2], true),
                ("delete", [:], ["empty":[5]], [5], true),
                ("add", ["empty":[7]], [:], [7], true),
                ("distant", [:], ["rows":(document ? [0,stress ? 239 : 43] : [0,25])], (document ? [0,stress ? 239 : 43] : [0,25]), true),
                ("many", [:], ["rows":[0,3,6,13,16,19]], [0,3,6,13,16,19], true),
                ("number", [:], ["kind":"number","rows":[2]], [2], false),
                ("dot", [:], ["kind":"dot"], [], false),
                ("idle", [:], [:], [], false),
                ("scroll", [:], ["kind":"scroll"], Array(0..<(document ? (stress ? 240 : 44) : 26)), false)
            ]
            for font in (document ? (stress ? [14,16] : [16,18]) : [18,21]) {
                for (kind, base, updated, ids, required) in cases {
                    let id = "font\(font)-\(kind)"
                    var before = base; before["font"] = font
                    var next = updated; next["font"] = font
                    let image = try await capture(before, name: "\(id)-base.png")
                    _ = try await capture(next, name: "\(id)-current.png")
                    let scale = screen.backingScaleFactor
                    let regions = ids.map { id -> [CGFloat] in
                        let rect = CGRect(x: CGFloat(25+(id/rowCount)*columnWidth)*scale,
                            y: (window.frame.height-CGFloat(30+(id%rowCount)*spacing+fieldHeight))*scale,
                            width: CGFloat(textWidth)*scale, height: CGFloat(fieldHeight)*scale)
                        return [rect.minX,rect.minY,rect.width,rect.height]
                    }
                    pairs.append(["id":id,"split":font==(document ? (stress ? 14 : 16) : 18) ? "selection":"holdout","required":required,"kind":kind,
                        "baseline":"\(id)-base.png","current":"\(id)-current.png","expected":regions,
                        "width":image.width,"height":image.height,"scale":scale])
                }
            }
            try JSONSerialization.data(withJSONObject:["pairs":pairs,"source":document ? "SCScreenshotManager still captures using the active ScreenCaptureEngine application filter; not stream latency evidence" : "Live ScreenCaptureEngine application-filter captures of controlled native AppKit fixture"],options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("manifest.json"))
            await engine.stop(); print(root.path); return 0
        } catch { await engine.stop(); fputs("Comparison corpus failed: \(error)\n",stderr); return 1 }
    }
}
#endif
