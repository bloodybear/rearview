import AppKit
import ImageIO
import UniformTypeIdentifiers
import NotionAXCore

/// Capture-local pixel geometry. Raw AX coordinates remain in their diagnostic documents.
struct RefreshTraceBox: Codable, Sendable {
    var rect: [Double]
    var kind: String
    var label: String
    init(_ box: CGRect, kind: String, label: String = "") {
        rect = [box.minX, box.minY, box.width, box.height].map(Double.init)
        self.kind = kind; self.label = label
    }
}
struct RefreshTraceRow: Codable, Sendable {
    var sequence = 0
    var time = ProcessInfo.processInfo.systemUptime
    var event: String
    var capture: String?
    var task: String?
    var fields: [String:String] = [:]
    var boxes: [RefreshTraceBox] = []
    var values: [String:[Double]] = [:]
}

/// Queue-confined disk journal. Every accepted write is bounded and failures remain visible.
final class RefreshTraceStore: @unchecked Sendable {
    let root: URL
    let queue = DispatchQueue(label: "Rearview.refresh-trace", qos: .utility)
    private var bytes = 0
    private var sequence = 0
    private var failure: String?
    private let maximumBytes: Int
    private var rows: [RefreshTraceRow] = []
    private var imageFiles = Set<String>()
    private static let marker = Data("rearview-refresh-trace".utf8)

