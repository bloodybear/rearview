import AppKit
import ImageIO

/// Explicit offline verification command. Uses the product OCR service and bundled bridge.
/// Does not change preferences, contact a service, or start a translation session.
@MainActor enum YomiIntegrationRunner {
    static func run() async -> Int32 {
        do {
            let args = CommandLine.arguments
            guard let index = (args.firstIndex(of:"--verify-yomi") ?? args.firstIndex(of:"--verify-vision")), index+2 < args.count else { return 2 }
            let root = URL(fileURLWithPath:args[index+1]), output = URL(fileURLWithPath:args[index+2])
            let base = root.appendingPathComponent(".local/yomi/gonogo")
            func json(_ url:URL) throws -> Any { try JSONSerialization.jsonObject(with:Data(contentsOf:url)) }
            func image(_ path:String) throws -> CGImage {
                guard let source=CGImageSourceCreateWithURL(URL(fileURLWithPath:path) as CFURL,nil),
                      let image=CGImageSourceCreateImageAtIndex(source,0,nil) else { throw CocoaError(.fileReadCorruptFile) }
                return image
            }
            let corpus = try json(base.appendingPathComponent("corpus.json")) as! [[String:Any]]
            if args.contains("--verify-vision") {
                let previous = try json(base.appendingPathComponent("corpus-vision.json")) as! [String:Any]
                let baseline = Dictionary(uniqueKeysWithValues:(previous["results"] as! [[String:Any]]).map { ($0["id"] as! String,$0) })
                var mismatches:[String]=[]
                let service=OCRService()
                for row in corpus {
                    let id=row["id"] as! String
                    let result=try await service.recognize(image:image(row["path"] as! String),mode:.realtime,context:.init(provider:.vision))
                    let expected=baseline[id]!["results"] as! [[String:Any]]
                    let same=result.debugItems.count==expected.count && zip(result.debugItems,expected).allSatisfy { item,old in
                        let rect=old["box"] as! [Double]
                        return item.rawText == old["text"] as? String && item.confidence == (old["confidence"] as? NSNumber)?.floatValue &&
                            zip([item.normalizedRect.minX,item.normalizedRect.minY,item.normalizedRect.width,item.normalizedRect.height],rect).allSatisfy { abs($0-$1)<1e-9 }
                    }
                    if !same { mismatches.append(id) }
                }
                let report:[String:Any]=["provider":"vision","corpusCount":corpus.count,"mismatches":mismatches,"passed":mismatches.isEmpty]
                try FileManager.default.createDirectory(at:output.deletingLastPathComponent(),withIntermediateDirectories:true)
                try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:output,options:.atomic)
                print(output.path)
                return mismatches.isEmpty ? 0 : 1
            }
            let previous = try json(base.appendingPathComponent("corpus-yomi4.json")) as! [String:Any]
            let baseline = Dictionary(uniqueKeysWithValues: (previous["results"] as! [[String:Any]]).map { ($0["id"] as! String,$0) })
            var mismatch:[String]=[], checked=0
            var cold:[String:Double]=[:]
            let service=OCRService()
            for row in corpus {
                let id=row["id"] as! String, pixels=try image(row["path"] as! String), scale=(row["scale"] as! NSNumber).doubleValue
                let predictionStart=DispatchTime.now().uptimeNanoseconds
                let raw=try await YomiOCR.shared.recognize(pixels,scale:scale)
                if checked == 0 { cold=["wallMS":Double(DispatchTime.now().uptimeNanoseconds-predictionStart)/1e6,"modelMS":raw.model_ms,"readMS":raw.read_ms] }
                let expected=try JSONDecoder().decode([YomiOCRResult.Line].self,from:JSONSerialization.data(withJSONObject:baseline[id]!["results"]!))
                if (raw.lines ?? []) != expected { mismatch.append(id) }
                let batch=try await service.recognize(image:pixels,mode:.realtime,context:.init(provider:.yomi,captureScale:scale))
                for line in batch.lines {
                    guard let fragments=line.selectionGeometrySource?.fragments(),fragments.map(\.text).joined()==line.sourceText,
                          fragments.allSatisfy({ $0.normalizedRect.minX.isFinite && $0.normalizedRect.minY.isFinite && $0.normalizedRect.width >= 0 && $0.normalizedRect.height >= 0 })
                    else { throw NSError(domain:"YomiVerification",code:1,userInfo:[NSLocalizedDescriptionKey:"Invalid character geometry: \(id)"]) }
                }
                checked += 1
            }
            let workloads=try json(base.appendingPathComponent("inputs.json")) as! [[String:Any]]
            var timings:[[String:Any]]=[]
            func cpu() -> Double { var r=rusage();getrusage(RUSAGE_SELF,&r);return Double(r.ru_utime.tv_sec+r.ru_stime.tv_sec)*1000+Double(r.ru_utime.tv_usec+r.ru_stime.tv_usec)/1000 }
            for row in workloads where ["dense5k","line"].contains(row["id"] as! String) {
                let pixels=try image(row["path"] as! String),scale=(row["scale"] as! NSNumber).doubleValue
                for provider in OCRProvider.allCases {
                    var walls:[Double]=[],cpus:[Double]=[]
                    for i in 0..<15 {
                        let start=DispatchTime.now().uptimeNanoseconds,c=cpu()
                        _=try await service.recognize(image:pixels,mode:.realtime,context:.init(provider:provider,captureScale:scale))
                        if i>=3 { walls.append(Double(DispatchTime.now().uptimeNanoseconds-start)/1e6);cpus.append(cpu()-c) }
                    }
                    walls.sort();cpus.sort()
                    timings.append(["id":row["id"]!,"provider":provider.rawValue,"wallMedianMS":walls[walls.count/2],"cpuMedianMS":cpus[cpus.count/2]])
                }
            }
            // Exercise a nonzero ROI origin using unchanged retained pixels, not a
            // fixture-specific recognition exception or text correction.
            let lineInput = workloads.first { $0["id"] as? String == "line" }!
            let linePixels = try image(lineInput["path"] as! String)
            let lineScale = (lineInput["scale"] as! NSNumber).doubleValue
            let canvasWidth = linePixels.width+200, canvasHeight = linePixels.height+100
            let canvas = CGContext(data:nil,width:canvasWidth,height:canvasHeight,bitsPerComponent:8,bytesPerRow:0,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
            canvas.setFillColor(gray:1,alpha:1);canvas.fill(CGRect(x:0,y:0,width:canvasWidth,height:canvasHeight))
            canvas.draw(linePixels,in:CGRect(x:80,y:40,width:linePixels.width,height:linePixels.height))
            let roi = CGRect(x:80.0/Double(canvasWidth),y:40.0/Double(canvasHeight),
                width:Double(linePixels.width)/Double(canvasWidth),height:Double(linePixels.height)/Double(canvasHeight))
            let original = try await service.recognize(image:linePixels,mode:.realtime,context:.init(provider:.yomi,captureScale:lineScale))
            let placed = try await service.recognize(image:canvas.makeImage()!,mode:.refinement,regionOfInterest:roi,context:.init(provider:.yomi,captureScale:lineScale))
            func close(_ a:CGRect,_ b:CGRect) -> Bool {
                zip([a.minX,a.minY,a.width,a.height],[b.minX,b.minY,b.width,b.height]).allSatisfy { abs($0-$1)<1e-9 }
            }
            func mapped(_ rect:CGRect) -> CGRect {
                CGRect(x:roi.minX+rect.minX*roi.width,y:roi.minY+rect.minY*roi.height,width:rect.width*roi.width,height:rect.height*roi.height)
            }
            let roiPassed = !original.lines.isEmpty && original.lines.count==placed.lines.count && zip(original.lines,placed.lines).allSatisfy { a,b in
                a.sourceText==b.sourceText && close(mapped(a.normalizedRect),b.normalizedRect) &&
                zip(a.selectionGeometrySource!.fragments(),b.selectionGeometrySource!.fragments()).allSatisfy { x,y in x.text==y.text && close(mapped(x.normalizedRect),y.normalizedRect) }
            }
            guard roiPassed else { throw NSError(domain:"YomiVerification",code:2,userInfo:[NSLocalizedDescriptionKey:"ROI text or geometry mismatch"]) }
            let oneXContext = CGContext(data:nil,width:max(1,linePixels.width/2),height:max(1,linePixels.height/2),bitsPerComponent:8,bytesPerRow:0,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
            oneXContext.interpolationQuality = .high
            oneXContext.draw(linePixels,in:CGRect(x:0,y:0,width:max(1,linePixels.width/2),height:max(1,linePixels.height/2)))
            let oneX = oneXContext.makeImage()!
            let oneXResult = try await service.recognize(image:oneX,mode:.realtime,context:.init(provider:.yomi,captureScale:1))
            guard oneXResult.rawObservationCount > 0 else { throw NSError(domain:"YomiVerification",code:3,userInfo:[NSLocalizedDescriptionKey:"1x recognition returned no observations"]) }
            // Cancellation after entry, then a successful request, checks token cleanup.
            let dense=workloads.first { $0["id"] as? String == "dense5k" }!
            let denseImage=try image(dense["path"] as! String),denseScale=(dense["scale"] as! NSNumber).doubleValue
            let task=Task { try await YomiOCR.shared.recognize(denseImage,scale:denseScale) }
            try await Task.sleep(for:.milliseconds(10));task.cancel()
            var cancellationPassed=false
            do { _=try await task.value } catch { cancellationPassed=error is CancellationError || (error as NSError).localizedDescription.contains("context canceled") }
            _=try await YomiOCR.shared.recognize(denseImage,scale:denseScale)
            var report:[String:Any]=["model":YomiOCR.modelVersion,"workers":4,"cold":cold,"corpusCount":checked,"corpusMismatches":mismatch,"timings":timings,"cancellationPassed":cancellationPassed,"roiPassed":roiPassed,"oneXObservations":oneXResult.rawObservationCount]
            func save() throws {
                var usage=rusage();getrusage(RUSAGE_SELF,&usage)
                report["peakRSSBytes"]=usage.ru_maxrss
                try FileManager.default.createDirectory(at:output.deletingLastPathComponent(),withIntermediateDirectories:true)
                try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:output,options:.atomic)
            }
            try save()
            if let i=args.firstIndex(of:"--sustain-seconds"),i+1<args.count,let seconds=Double(args[i+1]),seconds>0 {
                let start=DispatchTime.now().uptimeNanoseconds,c=cpu();var count=0,skipped=0,maxWall=0.0,lastSave=0
                var slots=0
                while Double(DispatchTime.now().uptimeNanoseconds-start)/1e9 < seconds {
                    let target=Double(slots)*0.5,elapsed=Double(DispatchTime.now().uptimeNanoseconds-start)/1e9
                    if target>elapsed {try await Task.sleep(for:.seconds(target-elapsed))}
                    if Double(DispatchTime.now().uptimeNanoseconds-start)/1e9 >= seconds {break}
                    let s=DispatchTime.now().uptimeNanoseconds
                    _=try await service.recognize(image:denseImage,mode:.realtime,context:.init(provider:.yomi,captureScale:denseScale))
                    maxWall=max(maxWall,Double(DispatchTime.now().uptimeNanoseconds-s)/1e6);count += 1;slots += 1
                    let due=Int(Double(DispatchTime.now().uptimeNanoseconds-start)/1e9/0.5)
                    if due>slots {skipped += due-slots;slots=due}
                    report["sustained"]=["seconds":Double(DispatchTime.now().uptimeNanoseconds-start)/1e9,"completed":count,"skipped":skipped,"cpuMS":cpu()-c,"maxWallMS":maxWall,"thermalState":ProcessInfo.processInfo.thermalState.rawValue]
                    if count-lastSave>=20 {try save();lastSave=count}
                }
                report["sustainedComplete"]=true
            }
            report["passed"]=mismatch.isEmpty && checked==266 && cancellationPassed
            try save()
            print("Yomi verification: \(checked) crops, \(mismatch.count) mismatches; \(output.path)")
            return mismatch.isEmpty && cancellationPassed ? 0 : 1
        } catch { fputs("Yomi verification failed: \(error)\n",stderr); return 1 }
    }
}
