#if !LST_EXCLUDE_DEBUG_FEATURES
import AppKit
import NotionAXCore
import NotionAXReportSupport

/// Live native collector check. It does not change the document or replace fixed HTML reports.
@MainActor enum AXPartialVerificationRunner {
    static func run() async -> Int32 {
        do {
            _ = NSApplication.shared
            let input=try AXReportInput(arguments:CommandLine.arguments)
            guard let i=CommandLine.arguments.firstIndex(of:"--output"), i+1<CommandLine.arguments.count else { throw CocoaError(.fileWriteInvalidFileName) }
            let folder=URL(fileURLWithPath:CommandLine.arguments[i+1])
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            let provider=NativeSessionAXProvider()
            let r=input.request
            let controlIndex=CommandLine.arguments.firstIndex(of:"--ax-partial-control")
            let control=controlIndex.flatMap { $0+1<CommandLine.arguments.count ? URL(fileURLWithPath:CommandLine.arguments[$0+1]) : nil }
            let scrollCheck=CommandLine.arguments.contains("--ax-partial-scroll")
            let capture=ScreenCaptureEngine()
            if control != nil {
                guard let screen=NSScreen.screens.first(where: { screen in
                    guard let id=screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
                    return CGDisplayBounds(id.uint32Value).intersects(r.windowFrame)
                }), let display=screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { throw AXExtractionError.invalidRequest }
                let selection=appKitSelectionRect(for:r.selectionRegion,screenFrame:screen.frame,displayBounds:CGDisplayBounds(display.uint32Value))
                let target=CaptureApplication(processID:r.processID,bundleIdentifier:"notion.id",name:"Notion",anchorWindowID:r.windowID,anchorWindowFrame:r.windowFrame)
                try await capture.start(displayID:display.uint32Value,screenFrame:screen.frame,backingScale:screen.backingScaleFactor,
                    selection:selection,target:.application(target),policy:CapturePolicy(),onFrame:{ _,_,_,_ in })
            }
            defer { Task { await capture.stop() } }
            func request() -> AXExtractionRequest {
                AXExtractionRequest(processID:r.processID,windowID:r.windowID,windowFrame:r.windowFrame,
                    selectionRegion:r.selectionRegion,visibleFirst:CommandLine.arguments.contains("--ax-visible-first"),pruneOffscreenBranches:true)
            }
            let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
            func signature(_ snapshot:AXExtractionSnapshot) throws -> Data {
                // Compare the actual typed content/geometry/relationships, not timings/traces.
                var data=try encoder.encode(snapshot.observations)
                data.append(try encoder.encode(snapshot.paragraphUnits))
                data.append(try encoder.encode(snapshot.imageRegions))
                return data
            }
            func save(_ snapshot:AXExtractionSnapshot,_ name:String) throws {
                let path=folder.appendingPathComponent(name)
                try FileManager.default.createDirectory(at:path,withIntermediateDirectories:true)
                try snapshot.nodes.write(to:path.appendingPathComponent("rawAx.json"))
                try snapshot.paragraphs.write(to:path.appendingPathComponent("native-paragraphs.json"))
                try snapshot.metadata.write(to:path.appendingPathComponent("metadata.json"))
            }
            func seconds(_ start:ContinuousClock.Instant) -> Double {
                let d=start.duration(to:.now).components
                return Double(d.seconds)+Double(d.attoseconds)/1e18
            }
            var samples:[[String:Any]]=[]
            for index in 0..<5 {
                let before=control == nil ? nil : try await capture.captureStill()?.0
                let full=request()
                let baseline=try await provider.collect(full)
                await provider.commitCollection(requestID:full.diagnosticRequestID)
                var partial=request()
                partial.partialReference=full.diagnosticRequestID
                // Force one real paragraph's container fresh while reusing its neighbors.
                // The screen is unchanged, so a fresh control collection must agree.
                partial.changedRegions=[baseline.paragraphUnits.first?.box.cgRect ?? CGRect(x:r.selectionRegion.midX,y:r.selectionRegion.midY,width:2,height:2)]
                var comparisonSeconds=0.0
                var comparisonCPU=0.0
                var scrollAccepted=false
                if let control, let before {
                    try Data("{}".utf8).write(to:control.appendingPathComponent("ready-\(index).json"),options:.atomic)
                    let gate=control.appendingPathComponent("continue-\(index).json")
                    let deadline=ContinuousClock.now + .seconds(90)
                    while !FileManager.default.fileExists(atPath:gate.path),ContinuousClock.now<deadline { try await Task.sleep(for:.milliseconds(50)) }
                    guard FileManager.default.fileExists(atPath:gate.path), let after=try await capture.captureStill()?.0 else { throw CocoaError(.fileReadNoSuchFile) }
                    let cpu=OCRScrollVerificationRunner.cpuMilliseconds(), started=ContinuousClock.now
                    let comparison=await FrameComparisonWorker().compare(after,frameID:UInt64(index),reference:FrameComparisonImage.make(before,frameID:0,divisor:FrameComparisonProfile.divisor,quality:FrameComparisonProfile.quality))
                    let scroll=scrollCheck ? await FrameComparisonWorker().scroll(after,frameID:UInt64(index),
                        reference:FrameComparisonImage.make(before,frameID:0,divisor:1,quality:.none),
                        coarseReference:FrameComparisonImage.make(before,frameID:0,divisor:FrameComparisonProfile.divisor,quality:FrameComparisonProfile.quality),
                        coarseCurrent:comparison.current,attempt:true) : nil
                    comparisonSeconds=seconds(started)
                    comparisonCPU=OCRScrollVerificationRunner.cpuMilliseconds()-cpu
                    scrollAccepted=scroll?.plan != nil
                    if let plan=scroll?.plan {
                        let sx=r.selectionRegion.width/CGFloat(after.width),sy=r.selectionRegion.height/CGFloat(after.height)
                        partial.scrollReuse=AXScrollReuse(deltaY:CGFloat(plan.geometry.deltaY)*sy,
                            body:CGRect(x:r.selectionRegion.minX+plan.geometry.body.minX*sx,y:r.selectionRegion.minY+plan.geometry.body.minY*sy,
                                width:plan.geometry.body.width*sx,height:plan.geometry.body.height*sy))
                        partial.changedRegions=plan.dirty.map { CGRect(x:r.selectionRegion.minX+$0.minX*sx,y:r.selectionRegion.minY+$0.minY*sy,width:$0.width*sx,height:$0.height*sy) }
                    } else if scrollCheck { partial.partialReference=nil; partial.changedRegions=[] }
                    else if let dirty=comparison.regions, !dirty.isEmpty {
                        let sx=r.selectionRegion.width/CGFloat(after.width), sy=r.selectionRegion.height/CGFloat(after.height)
                        partial.changedRegions=dirty.map { CGRect(x:r.selectionRegion.minX+$0.minX*sx,y:r.selectionRegion.minY+$0.minY*sy,width:$0.width*sx,height:$0.height*sy) }
                    } else { partial.partialReference=nil; partial.changedRegions=[] }
                    for (name,image) in [("before",before),("after",after)] {
                        let png=NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:])
                        try png?.write(to:folder.appendingPathComponent("\(index)-\(name).png"))
                    }
                }
                // A first native read after UI replay can include Notion's pending
                // layout work. Record that separately rather than attributing it to
                // partial collection or comparing a cold call to a warm full call.
                var firstReadSeconds:Double?
                if control != nil {
                    let warm=ContinuousClock.now
                    _ = try await provider.collect(request()) // deliberately not committed
                    firstReadSeconds=seconds(warm)
                }
                let cpu=OCRScrollVerificationRunner.cpuMilliseconds()
                let t=ContinuousClock.now
                let reused=try await provider.collect(partial)
                let partialSeconds=seconds(t)
                let partialCPU=OCRScrollVerificationRunner.cpuMilliseconds()-cpu
                let fullCPUStart=OCRScrollVerificationRunner.cpuMilliseconds()
                let f=ContinuousClock.now
                let control=try await provider.collect(request())
                let fullSeconds=seconds(f)
                let fullCPU=OCRScrollVerificationRunner.cpuMilliseconds()-fullCPUStart
                let equal=try signature(reused) == signature(control)
                let metadata=(try JSONSerialization.jsonObject(with:reused.metadata)) as! [String:Any]
                samples.append(["index":index,"equal":equal,"baselineStatus":baseline.status.rawValue,
                    "partialStatus":reused.status.rawValue,"controlStatus":control.status.rawValue,
                    "partialSeconds":partialSeconds,"fullSeconds":fullSeconds,
                    "partialCPU":partialCPU,"fullCPU":fullCPU,"comparisonSeconds":comparisonSeconds,"comparisonCPU":comparisonCPU,
                    "scrollAccepted":scrollAccepted,
                    "firstReadAfterChangeSeconds":firstReadSeconds as Any? ?? NSNull(),
                    "changedRegions":partial.changedRegions.map { ["x":$0.minX,"y":$0.minY,"width":$0.width,"height":$0.height] },
                    "partialCollection":metadata["partialCollection"] ?? [:]])
                try save(baseline,"\(index)-baseline"); try save(reused,"\(index)-partial"); try save(control,"\(index)-control")
            }
            await provider.endSession()
            try JSONSerialization.data(withJSONObject:samples,options:[.sortedKeys,.prettyPrinted]).write(to:folder.appendingPathComponent("summary.json"))
            print(folder.path)
            return samples.allSatisfy { $0["equal"] as? Bool == true } ? 0 : 2
        } catch { fputs("AX partial verification failed: \(error)\n",stderr); return 1 }
    }
}
#endif
