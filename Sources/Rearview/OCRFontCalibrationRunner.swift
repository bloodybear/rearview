#if DEBUG
import AppKit
import CoreText
import ImageIO
import NotionAXCore
@preconcurrency import Translation

/// Paired, offline measurements over real captured documents. Raw artifacts stay local.
@MainActor enum OCRFontCalibrationRunner {
    struct Input: Codable { let scenario, role, folder: String }
    struct Pair: Codable {
        let scenario, role, provider, source: String
        let box: CGRect
        let axHeight: Double
        let axFont: Double
        let ocrHeight: Double
        var translation: String?
        var translationStatus: String?
        var beforeDisplayedText: String?
        var afterDisplayedText: String?
        var beforeFont: Double?
        var afterFont: Double?
        var beforeFrame: CGRect?
        var afterFrame: CGRect?
        var lines: Int?
    }
    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return .nan }
        return (sorted[(sorted.count-1)/2] + sorted[sorted.count/2])/2
    }
    static func normalized(_ source: String) -> String {
        source.filter { !$0.isWhitespace }
    }
    static func font(_ height: Double) -> Double {
        let probe = CTFontCreateUIFontForLanguage(.system, 1, nil)!
        return height * 0.98 / Double(CTFontGetAscent(probe)+CTFontGetDescent(probe)+max(0,CTFontGetLeading(probe)))
    }
    static func save<T: Encodable>(_ value: T, _ url: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
        try encoder.encode(value).write(to:url,options:.atomic)
    }
    static func run() async -> Int32 {
        guard #available(macOS 26, *) else { return 2 }
        do {
            let args = CommandLine.arguments
            guard let i=args.firstIndex(of:"--calibrate-ocr-fonts"),i+2<args.count else { return 2 }
            let inputURL=URL(fileURLWithPath:args[i+1]), output=URL(fileURLWithPath:args[i+2])
            let inputs=try JSONDecoder().decode([Input].self,from:Data(contentsOf:inputURL))
            try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
            let service=OCRService()
            var pairs:[Pair]=[], images:[String:CGImage]=[:], obstacles:[String:[MirrorItem]]=[:]
            var counts:[[String:Any]]=[]
            if args.contains("--rerender") {
                pairs=try JSONDecoder().decode([Pair].self,from:Data(contentsOf:output.appendingPathComponent("pairs.json")))
                let stored=try JSONDecoder().decode([String:[CGRect]].self,from:Data(contentsOf:output.appendingPathComponent("obstacles.json")))
                obstacles=stored.mapValues { boxes in boxes.map { MirrorItem(id:UUID(),translatedText:"",presentation:.selectionOnly,
                    normalizedRect:$0,background:.lightBackground,foreground:.darkText) } }
                counts=(try JSONSerialization.jsonObject(with:Data(contentsOf:output.appendingPathComponent("coverage.json"))) as? [String:Any])?["coverage"] as? [[String:Any]] ?? []
                for input in inputs {
                    guard let source=CGImageSourceCreateWithURL(output.appendingPathComponent("\(input.scenario)-source.png") as CFURL,nil),
                          let image=CGImageSourceCreateImageAtIndex(source,0,nil) else {throw CocoaError(.fileReadCorruptFile)}
                    images[input.scenario]=image
                }
            } else {
            for input in inputs {
                let folder=URL(fileURLWithPath:input.folder)
                func data(_ name:String)throws->Data { try Data(contentsOf:folder.appendingPathComponent(name)) }
                struct Metadata:Decodable { let windowFrame,selectionRegion: AXBox }
                struct Units:Decodable { let units:[AXParagraph] }
                let meta=try JSONDecoder().decode(Metadata.self,from:data("metadata.json"))
                let diagnostics=(try? JSONDecoder().decode([AXRenderDiagnostic].self,from:data("render-layout.json"))) ?? []
                let paragraphs=try JSONDecoder().decode(Units.self,from:data("native-paragraphs.json")).units
                let nodes=try JSONDecoder().decode([AXNode].self,from:data("rawAx.json"))
                let observations=Dictionary(uniqueKeysWithValues:nodes.map {($0.id,$0)})
                guard let source=CGImageSourceCreateWithData(try data(FileManager.default.fileExists(atPath:folder.appendingPathComponent("render-source.png").path) ? "render-source.png" : "screen.png") as CFData,nil),
                      let full=CGImageSourceCreateImageAtIndex(source,0,nil) else { throw CocoaError(.coderInvalidValue) }
                let captureRegion=FileManager.default.fileExists(atPath:folder.appendingPathComponent("render-source.png").path) ? meta.selectionRegion : meta.windowFrame
                let sx=Double(full.width)/captureRegion.width,sy=Double(full.height)/captureRegion.height
                guard abs(sx-sy)<0.02 else { throw CocoaError(.coderInvalidValue) }
                let region=meta.selectionRegion.cgRect
                let crop=CGRect(x:(region.minX-captureRegion.x)*sx,y:(region.minY-captureRegion.y)*sy,width:region.width*sx,height:region.height*sy).integral
                guard let cropped=full.cropping(to:crop),
                      let bitmap=CGContext(data:nil,width:cropped.width,height:cropped.height,bitsPerComponent:8,bytesPerRow:0,
                        space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CocoaError(.coderInvalidValue) }
                bitmap.draw(cropped,in:CGRect(x:0,y:0,width:cropped.width,height:cropped.height))
                guard let image=bitmap.makeImage() else { throw CocoaError(.coderInvalidValue) }
                images[input.scenario]=image
                try NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:])!.write(to:output.appendingPathComponent("\(input.scenario)-source.png"))
                var references:[(text:String,box:CGRect,height:Double,font:Double)]=[]
                for paragraph in paragraphs where paragraph.inlineContent == nil && !paragraph.isCodeBlock {
                    guard paragraph.lineRangeStatus == "complete_unverified" else { continue }
                    let selectedHeight=AXFontHeight.select(lines:paragraph.lineRanges,source:paragraph.lineSourceText ?? paragraph.text,
                        ids:paragraph.lineSourceNodes ?? paragraph.members,nodes:observations,clips:paragraph.baseDisplayRegions.map(\.cgRect))
                    let native=diagnostics.filter { $0.node==paragraph.node && $0.status=="rendered" }
                    let nativeFonts=Set(native.map(\.fontSize))
                    guard diagnostics.isEmpty || nativeFonts.count==1 else { continue }
                    let height=native.first?.selectedFontHeight ?? selectedHeight
                    let actualFont=native.first?.fontSize ?? font(height*sy)
                    guard abs(actualFont-font(height*sy))<0.001 else { throw CocoaError(.coderInvalidValue) }
                    for line in paragraph.lineRanges {
                        let r=line.box.cgRect
                        guard region.insetBy(dx:1,dy:1).contains(r),line.text.count>=4,height>=8,
                              LanguageProtector.containsSourceLanguage(line.text,direction:.japaneseToKorean) else { continue }
                        references.append((line.text,CGRect(x:(r.minX-captureRegion.x)*sx-crop.minX,
                            y:Double(image.height)-((r.maxY-captureRegion.y)*sy-crop.minY),width:r.width*sx,height:r.height*sy),height*sy,actualFont))
                    }
                }
                for provider in OCRProvider.allCases {
                    let batch=try await service.recognize(image:image,mode:.realtime,settings:.defaultProfile(for:.realtime),direction:.japaneseToKorean,
                        context:OCRRequestContext(provider:provider,captureScale:sx))
                    obstacles[input.scenario+provider.rawValue]=batch.lines.map { line in
                        MirrorItem(id:UUID(),translatedText:line.sourceText,presentation:.selectionOnly,normalizedRect:line.normalizedRect,
                            background:line.background,foreground:line.foreground)
                    }
                    var used=Set<Int>(), matched=0
                    for line in batch.lines {
                        let r=CGRect(x:line.normalizedRect.minX*Double(image.width),y:line.normalizedRect.minY*Double(image.height),
                            width:line.normalizedRect.width*Double(image.width),height:line.normalizedRect.height*Double(image.height))
                        let candidates=references.indices.filter { index in
                            guard !used.contains(index),normalized(references[index].text)==normalized(line.sourceText) else { return false }
                            let other=references[index].box,overlap=r.intersection(other)
                            return !overlap.isNull && overlap.height/min(r.height,other.height)>0.5 && overlap.width/min(r.width,other.width)>0.5
                        }
                        guard candidates.count==1,let selected=candidates.first else { continue }
                        used.insert(selected);matched+=1
                        let ref=references[selected]
                        pairs.append(Pair(scenario:input.scenario,role:input.role,provider:provider.rawValue,source:ref.text,
                            box:r,axHeight:ref.height,axFont:ref.font,ocrHeight:r.height))
                    }
                    counts.append(["scenario":input.scenario,"provider":provider.rawValue,"axEligible":references.count,"ocrLines":batch.lines.count,"matched":matched])
                }
            }
            try save(obstacles.mapValues { $0.map(\.normalizedRect) },output.appendingPathComponent("obstacles.json"))
            }
            try save(pairs,output.appendingPathComponent("pairs.json"))
            try JSONSerialization.data(withJSONObject:["coverage":counts],options:[.prettyPrinted,.sortedKeys])
                .write(to:output.appendingPathComponent("coverage.json"),options:.atomic)
            var defaults:[String:Int]=[:]
            for provider in OCRProvider.allCases {
                let medians=inputs.filter{$0.role=="calibration"}.map { input in
                    median(pairs.filter{$0.scenario==input.scenario && $0.provider==provider.rawValue}.map{$0.axHeight/$0.ocrHeight})
                }
                guard medians.allSatisfy(\.isFinite),inputs.filter({$0.role=="calibration"}).allSatisfy({input in
                    pairs.filter{$0.scenario==input.scenario && $0.provider==provider.rawValue}.count>=5
                }) else { throw CocoaError(.coderValueNotFound) }
                defaults[provider.rawValue]=min(150,max(50,Int((median(medians)*100).rounded())))
            }
            let heightBasedCandidates=defaults
            if let flag=args.firstIndex(of:"--vision-percent"),flag+1<args.count,let percent=Int(args[flag+1]),(50...150).contains(percent) {
                defaults[OCRProvider.vision.rawValue]=percent
            }
            try JSONSerialization.data(withJSONObject:["defaults":defaults,"heightBasedCandidates":heightBasedCandidates,"coverage":counts],options:[.prettyPrinted,.sortedKeys])
                .write(to:output.appendingPathComponent("summary.json"),options:.atomic)
            if args.contains("--collect-only") { print(output.path); return 0 }
            var translations=Dictionary(pairs.compactMap { pair in pair.translation.map { (pair.source,$0) } },uniquingKeysWith: {first,_ in first})
            var failures:[String:String]=[:]
            let pending=Set(pairs.map(\.source)).subtracting(translations.keys)
            if !pending.isEmpty {
            let broker=TranslationBroker(direction:.japaneseToKorean,protectsNonSourceText:false)
            let session:TranslationSession
            if #available(macOS 26.4, *) {
                session=TranslationSession(installedSource:TranslationDirection.japaneseToKorean.sourceLocale,
                    target:TranslationDirection.japaneseToKorean.targetLocale,preferredStrategy:TranslationStrategyPolicy.preferred())
            } else {
                session=TranslationSession(installedSource:TranslationDirection.japaneseToKorean.sourceLocale,target:TranslationDirection.japaneseToKorean.targetLocale)
            }
            let worker=Task { @MainActor in await broker.run(session:session) }
            defer { session.cancel();worker.cancel() }
            let ready=ContinuousClock.now + .seconds(20)
            while !broker.isReadyForTranslation,ContinuousClock.now<ready { try await Task.sleep(for:.milliseconds(50)) }
            guard broker.isReadyForTranslation else { throw CocoaError(.coderValueNotFound) }
            for source in pending.sorted() {
                do { translations[source]=try await broker.translate(source) }
                catch { failures[source]=String(describing:error) }
            }
            }
            var summaries:[[String:Any]]=[]
            for input in inputs {
                guard let image=images[input.scenario] else { continue }
                for provider in OCRProvider.allCases {
                    let indices=pairs.indices.filter{pairs[$0].scenario==input.scenario && pairs[$0].provider==provider.rawValue}
                    var ids:[UUID:Int]=[:]
                    var items=indices.compactMap { index -> MirrorItem? in
                        guard let translated=translations[pairs[index].source] else { return nil }
                        let id=UUID();ids[id]=index
                        pairs[index].translation=translated;pairs[index].translationStatus="translated"
                        let r=pairs[index].box
                        return MirrorItem(id:id,translatedText:translated,presentation:.translated,
                            normalizedRect:CGRect(x:r.minX/Double(image.width),y:r.minY/Double(image.height),width:r.width/Double(image.width),height:r.height/Double(image.height)),background:.lightBackground,foreground:.darkText)
                    }
                    let matchedBoxes=indices.map { pairs[$0].box }
                    let originalItems: [MirrorItem] = obstacles[input.scenario+provider.rawValue] ?? []
                    items += originalItems.filter { item in
                        let r=item.normalizedRect
                        let pixels=CGRect(x:r.minX*Double(image.width),y:r.minY*Double(image.height),width:r.width*Double(image.width),height:r.height*Double(image.height))
                        return !matchedBoxes.contains(pixels)
                    }
                    for (label,percent) in [("before",100),("after",defaults[provider.rawValue]!)] {
                        let result=NativeMirrorViewTesting.fontCorrectionSample(image:image,items:items,provider:provider,percent:percent)
                        if let rendered=result.image {
                            try NSBitmapImageRep(cgImage:rendered).representation(using:.png,properties:[:])!.write(to:output.appendingPathComponent("\(input.scenario)-\(provider.rawValue)-\(label).png"))
                        }
                        for (id,metric) in result.metrics {
                            guard let index=ids[id] else {continue}
                            if label=="before" {pairs[index].beforeDisplayedText=metric.text;pairs[index].beforeFont=metric.fontSize;pairs[index].beforeFrame=metric.frame}
                            else {pairs[index].afterDisplayedText=metric.text;pairs[index].afterFont=metric.fontSize;pairs[index].afterFrame=metric.frame;pairs[index].lines=metric.lineCount}
                        }
                    }
                    let measured=indices.map{pairs[$0]}.filter{$0.beforeFont != nil && $0.afterFont != nil}
                    summaries.append(["scenario":input.scenario,"provider":provider.rawValue,"role":input.role,"count":measured.count,
                        "beforeTruncated":measured.filter{$0.beforeDisplayedText != $0.translation}.count,
                        "afterTruncated":measured.filter{$0.afterDisplayedText != $0.translation}.count,
                        "newlyTruncated":measured.filter{$0.beforeDisplayedText == $0.translation && $0.afterDisplayedText != $0.translation}.count,
                        "beforeMedianSignedPercent":median(measured.map{($0.beforeFont!/$0.axFont-1)*100}),
                        "afterMedianSignedPercent":median(measured.map{($0.afterFont!/$0.axFont-1)*100}),
                        "beforeMedianAbsolutePercent":median(measured.map{abs($0.beforeFont!/$0.axFont-1)*100}),
                        "afterMedianAbsolutePercent":median(measured.map{abs($0.afterFont!/$0.axFont-1)*100})])
                }
            }
            for index in pairs.indices where pairs[index].translation == nil {
                pairs[index].translationStatus=failures[pairs[index].source] ?? "unavailable"
            }
            try save(pairs,output.appendingPathComponent("pairs.json"))
            try JSONSerialization.data(withJSONObject:["defaults":defaults,"heightBasedCandidates":heightBasedCandidates,"coverage":counts,"rendering":summaries,"translationFailures":failures],options:[.prettyPrinted,.sortedKeys])
                .write(to:output.appendingPathComponent("summary.json"),options:.atomic)
            print(output.path)
            return failures.isEmpty ? 0 : 1
        } catch { fputs("Font calibration failed: \(error)\n",stderr);return 1 }
    }
}
#endif