    init(root: URL, maximumBytes: Int) throws {
        self.root = root; self.maximumBytes = maximumBytes
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Self.marker.write(to: root.appendingPathComponent("incomplete"))
        try FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath:root.appendingPathComponent("incomplete").path)
    }
    private func save(_ data: Data, name: String) throws {
        guard bytes + data.count <= maximumBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        let url = root.appendingPathComponent(name)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath:url.path)
        bytes += data.count
    }
    private func append(_ row: RefreshTraceRow, enforceLimit: Bool = false) throws {
        var row = row; sequence += 1; row.sequence = sequence
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(row) + Data([10])
        if enforceLimit, bytes + data.count*2 > maximumBytes { throw CocoaError(.fileWriteOutOfSpace) }
        // Reserve room for finalization even when image storage reaches its limit.
        guard rows.count < 100_000 else { throw CocoaError(.fileWriteOutOfSpace) }
        let url = root.appendingPathComponent("events.jsonl")
        if !FileManager.default.fileExists(atPath:url.path) {
            guard FileManager.default.createFile(atPath:url.path, contents:nil, attributes:[.posixPermissions:0o600]) else { throw CocoaError(.fileWriteUnknown) }
        }
        let handle = try FileHandle(forWritingTo:url); defer { try? handle.close() }
        try handle.seekToEnd(); try handle.write(contentsOf:data)
        rows.append(row); bytes += data.count*2
    }
    func write(_ row: RefreshTraceRow, image: CGImage? = nil, name: String? = nil,
               document: DiagnosticDocument? = nil, completion: @escaping @Sendable (String?) -> Void) {
        queue.async {
            do {
                if let failure=self.failure {
                    var fields=row.fields; fields["reason"]="prior_storage_failure"; fields["event"]=row.event
                    if let name { fields["file"]=name }
                    try? self.append(.init(event:"recording.omission",capture:row.capture,task:row.task,fields:fields))
                    completion(failure); return
                }
                if let name, let image, !self.imageFiles.contains(name) {
                    let data = NSMutableData()
                    guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw CocoaError(.coderInvalidValue) }
                    CGImageDestinationAddImage(dest,image,nil)
                    guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
                    try self.save(data as Data,name:name); self.imageFiles.insert(name)
                }
                if let name, let document { try self.save(try document.encode(), name:name) }
                try self.append(row,enforceLimit:true); completion(nil)
            } catch {
                self.failure = String(describing:error)
                // Failure entries do not depend on the failed image/document write.
                try? self.append(.init(event:"recording.omission",capture:row.capture,task:row.task,fields:["reason":self.failure!,"file":name ?? "events.jsonl"]))
                completion(self.failure)
            }
        }
    }
    func finish(reason: String, completion: @escaping @Sendable (String?) -> Void) {
        queue.async {
            try? self.append(.init(event:"recording.finished",fields:["reason":reason,"failure":self.failure ?? "", "storedBytes":String(self.bytes)]))
            do {
                try Self.report(root:self.root,rows:self.rows,reason:reason)
                try? FileManager.default.removeItem(at:self.root.appendingPathComponent("incomplete"))
                completion(nil)
            } catch {
                // Keep the journal and incomplete marker for recovery on next launch.
                completion(String(describing:error))
            }
        }
    }
    static func recoverMarkedDirectory(_ root: URL, acceptsLegacyMarker: Bool, before: Date = Date()) {
        let markerURL = root.appendingPathComponent("incomplete")
        guard let properties = try? markerURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
              properties.isRegularFile == true, properties.isSymbolicLink == false,
              let modified = properties.contentModificationDate, modified < before,
              let handle = try? FileHandle(forReadingFrom: markerURL) else { return }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: marker.count + 1),
              data == marker || (acceptsLegacyMarker && data == Data("recording".utf8)) else { return }
        try? recover(root)
    }

    static func recover(_ root: URL) throws {
        let journal=root.appendingPathComponent("events.jsonl")
        let data = FileManager.default.fileExists(atPath:journal.path) ? try Data(contentsOf:journal) : Data()
        var rows = data.split(separator:10).compactMap { try? JSONDecoder().decode(RefreshTraceRow.self,from:Data($0)) }
        let discardedRows=data.split(separator:10).count-rows.count
        for row in rows {
            if let file=row.fields["image"] ?? row.fields["file"],!FileManager.default.fileExists(atPath:root.appendingPathComponent(file).path) {
                rows.append(.init(event:"recording.omission",capture:row.capture,task:row.task,fields:["reason":"interrupted_missing_file","file":file]))
            }
        }
        rows.append(.init(event:"recording.recovered",fields:["reason":"interrupted","discardedRows":String(discardedRows)]))
        try report(root:root,rows:rows,reason:"interrupted")
        try? FileManager.default.removeItem(at:root.appendingPathComponent("incomplete"))
    }
    static func renderExisting(root: URL, rows: [RefreshTraceRow]) throws {
        // Regeneration changes presentation files only, never journal, manifest or captures.
        let data=try JSONEncoder().encode(rows)
        try ("const traceRows="+String(decoding:data,as:UTF8.self)+";").write(to:root.appendingPathComponent("data.js"),atomically:true,encoding:.utf8)
        try RefreshTraceReport.html.write(to:root.appendingPathComponent("index.html"),atomically:true,encoding:.utf8)
        for name in ["data.js","index.html"] { try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:root.appendingPathComponent(name).path) }
    }
    private static func report(root: URL, rows: [RefreshTraceRow], reason: String) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(rows)
        for (name,content) in [("data.js","const traceRows="+String(decoding:data,as:UTF8.self)+";"),
                               ("index.html",RefreshTraceReport.html)] {
            try content.write(to:root.appendingPathComponent(name),atomically:true,encoding:.utf8)
            try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:root.appendingPathComponent(name).path)
        }
        let manifest: [String:String] = ["schemaVersion":"1","reason":reason,"events":String(rows.count),"createdAt":ISO8601DateFormatter().string(from:Date())]
        try JSONEncoder().encode(manifest).write(to:root.appendingPathComponent("manifest.json"),options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:root.appendingPathComponent("manifest.json").path)
    }
}

