import AppKit

final class DocumentView: NSView {
    override var isOpaque: Bool { true }
    var disturbance: String?
    var step = 0
    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        dirtyRect.fill()
        if disturbance == "marker" {
            NSColor.black.setFill()
            NSRect(x: 10 + step * 28, y: 695, width: 4, height: 4).fill()
        } else if disturbance == "noise" {
            // Compression-like changes in flat areas, without changing the text.
            for row in 0..<28 {
                for column in 0..<45 {
                    let value = 1 - CGFloat((row * 3 + column * 7 + step * 5) % 15)/255
                    NSColor(srgbRed: value, green: value, blue: value, alpha: 1).setFill()
                    NSRect(x: column * 32, y: row * 32, width: 32, height: 32).fill()
                }
            }
        }
    }
}

final class Fixture: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var timer: Timer?
    var labels: [NSTextField] = []
    var tick = 0
    var activity: NSObjectProtocol?
    var serial = -1
    var firstSerial: Int?
    let disturbance = CommandLine.arguments.first { $0.hasPrefix("--disturbance=") }?.split(separator: "=").last.map(String.init)
    let document = CommandLine.arguments.contains("--document")
    var revision: Int?
    var compact: Bool { CommandLine.arguments.contains("--compact-document") }
    var stress: Bool { CommandLine.arguments.contains("--stress-document") }
    var columns: Int { document ? (stress ? 4 : 2) : (CommandLine.arguments.contains("--wide") ? 4 : 2) }
    var documentWidth: Int { document ? (stress ? 2400 : (compact ? 1200 : 1440)) : (CommandLine.arguments.contains("--wide") ? 2000 : 1000) }
    var documentHeight: Int { document ? (stress ? 1300 : (compact ? 800 : 900)) : 720 }
    var columnWidth: Int { document ? (stress ? 590 : (compact ? 580 : 700)) : 490 }
    var textWidth: Int { document ? (stress ? 570 : (compact ? 550 : 650)) : 475 }
    func text(_ id: Int, changed: Bool = false) -> String {
        if !document { return changed ? "変更した内容を確認してください" : "設定を保存して次のページへ進みます \(id % rowCount)" }
        let paragraphs = [
            "設計資料では画面更新の応答時間と認識精度を比較し、変更された文章だけを安全に再処理する方法を検討します。",
            "調査結果を共有する際には測定条件と対象範囲を明記し、処理に失敗した事例も記録して改善につなげます。",
            "利用者は複数の資料を大きな画面に並べて確認するため、文章や表が密集した状態でも操作を続けられる必要があります。",
            "項目番号、担当者、実施日、評価指標を一覧にまとめ、保存した内容と現在の表示に差がないことを確認してください。"
        ]
        let content = compact && id % 7 == 3 ? "処理結果: count = 128; status = ready; 次の項目へ進む" : (compact && id % 7 == 5 ? "評価項目 | 担当者 | 実施日 | 状態 | 確認済み" : paragraphs[id % paragraphs.count])
        let sentence = changed ? "変更した内容を確認してください。再測定した応答時間を記録し、更新した文章と周囲の段落を比較します。" : content
        // Keep each line inside its field rather than rendering hundreds of ellipses.
        let prefix = String(sentence.prefix(4)), rest = String(sentence.dropFirst(4))
        return String((prefix + String(format:" %03d ",id+1) + (changed ? revision.map { "改訂\($0) " } ?? "" : "") + rest).prefix(stress ? 40 : (compact ? 32 : 36)))
    }
    let rowCount = CommandLine.arguments.contains("--document") ? (CommandLine.arguments.contains("--stress-document") ? 60 : (CommandLine.arguments.contains("--compact-document") ? 20 : 22)) : (CommandLine.arguments.contains("--dense") ? 26 : 13)
    var rowSpacing: Int { document ? (stress ? 21 : (compact ? 32 : 36)) : (rowCount == 26 ? 25 : 50) }
    var fieldHeight: Int { document ? (stress ? 20 : 25) : (rowCount == 26 ? 23 : 35) }
    func applicationDidFinishLaunching(_ notification: Notification) {
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Partial OCR verification")
        window = NSWindow(contentRect: NSRect(x: 40, y: 50, width: documentWidth, height: documentHeight), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Rearview OCR 문서 픽스처"
        let view = DocumentView(frame: NSRect(x: 0, y: 0, width: documentWidth, height: documentHeight))
        for column in 0..<columns {
            for row in 0..<rowCount {
                let label = NSTextField(labelWithString: text(column * rowCount + row))
                label.font = .systemFont(ofSize: document ? (stress ? 14 : 16) : 18)
                label.textColor = .black
                label.frame = NSRect(x: 25 + column * columnWidth, y: 30 + row * rowSpacing, width: textWidth, height: fieldHeight)
                view.addSubview(label); labels.append(label)
            }
        }
        let dot = NSBox(frame: NSRect(x: 480, y: 350, width: 3, height: 3))
        dot.boxType = .custom; dot.fillColor = .black; dot.borderWidth = 0
        dot.identifier = NSUserInterfaceItemIdentifier("comparison-dot"); dot.isHidden = true; view.addSubview(dot)
        window.contentView = view; window.orderFrontRegardless()
        if CommandLine.arguments.count > 1 {
            try? String(window.windowNumber).write(toFile: CommandLine.arguments[1] + ".windowid",atomically:true,encoding:.utf8)
        }
        timer = Timer(timeInterval: CommandLine.arguments.count > 2 ? 0.05 : 0.7, repeats: true) { [weak self] _ in
            guard let self else { return }
            if CommandLine.arguments.count > 2 {
                let path = CommandLine.arguments[2]
                if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                   let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let serial = state["serial"] as? Int, serial != self.serial {
                    self.serial = serial
                    if self.firstSerial == nil { self.firstSerial = serial }
                    // OCRComparisonLiveRunner with --repeats 2 emits a base, two
                    // warmups and two isolated edits before its 40 burst samples.
                    let step = serial - (self.firstSerial ?? serial) - 4
                    let activity = step > 0 ? self.disturbance : nil
                    view.disturbance = activity
                    view.step = step
                    self.revision = state["revision"] as? Int
                    let ids = activity == nil ? state["rows"] as? [Int] ?? [] : []
                    let empty = state["empty"] as? [Int] ?? []
                    let kind = state["kind"] as? String ?? "base"
                    let font = state["font"] as? Double ?? (self.document ? (stress ? 14 : 16) : 18)
                    for (id, label) in self.labels.enumerated() {
                        label.font = .systemFont(ofSize: font)
                        label.frame.origin.y = CGFloat(30 + (id % self.rowCount) * self.rowSpacing - (kind == "scroll" ? 30 : 0))
                        label.stringValue = empty.contains(id) ? "" : self.text(id)
                        if ids.contains(id) {
                            label.stringValue = kind == "number" ? "設定を保存して次のページへ進みます 99" : self.text(id, changed: true)
                        }
                    }
                    if let dot = self.window.contentView?.subviews.first(where: { $0.identifier?.rawValue == "comparison-dot" }) { dot.isHidden = kind != "dot" }
                    // Explicitly flush controlled source updates even when the mirror
                    // obscures the fixture; no artificial pixel changes are introduced.
                    self.window.contentView?.display()
                    self.window.displayIfNeeded()
                    if self.document,
                       let data = try? JSONSerialization.data(withJSONObject: ["serial":serial,"appliedAt":Double(DispatchTime.now().uptimeNanoseconds)/1e9,"rows":ids,"kind":activity ?? kind]) {
                        let url = URL(fileURLWithPath:path + ".events.jsonl")
                        if !FileManager.default.fileExists(atPath:url.path) { FileManager.default.createFile(atPath:url.path,contents:nil) }
                        if let handle = try? FileHandle(forWritingTo:url) { handle.seekToEndOfFile(); handle.write(data); handle.write(Data([10])); try? handle.close() }
                    }
                    try? String(serial).write(toFile: path + ".ready", atomically: true, encoding: .utf8)
                }
                return
            }
            self.tick += 1
            if CommandLine.arguments.count > 1 { try? String(self.tick).write(toFile: CommandLine.arguments[1] + ".tick", atomically: true, encoding: .utf8) }
            let phase = ((self.tick / 10) % 3)
            let ids = phase == 0 ? [0] : phase == 1 ? [0, 25] : Array(stride(from: 0, to: 26, by: 3))
            for id in ids { self.labels[id].stringValue = self.tick.isMultiple(of: 2) ? "設定を保存して次のページへ進みます" : self.text(id, changed: true) }
        }
        RunLoop.main.add(timer!, forMode: .common)
        if CommandLine.arguments.count > 1 { try? String(ProcessInfo.processInfo.processIdentifier).write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8) }
    }
}
let app = NSApplication.shared
let delegate = Fixture(); app.delegate = delegate
app.setActivationPolicy(.accessory); app.run()
