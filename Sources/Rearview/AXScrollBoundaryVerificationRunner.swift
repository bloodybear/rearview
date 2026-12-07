#if !LST_EXCLUDE_DEBUG_FEATURES
import AppKit
import NotionAXCore
import NotionAXReportSupport

/// Explicit live verification only. External fixture replay scrolls the same document
/// between ready/continue files; no user preferences or source content are edited.
@MainActor enum AXScrollBoundaryVerificationRunner {
    static func run() async -> Int32 {
        do {
            func option(_ name:String) throws -> String {
                guard let i=CommandLine.arguments.firstIndex(of:name),i+1<CommandLine.arguments.count else {throw CocoaError(.coderInvalidValue)}
                return CommandLine.arguments[i+1]
            }
            let input=try AXReportInput(arguments:CommandLine.arguments)
            let output=URL(fileURLWithPath:try option("--boundary-output"))
            try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
            let provider=NativeSessionAXProvider(),wide=input.request
            let measured=try await provider.collect(wide)
            let boxes=measured.paragraphUnits.map(\.box.cgRect).filter{$0.width>200}
            guard let right=boxes.map(\.maxX).max() else {throw CocoaError(.coderValueNotFound)}
            let original=wide.selectionRegion
            let region=CGRect(x:original.minX,y:original.minY,width:min(original.maxX,right)-20-original.minX,height:original.height)
            guard region.width>200 else {throw CocoaError(.coderInvalidValue)}
            func request() -> AXExtractionRequest {
                var r=AXExtractionRequest(processID:wide.processID,windowID:wide.windowID,windowFrame:wide.windowFrame,selectionRegion:region)
                r.collectRefreshTrace=true;return r
            }
            func save(_ snapshot:AXExtractionSnapshot,_ name:String) throws {
                let dir=output.appendingPathComponent(name);try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
                for (file,data) in [("nodes.json",snapshot.nodes),("paragraphs.json",snapshot.paragraphs),("metadata.json",snapshot.metadata)] {try data.write(to:dir.appendingPathComponent(file))}
            }
            var baseRequest=request(),baseline=try await provider.collect(baseRequest)
            await provider.commitCollection(requestID:baseRequest.diagnosticRequestID)
            try save(baseline,"baseline")
            var reports:[[String:Any]]=[]
            for phase in 1...2 {
                try Data("ready".utf8).write(to:output.appendingPathComponent("ready-\(phase)"))
                let gate=output.appendingPathComponent("continue-\(phase)")
                let deadline=ContinuousClock.now + .seconds(120)
                while !FileManager.default.fileExists(atPath:gate.path),ContinuousClock.now<deadline {try await Task.sleep(for:.milliseconds(100))}
                guard FileManager.default.fileExists(atPath:gate.path) else {throw CocoaError(.fileReadNoSuchFile)}
                let fresh=try await provider.collect(request())
                try save(fresh,"\(phase)-full")
                let oldGroups=Dictionary(grouping:baseline.paragraphUnits,by: \.text)
                let newGroups=Dictionary(grouping:fresh.paragraphUnits,by: \.text)
                let shifts=oldGroups.compactMap { key,values -> CGFloat? in
                    guard values.count==1,let after=newGroups[key],after.count==1,abs(values[0].box.x-after[0].box.x)<1 else {return nil}
                    let d=after[0].box.y-values[0].box.y
                    return abs(d)>3 ? CGFloat(d):nil
                }.sorted()
                try JSONSerialization.data(withJSONObject:["shifts":shifts.map(Double.init),"selectionHeight":region.height],options:[.prettyPrinted,.sortedKeys]).write(to:output.appendingPathComponent("motion-\(phase).json"))
                guard shifts.count>=3 else {throw CocoaError(.coderValueNotFound)}
                let dy=shifts[shifts.count/2]
                guard abs(dy)<region.height/2,shifts.filter({abs($0-dy)<1}).count>=3 else {throw CocoaError(.coderReadCorrupt)}
                var partial=request();partial.partialReference=baseRequest.diagnosticRequestID
                partial.scrollReuse=AXScrollReuse(deltaY:dy,body:region)
                let strip=min(region.height,abs(dy)+2)
                partial.changedRegions=[CGRect(x:region.minX,y:dy<0 ? region.maxY-strip:region.minY,width:region.width,height:strip)]
                let reused=try await provider.collect(partial)
                try save(fresh,"\(phase)-full");try save(reused,"\(phase)-reuse")
                let differences=compare(reused,fresh)
                let metadata=try JSONSerialization.jsonObject(with:reused.metadata) as! [String:Any]
                let cache=metadata["partialCollection"] as? [String:Any] ?? [:]
                reports.append(["phase":phase,"deltaY":Double(dy),"selection":["x":region.minX,"y":region.minY,"width":region.width,"height":region.height],"fullParagraphs":fresh.paragraphUnits.count,"reuseParagraphs":reused.paragraphUnits.count,"differences":differences,"partialCollection":cache])
                try JSONSerialization.data(withJSONObject:reports,options:[.prettyPrinted,.sortedKeys]).write(to:output.appendingPathComponent("verification.json"))
                guard differences.isEmpty,(cache["movedContainers"] as? Int ?? 0)>0,(cache["reusedReads"] as? Int ?? 0)>0 else {throw CocoaError(.coderReadCorrupt)}
                await provider.commitCollection(requestID:partial.diagnosticRequestID)
                baseline=reused;baseRequest=partial
            }
            print(output.path);return 0
        } catch {fputs("AX boundary verification failed: \(error)\n",stderr);return 1}
    }
    private static func compare(_ lhs:AXExtractionSnapshot,_ rhs:AXExtractionSnapshot) -> [String] {
        var errors:[String]=[]
        let a=lhs.paragraphUnits.sorted{$0.text == $1.text ? $0.box.y<$1.box.y:$0.text<$1.text}
        let b=rhs.paragraphUnits.sorted{$0.text == $1.text ? $0.box.y<$1.box.y:$0.text<$1.text}
        guard a.count==b.count else {return ["paragraph_count"]}
        func close(_ a:AXBox,_ b:AXBox)->Bool{zip([a.x,a.y,a.width,a.height],[b.x,b.y,b.width,b.height]).allSatisfy{abs($0-$1)<=0.75}}
        for (i,pair) in zip(a,b).enumerated(){let (x,y)=pair
            if x.text != y.text {errors.append("\(i):text")}
            if !close(x.box,y.box) {errors.append("\(i):box")}
            if !close(x.originalBox ?? x.box,y.originalBox ?? y.box) {errors.append("\(i):original_box")}
            if x.lineRanges.count != y.lineRanges.count {errors.append("\(i):line_count");continue}
            for (j,line) in zip(x.lineRanges,y.lineRanges).enumerated(){if line.0.text != line.1.text || line.0.rangeStart != line.1.rangeStart || line.0.rangeLength != line.1.rangeLength || !close(line.0.box,line.1.box){errors.append("\(i):line:\(j)")}}
        }
        return errors
    }
}
#endif