/// Explicit recording. Heavy work is never performed on the capture path.
@MainActor final class RefreshTrace {
    static let shared = RefreshTrace()
    struct Limits { var seconds: Double = .infinity; var bytes = 512*1024*1024; var pendingBytes = 64*1024*1024; var drainSeconds: Double = 10 }
    private(set) var isRecording = false
    private(set) var isFinishing = false
    private(set) var lastDirectory: URL?
    private(set) var lastError: String?
    private(set) var reportIsReady = false
    private(set) var startedAt: TimeInterval?
    private(set) var stoppedAt: TimeInterval?
    var elapsed: TimeInterval { guard let startedAt else { return 0 }; return max(0, (stoppedAt ?? ProcessInfo.processInfo.systemUptime)-startedAt) }
    var elapsedTitle: String {
        let seconds = Int(elapsed)
        return seconds >= 3600 ? String(format:"%02d:%02d:%02d",seconds/3600,seconds/60%60,seconds%60) : String(format:"%02d:%02d",seconds/60,seconds%60)
    }
    var stopReason: String { reason }
    var stopReasonTitle: String {
        switch reason {
        case "session_ended": return L10n.text("세션 종료")
        case "debug_disabled": return L10n.text("디버그 기능 꺼짐")
        case "pending_memory_limit": return L10n.text("저장 대기 메모리 제한")
        case "storage_failure_or_limit": return L10n.text("저장 오류 또는 용량 제한")
        case "time_limit": return L10n.text("시간 제한")
        default: return L10n.text("사용자 종료")
        }
    }
    var onChange: (() -> Void)?
    private var store: RefreshTraceStore?
    private var timer: Task<Void,Never>?
    private var drainTimer: Task<Void,Never>?
    private var limits = Limits()
    private var pendingBytes = 0
    private var token = UUID()
    private var captured: [String:String] = [:]
    private var latestByFrame: [UInt64:String] = [:]
    private var captureFields: [String:[String:String]] = [:]
    private var scopedReferences: [String:String] = [:]
    private var tasks: [UUID:String] = [:]
    private var taskCaptures: [UUID:String] = [:]
    private var inFlight = Set<UUID>()
    private var taskResults: [UUID:String] = [:]
    private var waitCaptures: [UUID:String] = [:]
    private var serial = 0
    private var assetSerial = 0
    private var reason = "user"
    private var lastEventTime = ProcessInfo.processInfo.systemUptime
    private(set) var settings: [String:String] = [:]
    private var latestCapture: String?
    static var defaultRoot: URL { FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("Rearview-dev/RefreshTraces",isDirectory:true) }
    private func lookup(session: UUID, generation: Int, frame: UInt64) -> String { "\(session):\(generation):\(frame)" }
    static func createOutputDirectory(
        in directory: URL, template: String, date: Date = Date(), fileManager: FileManager = .default
    ) throws -> URL {
        let baseName = ImageSaveService.renderedBasename(template: template, date: date, counter: 1)
        guard !baseName.isEmpty, baseName != ".", baseName != ".." else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        var counter = 1
        while true {
            let name = if template.contains("{counter}") {
                ImageSaveService.renderedBasename(template: template, date: date, counter: counter)
            } else {
                counter == 1 ? baseName : "\(baseName)-\(counter)"
            }
            let url = directory.appendingPathComponent(name, isDirectory: true)
            do {
                try fileManager.createDirectory(
                    at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
                )
                return url
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                counter += 1
            }
        }
    }

