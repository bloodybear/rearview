import AppKit

/// Raw Yomi geometry remains in logical, top-left coordinates. AX plans use pixels.
final class AXYomiRecognition: @unchecked Sendable {
    struct Plan: Sendable {
        let reference: UInt64
        let dirty: [CGRect]?
        let scroll: OCRScrollPlan?
    }
    struct Output: @unchecked Sendable {
        let lines: [YomiOCRResult.Line]
        let strategy: String
        let fallback: String
        let regions: [CGRect]
        let reused: Int
        let calls: Int
        let reference: UInt64?
        fileprivate let key: String?
        fileprivate let pixels: Data?
        fileprivate let frame: UInt64
        fileprivate let ticket: UInt64
    }
    private let lock=NSLock()
    private var cached: Output?
    private var ticket: UInt64=0
    private let read: @Sendable (CGImage,Double) async throws -> [YomiOCRResult.Line]
    init(read: @escaping @Sendable (CGImage,Double) async throws -> [YomiOCRResult.Line]) {self.read=read}
    func clear() {lock.withLock {ticket &+= 1;cached=nil}}
    func commit(_ output: Output) {
        guard !Task.isCancelled else {return}
        lock.withLock {if output.ticket==ticket, output.key != nil, output.pixels != nil {cached=output}}
    }
    private static func pixels(_ image: CGImage) -> Data? {
        let w=image.width,h=image.height
        guard w>0,h>0,w<=Int.max/4/h else {return nil}
        var data=Data(count:w*h*4)
        let ok=data.withUnsafeMutableBytes { b -> Bool in
            guard let c=CGContext(data:b.baseAddress,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo.byteOrder32Big.rawValue|CGImageAlphaInfo.premultipliedLast.rawValue) else {return false}
            c.draw(image,in:CGRect(x:0,y:0,width:w,height:h));return true
        }
        return ok ? data:nil
    }
    static func samePixels(_ previous: Data, _ current: Data, width: Int, height: Int,
                           source: CGRect, destination: CGRect) -> Bool {
        let a=source.integral,b=destination.integral,bounds=CGRect(x:0,y:0,width:width,height:height)
        guard a.size==b.size,bounds.contains(a),bounds.contains(b),previous.count==width*height*4,current.count==previous.count else {return false}
        return previous.withUnsafeBytes { old in current.withUnsafeBytes { new in
            guard let p=old.baseAddress,let q=new.baseAddress else {return false}
            for row in 0..<Int(a.height) {
                let x=(Int(a.minY)+row)*width*4+Int(a.minX)*4
                let y=(Int(b.minY)+row)*width*4+Int(b.minX)*4
                if memcmp(p.advanced(by:x),q.advanced(by:y),Int(a.width)*4) != 0 {return false}
            }
            return true
        }}
    }
    static func rect(_ box: YomiOCRResult.Box, scale: Double) -> CGRect {
        CGRect(x:Double(box.Min.X)*scale,y:Double(box.Min.Y)*scale,
               width:Double(box.Max.X-box.Min.X)*scale,height:Double(box.Max.Y-box.Min.Y)*scale)
    }
    static func moved(_ line: YomiOCRResult.Line, x: Int=0,y: Int) -> YomiOCRResult.Line {
        func box(_ b: YomiOCRResult.Box)->YomiOCRResult.Box {
            .init(Min:.init(X:b.Min.X+x,Y:b.Min.Y+y),Max:.init(X:b.Max.X+x,Y:b.Max.Y+y))
        }
        return .init(Box:box(line.Box),Words:line.Words.map { .init(Text:$0.Text,Box:box($0.Box),Chars:$0.Chars.map(box),Confidence:$0.Confidence) })
    }
    func prepare(image: CGImage, scale: Double, key: String?, frame: UInt64, plan: Plan?) async throws -> Output {
        let (version,previous)=lock.withLock {ticket &+= 1;return (ticket,cached)}
        let scope=key.map {"\($0):\(image.width)x\(image.height):\(scale):\(YomiOCR.modelVersion)"}
        let pixels=scope == nil ? nil:Self.pixels(image)
        let old=previous.flatMap {$0.key==scope && scope != nil ? $0:nil}
        let bounds=CGRect(x:0,y:0,width:image.width,height:image.height)
        func result(_ lines:[YomiOCRResult.Line],_ strategy:String,_ fallback:String="",_ regions:[CGRect]=[],_ reused:Int=0,_ calls:Int=0)->Output {
            Output(lines:lines,strategy:strategy,fallback:fallback,regions:regions,reused:reused,calls:calls,reference:strategy == "full" ? nil:old?.frame,key:scope,pixels:pixels,frame:frame,ticket:version)
        }
        try Task.checkCancellation()
        if let old,let pixels,old.pixels==pixels {return result(old.lines,"identical","",[],old.lines.count)}
        var fallback="no_compatible_baseline"
        var calls=0
        if let old,let plan,plan.reference==old.frame, let initialDirty=plan.dirty, !initialDirty.isEmpty {
            var lines=old.lines,dirty=initialDirty
            var canReuse=scale.rounded()==scale && pixels != nil && old.pixels != nil
            if !canReuse {fallback="unsupported_pixel_grid"}
            func verify(_ source:CGRect,_ destination:CGRect) {
                guard let previous=old.pixels,let pixels else {return}
                if !Self.samePixels(previous,pixels,width:image.width,height:image.height,source:source,destination:destination) {dirty.append(destination.intersection(bounds))}
            }
            if let scroll=plan.scroll {
                let dy=Double(scroll.geometry.deltaY)/scale
                if abs(dy-dy.rounded())>0.000001 {canReuse=false;fallback="fractional_logical_motion"}
                else {
                    lines=lines.compactMap { line in
                        let box=Self.rect(line.Box,scale:scale), moved=box.offsetBy(dx:0,dy:CGFloat(scroll.geometry.deltaY))
                        guard box.intersects(scroll.geometry.body) else {verify(box,box);return line}
                        guard scroll.geometry.body.contains(box),scroll.geometry.body.contains(moved),bounds.contains(moved) else {
                            dirty.append(box.union(moved).intersection(bounds));return nil
                        }
                        verify(box,moved)
                        return Self.moved(line,y:Int(dy.rounded()))
                    }
                }
            }
            if plan.scroll == nil {
                for line in lines {let box=Self.rect(line.Box,scale:scale);verify(box,box)}
            }
            // Adapt raw inventory only for the existing planner/cost estimator; never language-filter it.
            let batch=OCRService.RecognitionBatch(lines:lines.map { line in
                RecognizedLine(sourceText:line.Words.map(\.Text).joined(separator:" "),
                    normalizedRect:OCRPartialSnapshot.normalized(Self.rect(line.Box,scale:scale),size:bounds.size),confidence:1,background:.init(red:1,green:1,blue:1,alpha:1),foreground:.init(red:0,green:0,blue:0,alpha:1))
            },debugItems:[],rawObservationCount:lines.count,missingCandidateCount:0,confidenceRejected:[])
            let inventory=OCRPartialSnapshot(batch:batch,key:scope ?? "",frameID:old.frame,size:bounds.size,scale:scale,translations:[:])
            if canReuse, let regions=OCRRegionCost.plan(dirty:dirty,snapshot:inventory,provider:.yomi,settings:.defaultProfile(for:.realtime),scale:scale) {
                do {
                    var fresh:[YomiOCRResult.Line]=[]
                    var crops:[CGRect]=[]
                    // Integer logical origins preserve every raw word/character coordinate at HiDPI.
                    for r in regions.regions {
                        let crop=CGRect(x:floor(r.minX/scale)*scale,y:floor(r.minY/scale)*scale,
                            width:ceil(r.maxX/scale)*scale-floor(r.minX/scale)*scale,
                            height:ceil(r.maxY/scale)*scale-floor(r.minY/scale)*scale).intersection(bounds)
                        guard let image=image.cropping(to:crop) else {throw OCRPartialError.boundary}
                        calls+=1
                        let found=try await read(image,scale)
                        try Task.checkCancellation()
                        if found.isEmpty && regions.replaced.contains(where:{crop.intersects(Self.rect(lines[$0].Box,scale:scale))}) {throw OCRPartialError.emptyRecognition}
                        let mapped=found.map {Self.moved($0,x:Int((crop.minX/scale).rounded()),y:Int((crop.minY/scale).rounded()))}
                        // Crop growth must not collide with retained raw lines.
                        guard lines.enumerated().allSatisfy({regions.replaced.contains($0.offset) || !crop.intersects(Self.rect($0.element.Box,scale:scale))}) else {throw OCRPartialError.boundary}
                        let mappedLines=mapped.map {RecognizedLine(sourceText:$0.Words.map(\.Text).joined(),normalizedRect:OCRPartialSnapshot.normalized(Self.rect($0.Box,scale:scale),size:bounds.size),confidence:1,background:.init(red:1,green:1,blue:1,alpha:1),foreground:.init(red:0,green:0,blue:0,alpha:1))}
                        guard OCRRegionBoundary.accepts(mappedLines,region:crop,size:bounds.size) else {throw OCRPartialError.boundary}
                        guard !crops.contains(where:{$0.intersects(crop)}) else {throw OCRPartialError.boundary}
                        crops.append(crop);fresh+=mapped
                    }
                    let kept=lines.enumerated().filter{!regions.replaced.contains($0.offset)}.map(\.element)
                    let merged=(kept+fresh).sorted {a,b in a.Box.Min.Y==b.Box.Min.Y ? a.Box.Min.X<b.Box.Min.X:a.Box.Min.Y<b.Box.Min.Y}
                    return result(merged,plan.scroll == nil ? "partial":"scroll","",crops,kept.count,calls)
                } catch is CancellationError {throw CancellationError()}
                catch {fallback="partial_validation_failed"}
            } else if canReuse {fallback="cost_or_region_limit"}
        } else if old != nil {fallback=plan == nil ? "no_ax_plan":"reference_mismatch"}
        calls+=1
        let lines=try await read(image,scale)
        try Task.checkCancellation()
        return result(lines,"full",fallback,[bounds],0,calls)
    }
}