    @discardableResult func start(root: URL? = nil, settings: [String:String], limits: Limits = .init()) throws -> URL {
        guard store == nil, !isFinishing else { throw CocoaError(.userCancelled) }
        self.limits = limits; self.settings = settings
        let root = root ?? Self.defaultRoot.appendingPathComponent(UUID().uuidString,isDirectory:true)
        let next = try RefreshTraceStore(root:root,maximumBytes:limits.bytes)
        reportIsReady = false
        token = UUID(); lastError = nil; store = next; lastDirectory = root; pendingBytes = 0; serial = 0; assetSerial = 0
        captured = [:]; latestByFrame = [:]; captureFields = [:]; scopedReferences = [:]; tasks = [:]; taskCaptures = [:]; inFlight = []; latestCapture = nil
        taskResults = [:]; waitCaptures = [:]
        startedAt = ProcessInfo.processInfo.systemUptime; stoppedAt = nil
        isRecording = true; isFinishing = false
        emit(.init(event:"recording.started",fields:settings))
        let current = token
        if limits.seconds.isFinite { timer = Task { try? await Task.sleep(for:.seconds(limits.seconds)); if !Task.isCancelled, self.token == current { self.stop(reason:"time_limit") } } }
        onChange?(); return root
    }
    func capture(_ image: CGImage, id: UInt64, session: UUID, generation: Int, stream: String, fields: [String:String]) {
        guard isRecording else { return }
        serial += 1
        let key = "capture-\(serial)"
        captured[lookup(session:session,generation:generation,frame:id)] = key; latestCapture = key; latestByFrame[id] = key
        var fields = fields; fields["frameID"] = String(id); fields["session"] = session.uuidString
        fields["generation"] = String(generation); fields["stream"] = stream
        fields["width"] = String(image.width); fields["height"] = String(image.height)
        fields["image"] = "\(key).png"
        captureFields[key] = fields
        scopedReferences[referenceKey(fields,frame:String(id))] = key
        emit(.init(event:"capture",capture:key,fields:fields),image:image,name:"\(key).png",cost:image.bytesPerRow*image.height)
    }
    func register(id: UUID, frame: UInt64, session: UUID, generation: Int, task: UInt64, source: CGImage, active: Bool = true) {
        guard isRecording else { return }
        if captured[lookup(session:session,generation:generation,frame:frame)] == nil {
            capture(source,id:frame,session:session,generation:generation,stream:"pre-recording-or-still",fields:["context":"기록 시작 전 또는 별도 정지 캡처"])
        }
        tasks[id] = "task-\(id)"; taskCaptures[id] = captured[lookup(session:session,generation:generation,frame:frame)]
        event("processing.registered",id:id,fields:["taskSequence":String(task),"startedBeforeRecording":String(!active)])
    }
    func taskStarted(_ id: UUID?) {
        guard let id, isRecording, tasks[id] != nil else { return }
        inFlight.insert(id)
        event("task.started", id:id)
    }
    func taskEnded(_ id: UUID?, cancelled: Bool, superseded: Bool) {
        guard let id, tasks[id] != nil else { return }
        let outcome = taskResults[id] ?? (cancelled ? "cancelled" : superseded ? "discarded" : "no_result")
        event("task.ended", id:id, fields:["outcome":outcome])
        inFlight.remove(id)
    }
    func beginWait(frame: UInt64, task: UUID? = nil, reason: String) -> UUID? {
        guard isRecording, let capture = task.flatMap({taskCaptures[$0]}) ?? latestByFrame[frame] else { return nil }
        let wait = UUID(); waitCaptures[wait] = capture
        if let task { taskResults[task] = "deferred" }
        emit(.init(event:"wait.started", capture:capture, task:task.flatMap {tasks[$0]}, fields:["waitID":wait.uuidString,"reason":reason]))
        return wait
    }
    func endWait(_ id: UUID?) {
        guard let id, let capture=waitCaptures.removeValue(forKey:id), isRecording || isFinishing else { return }
        emit(.init(event:"wait.ended",capture:capture,fields:["waitID":id.uuidString]))
    }
    static func regenerate(_ root: URL) throws {
        let data = try Data(contentsOf:root.appendingPathComponent("events.jsonl"))
        let rows = try data.split(separator:10).map { try JSONDecoder().decode(RefreshTraceRow.self,from:Data($0)) }
        try RefreshTraceStore.renderExisting(root:root,rows:rows)
    }
    func update(_ values: [String:String]) {
        guard isRecording || isFinishing else { return }
        let changed = values.filter { settings[$0.key] != $0.value }
        settings.merge(values) { _,new in new }
        if !changed.isEmpty { event("settings.changed",fields:changed) }
    }
    func event(_ name: String, id: UUID? = nil, fields makeFields: @autoclosure () -> [String:String] = [:]) {
        guard isRecording || (isFinishing && id.flatMap { tasks[$0] } != nil) else { return }
        let fields = makeFields()
        if let id {
            if name == "processing.phase", fields["phase"] == "completed", taskResults[id] != "failed" { taskResults[id] = "completed" }
            if name == "failure" { taskResults[id] = "failed" }
            if name == "capture.skipped" { taskResults[id] = "skipped" }
            if name == "processing.cancelled" { taskResults[id] = "cancelled" }
            if name == "result.discarded" { taskResults[id] = "discarded" }
        }
        if let id,tasks[id] != nil,["ax.requested","ocr.request"].contains(name) { inFlight.insert(id) }
        let capture = id != nil ? id.flatMap { taskCaptures[$0] } : (fields["frameID"].flatMap(UInt64.init).flatMap { latestByFrame[$0] } ?? latestCapture)
        let recordedFields = referenceFields(fields,capture:capture)
        emit(.init(event:name,capture:capture,task:id.map { tasks[$0] ?? "unrecorded-task-\($0)" },fields:recordedFields))
        if let id, ["processing.finished","processing.cancelled","failure"].contains(name) {
            inFlight.remove(id)
        }
    }
    func detail(_ name: String, frame: UInt64? = nil, id: UUID? = nil, fields: [String:String] = [:], boxes: [RefreshTraceBox] = [], values: [String:[Double]] = [:]) {
        guard isRecording || (isFinishing && id.flatMap { tasks[$0] } != nil) else { return }
        let capture = id != nil ? id.flatMap { taskCaptures[$0] } : (frame.flatMap { latestByFrame[$0] } ?? latestCapture)
        let fields = referenceFields(fields,capture:capture)
        emit(.init(event:name,capture:capture,task:id.map { tasks[$0] ?? "unrecorded-task-\($0)" },fields:fields,boxes:boxes,values:values))
    }
    private func referenceKey(_ fields:[String:String],frame:String)->String {
        [fields["session"] ?? "",fields["generation"] ?? "",fields["stream"] ?? "",frame].joined(separator:"|")
    }
    private func referenceFields(_ fields:[String:String],capture:String?) -> [String:String] {
        var result=fields
        if let capture,let scope=captureFields[capture],let reference=fields["referenceFrameID"] {
            result["referenceCapture"] = scopedReferences[referenceKey(scope,frame:reference)] ?? "outside-recording"
        }
        return result
    }
    func comparison(_ result:FrameComparisonResult, reference:FrameComparisonImage?, frame:UInt64,id:UUID? = nil) {
        guard isRecording else { return }
        var values:[String:[Double]] = [:]
        if let current = result.current { values["current"] = current.pixels.map(Double.init); values["size"] = [Double(current.width),Double(current.height)] }
        if let reference { values["previous"] = reference.pixels.map(Double.init) }
        detail("comparison",frame:frame,id:id,fields:["referenceFrameID":reference.map { String($0.frameID) } ?? "", "threshold":String(FrameComparisonProfile.threshold),"divisor":String(FrameComparisonProfile.divisor),"known":String(result.regions != nil)],
            boxes:(result.regions ?? []).map { RefreshTraceBox($0,kind:"dirty") },values:values)
    }
    func axResult(_ snapshot:AXExtractionSnapshot,request:AXExtractionRequest,image:CGImage,id:UUID?) {
        guard isRecording || isFinishing else { return }
        let region=request.selectionRegion
        let sx=CGFloat(image.width)/region.width, sy=CGFloat(image.height)/region.height
        func pixels(_ r:CGRect)->CGRect { CGRect(x:(r.minX-region.minX)*sx,y:(r.minY-region.minY)*sy,width:r.width*sx,height:r.height*sy) }
        let meta=(try? JSONSerialization.jsonObject(with:snapshot.metadata)) as? [String:Any]
        let partial=meta?["partialCollection"] as? [String:Any] ?? [:]
        let containers=partial["traceContainers"] as? [[String:Any]] ?? []
        var boxes=containers.compactMap { c -> RefreshTraceBox? in
            guard let a=c["rect"] as? [Double],a.count==4 else {return nil}
            return RefreshTraceBox(pixels(CGRect(x:a[0],y:a[1],width:a[2],height:a[3])),kind:c["kind"] as? String ?? "invalidated",label:"container \(c["index"] ?? "") · \(c["reason"] ?? "unrecorded") · native \(c["nativeReads"] ?? 0) / reused \(c["hits"] ?? 0)")
        }
        if let nodes=partial["traceNodes"] as? [[String:Any]],request.partialReference != nil {
            let ids=Set(nodes.filter { ($0["nativeReads"] as? Int ?? 0)>0 }.compactMap { $0["node"] as? Int })
            boxes += snapshot.paragraphUnits.filter { ids.contains($0.node) }.map { p in
                RefreshTraceBox(pixels(CGRect(x:p.box.x,y:p.box.y,width:p.box.width,height:p.box.height)),kind:"actual",label:"node \(p.node) · native reads")
            }
        }
        if request.partialReference == nil || partial["strategy"] as? String == "full" {
            boxes += snapshot.paragraphUnits.map { p in RefreshTraceBox(pixels(CGRect(x:p.box.x,y:p.box.y,width:p.box.width,height:p.box.height)),kind:"actual",label:"node \(p.node)") }
        }
        detail("ax.actual",id:id,fields:["strategy":partial["strategy"] as? String ?? "full","reason":partial["reason"] as? String ?? "full_requested","nativeReads":String(describing:partial["nativeReads"] ?? ""),"status":snapshot.status.rawValue,"reuseDecisions":String(describing:partial["reuseDecisions"] ?? [:])],boxes:boxes)
    }
    func yomi(prepared:AXYomiAlignment.Prepared,result:AXYomiAlignment.Result,snapshot:AXExtractionSnapshot,selection:CGRect,image:CGImage,id:UUID?) {
        guard isRecording || isFinishing else { return }
        let sx=CGFloat(image.width)/selection.width,sy=CGFloat(image.height)/selection.height
        if let id { asset("yomi-recognition.json",id:id,document:.init(prepared.lines.map(\.1),estimatedBytes:prepared.lines.count*2048)) }
        var boxes=result.recognizedRegions.map { RefreshTraceBox($0,kind:"actual",label:"Yomi recognition · \(result.recognitionStrategy)") }
        if result.reusedLines > 0 {
            for (_,line) in prepared.lines {
                let rect=AXYomiRecognition.rect(line.Box,scale:Double(image.width)/selection.width)
                if !result.recognizedRegions.contains(where:{$0.intersects(rect)}) {
                    boxes.append(RefreshTraceBox(rect,kind:"reused",label:"Yomi cached line"))
                }
            }
        }
        let matches=Dictionary(grouping:result.matches,by:{$0.detection})
        for (index,line) in prepared.lines {
            for word in line.Words {
                let b=word.Box
                boxes.append(RefreshTraceBox(CGRect(x:CGFloat(b.Min.X)*sx,y:CGFloat(b.Min.Y)*sy,width:CGFloat(b.Max.X-b.Min.X)*sx,height:CGFloat(b.Max.Y-b.Min.Y)*sy),kind:matches[index] == nil ? "unmatched":"matched",label:"Yomi \(index)"))
            }
        }
        let body=AXYomiBody(snapshot:snapshot)
        let corrected=Dictionary(uniqueKeysWithValues:(result.snapshot?.paragraphUnits ?? []).map {($0.node,$0)})
        for p in snapshot.paragraphUnits where body?.paragraphIDs.contains(p.node) == true {
            for (i,line) in p.lineRanges.enumerated() {
                let b=line.box
                let r=CGRect(x:(b.x-selection.minX)*sx,y:(b.y-selection.minY)*sy,width:b.width*sx,height:b.height*sy)
                let match=result.matches.first { $0.node == p.node && $0.line == i }
                boxes.append(RefreshTraceBox(r,kind:"before",label:"AX \(p.node):\(i)"))
                if let final=corrected[p.node]?.lineRanges,final.indices.contains(i) {
                    let b=final[i].box
                    boxes.append(RefreshTraceBox(CGRect(x:(b.x-selection.minX)*sx,y:(b.y-selection.minY)*sy,width:b.width*sx,height:b.height*sy),kind:"after",label:"AX \(p.node):\(i) · dy=\((b.y-line.box.y)*sy)px"))
                } else if let dy=result.dy { boxes.append(RefreshTraceBox(r.offsetBy(dx:0,dy:dy*sy),kind:"after",label:"AX \(p.node):\(i) · dy=\(dy*sy)px")) }
                if let match { detail("yomi.match",id:id,fields:["node":String(p.node),"line":String(i),"detection":String(match.detection),"dyPoints":String(match.dy),"centerDeltaPixels":String(match.dy*sy),"accepted":String(result.inliers.contains(match))]) }
            }
        }
        for correction in result.corrections {
            var fields:[String:String]=["node":String(correction.node),"geometry":correction.geometry,"method":correction.decision.method,"dy":String(correction.decision.dy)]
            if let o=correction.observation {fields["startedNanoseconds"]=String(o.startedNanoseconds);fields["endedNanoseconds"]=String(o.endedNanoseconds);fields["provenance"]=o.provenance;fields["observationRequest"]=o.request}
            if let n=correction.decision.evidenceNode {fields["evidenceNode"]=String(n)}
            if let n=correction.decision.evidenceLine {fields["evidenceLine"]=String(n)}
            if let n=correction.decision.distanceNanoseconds {fields["distanceNanoseconds"]=String(n)}
            detail("yomi.coordinate",id:id,fields:fields)
        }
        detail("yomi",id:id,fields:result.fields,boxes:boxes)
    }
    func asset(_ label: String, id: UUID, image: CGImage? = nil, document: DiagnosticDocument? = nil) {
        // The capture and actual composite are sufficient for visual analysis.
        // Do not queue three redundant full-size AX renderer intermediates.
        if image != nil, label != "composite.png" { return }
        guard tasks[id] != nil, isRecording || isFinishing else { return }
        assetSerial += 1
        let name = "asset-\(assetSerial)-" + (image != nil ? "image.png" : "data.json")
        emit(.init(event:"asset",capture:taskCaptures[id],task:tasks[id],fields:["label":label,"file":name,"type":image != nil ? "image":"document"]),
             image:image,name:name,document:document,cost:image.map { $0.bytesPerRow*$0.height } ?? document?.estimatedBytes ?? 0)
    }
    private func emit(_ row: RefreshTraceRow, image: CGImage? = nil, name: String? = nil, document: DiagnosticDocument? = nil, cost: Int = 1024) {
        guard let store else { return }
        let cost = max(1024,cost)
        guard pendingBytes + cost <= limits.pendingBytes else {
            store.write(.init(event:"recording.omission",capture:row.capture,task:row.task,fields:["reason":"pending_memory_limit","event":row.event]),completion:{ _ in })
            if isRecording { stop(reason:"pending_memory_limit") }
            return
        }
        lastEventTime = ProcessInfo.processInfo.systemUptime
        pendingBytes += cost
        let current = token
        store.write(row,image:image,name:name,document:document) { error in
            Task { @MainActor in
                guard self.token == current else { return }
                self.pendingBytes -= cost
                if let error { self.lastError = error; if self.isRecording { self.stop(reason:"storage_failure_or_limit") } }
            }
        }
    }
    func stop(reason: String = "user") {
        guard isRecording else { return }
        stoppedAt = ProcessInfo.processInfo.systemUptime
        self.reason = reason
        isRecording = false; isFinishing = true; timer?.cancel(); timer = nil
        emit(.init(event:"recording.stopped",fields:["reason":reason])); onChange?()
        let current = token, deadline = ProcessInfo.processInfo.systemUptime + limits.drainSeconds
        drainTimer = Task {
            while !Task.isCancelled, self.token == current {
                let now = ProcessInfo.processInfo.systemUptime
                if now >= deadline || (self.inFlight.isEmpty && self.pendingBytes == 0 && now-self.lastEventTime >= 0.3) { self.finalize(); return }
                try? await Task.sleep(for:.milliseconds(50))
            }
        }
    }
    private func finalize() {
        guard let store, isFinishing else { return }
        drainTimer?.cancel(); drainTimer = nil
        for id in inFlight { emit(.init(event:"processing.incomplete",capture:taskCaptures[id],task:tasks[id],fields:["reason":"drain_timeout"])) }
        let current = token
        self.store = nil
        store.finish(reason:reason) { error in Task { @MainActor in
            guard self.token == current else { return }
            if let error { self.lastError = error }
            self.reportIsReady = error == nil
            self.isFinishing = false; self.onChange?()
        } }
    }
    func waitUntilFinished() async {
        while isFinishing { try? await Task.sleep(for:.milliseconds(10)) }
    }
    func recover(root: URL, acceptsLegacyMarker: Bool = false) {
        let launchedAt = Date()
        DispatchQueue.global(qos: .utility).async {
            let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
            let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: keys)) ?? []
            for folder in folders {
                guard let properties = try? folder.resourceValues(forKeys: Set(keys)),
                      properties.isDirectory == true, properties.isSymbolicLink == false else { continue }
                RefreshTraceStore.recoverMarkedDirectory(folder, acceptsLegacyMarker: acceptsLegacyMarker, before: launchedAt)
            }
        }
    }
}
