#if DEBUG
import XCTest
import AppKit
@testable import Rearview
@testable import NotionAXCore

@MainActor final class AXBodyRetentionTests: XCTestCase {
    private var scope: AXBodyScope { .init(generation:1,processID:42,windowID:7,window:CGRect(x:0,y:0,width:300,height:200),
        selection:CGRect(x:0,y:0,width:300,height:200),pixels:CGSize(width:300,height:200),direction:"ja-ko",protection:false) }
    private let box: [String:Double] = ["x":10,"y":20,"width":200,"height":20]
    private func value(frameID:UInt64=1,body:Bool=true,panels:[CGRect]=[],url:String="https://example.test/page",limited:Bool=false,lineBox:[String:Double]?=nil) throws -> SessionCoordinator.AXTranslatedFrame {
        let root:[String:Any] = ["id":0,"role":"AXWebArea","value":"","title":"Document"]
        let node:[String:Any] = ["id":1,"parent":0,"role":"AXStaticText","value":"日本語","title":"","frame":box]
        let paragraph:[String:Any] = ["node":1,"text":"日本語","lineSourceText":"日本語","lineRangeStatus":"complete_unverified",
            "box":box,"members":[1],"lineRanges":[["text":"日本語","rangeStart":0,"rangeLength":3,"box":lineBox ?? box]],"isCodeBlock":false,"protectNonSourceText":false]
        func rect(_ r:CGRect)->[String:Double] { ["x":r.minX,"y":r.minY,"width":r.width,"height":r.height] }
        let surface:[String:Any] = ["node":0,"url":url,"frame":rect(scope.window),"bodyNodes":body ? [1]:[],"dialogBoxes":panels.map(rect)]
        let snapshot=try AXExtractionSnapshot(nodes:body ? [root,node]:[root],selected:[],paragraphs:body ? [paragraph]:[],
            metadata:["status":"complete","truncated":limited,"documentSurfaces":[surface],"selectionRegion":rect(scope.selection)])
        let ctx=CGContext(data:nil,width:300,height:200,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(NSColor.white.cgColor);ctx.fill(scope.window)
        let entry=AXParagraphTranslation(node:1,source:"日本語",sourceLanguage:"ja",targetLanguage:"ko",protectNonSourceText:false,
            parts:nil,mathPolicy:nil,sourceLanguageEligible:true,status:"translated",translation:"한국어")
        return .init(frame:.init(snapshot:snapshot,image:ctx.makeImage()!,frameID:frameID,receivedAt:0),entries:body ? [entry]:[])
    }
    private func pixels(_ fills: [(CGRect, CGFloat)], base: CGFloat = 1) -> CGImage {
        let ctx = ChangeSamples.context(300,200)!
        for (box, gray) in [(scope.window,base)] + fills {
            ctx.setFillColor(gray:gray,alpha:1)
            ctx.fill(box)
        }
        return ctx.makeImage()!
    }
    private func popup(_ boxes: [CGRect], paint: [CGRect]) throws -> SessionCoordinator.AXFrameSnapshot {
        let snapshot = try value(body:false,panels:boxes).frame.snapshot
        return .init(snapshot:snapshot,image:pixels(paint.map { (AXBodyRetention.pixel($0,scope:scope), 0) }),
                     frameID:2,receivedAt:0)
    }
    func testCascadingPanelsNeedEvidenceAndRestoreOnBacktracking() throws {
        let r = AXBodyRetention(), old = try value()
        r.store(value:old,artwork:AXLineRendering.build(old),scope:scope)
        let a = CGRect(x:10,y:10,width:60,height:100)
        let b = CGRect(x:65,y:15,width:70,height:80)
        let c = CGRect(x:130,y:18,width:70,height:60)
        func resolve(_ current: CGRect, _ paint: [CGRect]) throws -> AXBodyReuse {
            let frame = try popup([current],paint:paint)
            return try XCTUnwrap(r.resolve(frame:frame,scope:scope).0)
        }
        _ = try resolve(a,[a])
        XCTAssertEqual(try resolve(b,[a,b]).panels.count,2)
        let third = try resolve(c,[a,b,c])
        XCTAssertEqual(third.panels.count,3)
        XCTAssertFalse(third.regions.contains { $0.contains(CGPoint(x:40,y:170)) })
        let back = try resolve(b,[a,b])
        XCTAssertEqual(back.panels.count,2)
        XCTAssertTrue(back.regions.contains { $0.contains(CGPoint(x:150,y:170)) })
        let moved = try resolve(c,[c])
        XCTAssertEqual(moved.panels.count,1)
        XCTAssertTrue(moved.regions.contains { $0.contains(CGPoint(x:40,y:170)) })
    }
    func testPersistentUnreportedObstructionUsesBodyCaptureAndClearsInteraction() throws {
        let r = AXBodyRetention(), old = try value()
        let art = AXLineRendering.build(old, trackPreview:true)
        XCTAssertFalse(art.previewLines.isEmpty)
        r.store(value:old,artwork:art,scope:scope,samples:ChangeSamples(old.frame.image,scale:1,sensitivity:.normal))
        let panel = CGRect(x:240,y:10,width:50,height:100)
        let obstruction = CGRect(x:20,y:10,width:80,height:60)
        let frame = try popup([panel],paint:[obstruction,panel])
        let sample = try XCTUnwrap(ChangeSamples(frame.image,scale:1,sensitivity:.normal))
        for _ in 0..<2 {
            let (reuse, diagnostic) = r.resolve(frame:frame,scope:scope,samples:sample)
            XCTAssertEqual(diagnostic.validation,"body_changed")
            XCTAssertTrue(try XCTUnwrap(reuse).regions.isEmpty)
            let result = AXLineRendering.build(.init(frame:frame,entries:[])).adding(reuse,size:scope.pixels)
            XCTAssertTrue(result.items.isEmpty && result.fragments.isEmpty && result.previewLines.isEmpty)
            XCTAssertTrue(result.fullTextHover.isEmpty && result.clipRects.isEmpty && result.selectionClipRects.isEmpty)
        }
        let restored = try popup([panel],paint:[panel])
        XCTAssertEqual(r.resolve(frame:restored,scope:scope).1.validation,"matched")
    }
    func testThumbnailValidationRespectsInversionAndIgnoresIsolatedNoise() throws {
        let left = CGRect(x:20,y:160,width:50,height:20)
        let right = left.offsetBy(dx:90,dy:0)
        let area = CGRect(x:10,y:160,width:200,height:20)
        let initial = pixels([(left,0)])
        func permits(_ image: CGImage) throws -> Bool {
            let comparison = try XCTUnwrap(AXBodyVisibility(
                original:ChangeSamples(initial,scale:1,sensitivity:.normal),
                current:ChangeSamples(image,scale:1,sensitivity:.normal), size:scope.pixels))
            return comparison.permits(area)
        }
        XCTAssertTrue(try permits(pixels([(left,1)],base:0)))
        XCTAssertTrue(try permits(pixels([(left,0)],base:0.6)))
        XCTAssertTrue(try permits(pixels([(left,0),(CGRect(x:110,y:168,width:1,height:1),0)])))
        XCTAssertFalse(try permits(pixels([(right,0)])))
        XCTAssertFalse(try permits(pixels([])))
    }
    func testQuietObservationDoesNotAdvanceAdmissionReference() throws {
        let detector = ChangeDetector()
        let original = pixels([])
        let quiet = pixels([],base:0.97)
        _ = detector.analyze(original)
        let reference = try XCTUnwrap(detector.samples)
        XCTAssertEqual(detector.analyze(quiet).changedRatio,0)
        XCTAssertEqual(detector.samples?.values,reference.values)
        let observed = try XCTUnwrap(detector.observedSamples)
        XCTAssertNotEqual(observed.values,reference.values)
        XCTAssertEqual(observed.values,ChangeSamples(quiet,scale:1,sensitivity:.normal)?.values)
        _ = detector.analyze(original)
        XCTAssertEqual(detector.observedSamples?.values,reference.values)
        detector.reset()
        XCTAssertNil(detector.observedSamples)
    }
    func testWidespreadMotionDropsAccidentalMatchButLocalEditsDoNot() throws {
        let old = try value()
        let rows: [[String:Double]] = (0..<10).map {
            ["x":10, "y":Double(20*$0), "width":200, "height":16]
        }
        var units = try JSONSerialization.jsonObject(with:old.frame.snapshot.paragraphs) as! [String:Any]
        var paragraphs = units["units"] as! [[String:Any]]
        paragraphs[0]["visibleBoxes"] = rows
        units["units"] = paragraphs
        let snapshot = try AXExtractionSnapshot(nodes:old.frame.snapshot.nodes,selected:old.frame.snapshot.selected,
            paragraphs:JSONSerialization.data(withJSONObject:units),metadata:old.frame.snapshot.metadata)
        let seeded = SessionCoordinator.AXTranslatedFrame(
            frame:.init(snapshot:snapshot,image:old.frame.image,frameID:1,receivedAt:0),entries:old.entries)
        let retention = AXBodyRetention()
        retention.store(value:seeded,artwork:AXLineRendering.build(seeded),scope:scope)
        let outside = CGRect(x:315,y:0,width:150,height:150)
        let local = try popup([outside],paint:[CGRect(x:0,y:0,width:240,height:15)])
        XCTAssertEqual(retention.resolve(frame:local,scope:scope).0?.regions.count,9)
        let moved = try popup([outside],paint:[CGRect(x:0,y:0,width:240,height:176)])
        let result = retention.resolve(frame:moved,scope:scope)
        XCTAssertEqual(result.1.validation,"body_changed")
        XCTAssertTrue(try XCTUnwrap(result.0).regions.isEmpty)
    }
    func testAlignmentHeaderMaskClipsPaintButDoesNotBlockStorage() throws {
        let old = try value()
        var units = try JSONSerialization.jsonObject(with:old.frame.snapshot.paragraphs) as! [String:Any]
        var paragraphs = units["units"] as! [[String:Any]]
        paragraphs[0]["occlusionBoxes"] = [["x":0,"y":0,"width":300,"height":24]]
        units["units"] = paragraphs
        let aligned = try AXExtractionSnapshot(nodes:old.frame.snapshot.nodes,selected:old.frame.snapshot.selected,
            paragraphs:JSONSerialization.data(withJSONObject:units),metadata:old.frame.snapshot.metadata)
        let retention = AXBodyRetention()
        let corrected = SessionCoordinator.AXTranslatedFrame(
            frame:.init(snapshot:old.frame.snapshot,renderingSnapshot:aligned,image:old.frame.image,frameID:1,receivedAt:0),
            entries:old.entries)
        retention.store(value:corrected,artwork:AXLineRendering.build(corrected),scope:scope)
        let modal = try popup([CGRect(x:225,y:0,width:60,height:120)],paint:[])
        let resolved = try XCTUnwrap(retention.resolve(frame:modal,scope:scope).0)
        XCTAssertEqual(resolved.regions,[CGRect(x:10,y:160,width:200,height:16)])
        retention.reset()
        let occluded = SessionCoordinator.AXTranslatedFrame(
            frame:.init(snapshot:aligned,image:old.frame.image,frameID:1,receivedAt:0),entries:old.entries)
        retention.store(value:occluded,artwork:AXLineRendering.build(occluded),scope:scope)
        XCTAssertNil(retention.body)
    }
    func testOversizedMarkerCannotProducePaintOrSelection() throws {
        let old = try value()
        let owner = CGRect(x:10,y:20,width:200,height:20)
        XCTAssertTrue(TextRangeSafety.oversizedLine(scope.window,owner:owner))
        XCTAssertFalse(TextRangeSafety.oversizedLine(CGRect(x:10,y:10,width:1500,height:29),owner:owner))
        XCTAssertFalse(TextRangeSafety.oversizedLine(scope.window,owner:scope.window))
        XCTAssertFalse(TextRangeSafety.acceptsReplacement(scope.window,owner:owner))
        XCTAssertFalse(TextRangeSafety.acceptsReplacement(owner.offsetBy(dx:0,dy:30),owner:owner))
        XCTAssertTrue(TextRangeSafety.acceptsReplacement(owner.insetBy(dx:10,dy:2),owner:owner))
        let snapshot = try value(lineBox:["x":0,"y":0,"width":300,"height":200])
        let result = AXLineRendering.build(snapshot,trackPreview:true)
        XCTAssertEqual(result.diagnostics.map(\.status),["implausible_line_bounds"])
        XCTAssertTrue(result.clipRects.isEmpty && result.previewLines.isEmpty && result.fragments.isEmpty)
        XCTAssertFalse(AXLineRendering.build(old).clipRects.isEmpty)
    }
    func testRetainsOnlyValuesAndReclipsOriginalForEveryPopup() throws {
        let retention=AXBodyRetention(), original=try value()
        let artwork=AXLineRendering.build(original)
        retention.store(value:original,artwork:artwork,scope:scope)
        let panel=CGRect(x:30,y:0,width:30,height:200)
        let modal=try value(frameID:2,body:false,panels:[panel])
        let (reuse,diagnostic)=retention.resolve(frame:modal.frame,scope:scope)
        let resolved=try XCTUnwrap(reuse)
        XCTAssertEqual(diagnostic.status,"reused");XCTAssertEqual(diagnostic.sourceFrameID,1)
        let composite=AXLineRendering.build(modal).adding(resolved,size:scope.pixels)
        for image in [try XCTUnwrap(composite.background),try XCTUnwrap(composite.text)] {
            let bytes=[UInt8](image.dataProvider!.data! as Data)
            for y in 0..<200 {for x in 30..<60 {XCTAssertEqual(bytes[y*image.bytesPerRow+x*4+3],0)}}
        }
        XCTAssertFalse(composite.fragments.isEmpty)
        XCTAssertTrue(composite.fragments.allSatisfy { !$0.rect.intersects(panel) })
        XCTAssertEqual(retention.body?.frame.frameID,1)
        var reused=modal;reused.retainedBody=resolved
        retention.store(value:reused,artwork:composite,scope:scope)
        XCTAssertEqual(retention.body?.frame.frameID,1)
        let moved=try value(body:false,panels:[CGRect(x:200,y:0,width:30,height:200)])
        let next=try XCTUnwrap(retention.resolve(frame:moved.frame,scope:scope).0)
        XCTAssertTrue(next.regions.contains { $0.contains(CGPoint(x:40,y:170)) },"Old popup holes must not accumulate")
        let closed=try value(frameID:3)
        XCTAssertNil(retention.resolve(frame:closed.frame,scope:scope).0)
        retention.store(value:closed,artwork:AXLineRendering.build(closed),scope:scope)
        XCTAssertEqual(retention.body?.frame.frameID,3)
    }
    func testFullyCoveredBodyIsTransparentAndNotSelectable() throws {
        let original=try value(),r=AXBodyRetention()
        r.store(value:original,artwork:AXLineRendering.build(original),scope:scope)
        let modal=try value(body:false,panels:[CGRect(x:0,y:0,width:250,height:150)])
        let reuse=try XCTUnwrap(r.resolve(frame:modal.frame,scope:scope).0)
        let art=AXLineRendering.build(modal).adding(reuse,size:scope.pixels)
        XCTAssertTrue(art.fragments.isEmpty);XCTAssertTrue(art.items.isEmpty)
        for image in [try XCTUnwrap(art.background),try XCTUnwrap(art.text)] {
            let bytes=[UInt8](image.dataProvider!.data! as Data)
            XCTAssertTrue(stride(from:3,to:bytes.count,by:4).allSatisfy { bytes[$0]==0 })
        }
    }
    func testRetainedSelectionAndSearchInBothViews() throws {
        let original=try value(),r=AXBodyRetention()
        r.store(value:original,artwork:AXLineRendering.build(original),scope:scope)
        let modal=try value(frameID:2,body:false,panels:[CGRect(x:200,y:0,width:30,height:200)])
        let reuse=try XCTUnwrap(r.resolve(frame:modal.frame,scope:scope).0)
        let art=AXLineRendering.build(modal).adding(reuse,size:scope.pixels)
        for captured in [true,false] {
            let view=NativeTranslationMirrorView(frame:CGRect(origin:.zero,size:scope.pixels))
            view.showsCapturedImage=captured;view.setRenderingActive(true)
            var frame=MirrorFrame(image:modal.frame.image,translatedItems:art.items,frameID:2)
            frame.axArtwork=art;view.frameSnapshot=frame
            view.setSelectionModeActive(true);view.selectAll(nil)
            XCTAssertEqual(view.clipboardText(),"한국어")
            var count=0;view.onSearchCountChange={ value,_ in count=value }
            view.setSearch(query:"한국어",caseSensitive:true,regex:false)
            XCTAssertEqual(count,1)
        }
    }
    func testFullyHiddenRetainedCharacterIsNotSearchable() throws {
        let original=try value(),r=AXBodyRetention(),art=AXLineRendering.build(try value())
        let glyph=try XCTUnwrap(art.fragments.first(where:{$0.text == "국"}))
        r.store(value:original,artwork:art,scope:scope)
        let panel=CGRect(x:glyph.rect.minX-0.1,y:scope.pixels.height-glyph.rect.maxY-0.1,width:glyph.rect.width+0.2,height:glyph.rect.height+0.2)
        let modal=try value(frameID:2,body:false,panels:[panel])
        let reuse=try XCTUnwrap(r.resolve(frame:modal.frame,scope:scope).0)
        let combined=AXLineRendering.build(modal).adding(reuse,size:scope.pixels)
        let view=NativeTranslationMirrorView(frame:CGRect(origin:.zero,size:scope.pixels))
        view.setRenderingActive(true)
        var frame=MirrorFrame(image:modal.frame.image,translatedItems:combined.items,frameID:2)
        frame.axArtwork=combined;view.frameSnapshot=frame
        var count=0;view.onSearchCountChange={ value,_ in count=value }
        view.setSearch(query:"국",caseSensitive:true,regex:false)
        XCTAssertEqual(count,0)
    }
    func testImageOCRLayersAreReusedWithPanelClipsAndSavedCompatibly() throws {
        let original=try value(),r=AXBodyRetention()
        var metadata=try JSONSerialization.jsonObject(with:original.frame.snapshot.metadata) as! [String:Any]
        metadata["imageRegions"]=[["node":1,"status":"selected","box":box,"displayBoxes":[box]]]
        let snapshot=try AXExtractionSnapshot(nodes:original.frame.snapshot.nodes,selected:original.frame.snapshot.selected,
            paragraphs:original.frame.snapshot.paragraphs,metadata:JSONSerialization.data(withJSONObject:metadata))
        let layer=AXImageOCRLayer(image:original.frame.image,pixelBox:CGRect(x:10,y:160,width:200,height:20),items:[],debugItems:[])
        let seeded=SessionCoordinator.AXTranslatedFrame(frame:.init(snapshot:snapshot,image:original.frame.image,frameID:1,receivedAt:0),entries:original.entries,imageOCR:.init(layers:[layer]))
        r.store(value:seeded,artwork:AXLineRendering.build(seeded),scope:scope)
        let modal=try value(body:false,panels:[CGRect(x:50,y:0,width:30,height:200)])
        let reuse=try XCTUnwrap(r.resolve(frame:modal.frame,scope:scope).0)
        let reused=try XCTUnwrap(reuse.imageLayers.first)
        XCTAssertEqual(reused.pixelBox,layer.pixelBox)
        XCTAssertTrue((reused.displayPixelBoxes ?? []).allSatisfy { !$0.intersects(CGRect(x:50,y:0,width:30,height:200)) })
        let encoded=try JSONEncoder().encode(AXImageOCRSavedLayer(reused))
        let saved=try JSONDecoder().decode(AXImageOCRSavedLayer.self,from:encoded)
        XCTAssertEqual(saved.restore(source:original.frame.image)?.displayPixelBoxes,reused.displayPixelBoxes)
        var legacy=try JSONSerialization.jsonObject(with:encoded) as! [String:Any]
        legacy.removeValue(forKey:"displayPixelBoxes");legacy.removeValue(forKey:"imageFile")
        let old=try JSONDecoder().decode(AXImageOCRSavedLayer.self,from:JSONSerialization.data(withJSONObject:legacy))
        XCTAssertNil(old.displayPixelBoxes)
        let moved = try popup([CGRect(x:240,y:0,width:20,height:80)],paint:[scope.window])
        XCTAssertTrue(try XCTUnwrap(r.resolve(frame:moved,scope:scope).0).imageLayers.isEmpty)
    }
    func testNestedPopupKeepsPrunedParentButSharedEdgeResizeDoesNot() throws {
        let r=AXBodyRetention(),original=try value()
        r.store(value:original,artwork:AXLineRendering.build(original),scope:scope)
        let parent=CGRect(x:10,y:10,width:180,height:140),child=CGRect(x:40,y:50,width:80,height:30)
        _=r.resolve(frame:try value(body:false,panels:[parent]).frame,scope:scope)
        let nested=r.resolve(frame:try value(body:false,panels:[child]).frame,scope:scope)
        XCTAssertEqual(nested.0?.panels.count,2)
        XCTAssertEqual(nested.1.inheritedPanels?.count,1)
        let repeated=r.resolve(frame:try value(body:false,panels:[child]).frame,scope:scope)
        XCTAssertEqual(repeated.0?.panels.count,2)
        let resized=CGRect(x:10,y:10,width:180,height:90)
        let replaced=r.resolve(frame:try value(body:false,panels:[resized]).frame,scope:scope)
        XCTAssertEqual(replaced.0?.panels.count,1)
        XCTAssertEqual(replaced.1.inheritedPanels?.count,0)
        let restored=r.resolve(frame:try value(body:false,panels:[parent]).frame,scope:scope)
        XCTAssertEqual(restored.0?.panels.count,1)
        XCTAssertEqual(restored.1.inheritedPanels?.count,0)
    }
    func testRejectsMissingCacheUnknownPopupLimitsAndDifferentDocument() throws {
        let r=AXBodyRetention(), modal=try value(body:false,panels:[CGRect(x:30,y:0,width:30,height:200)])
        XCTAssertEqual(r.resolve(frame:modal.frame,scope:scope).1.status,"no_previous_body")
        let original=try value();r.store(value:original,artwork:AXLineRendering.build(original),scope:scope)
        XCTAssertEqual(r.resolve(frame:try value(body:false).frame,scope:scope).1.status,"no_verified_dialog")
        XCTAssertNil(r.resolve(frame:try value(body:false,limited:true).frame,scope:scope).0)
        XCTAssertEqual(r.resolve(frame:try value(body:false,url:"other").frame,scope:scope).1.status,"document_changed_or_unavailable")
        XCTAssertNil(r.body)
    }
    func testScopeChangeAndResetDiscardRetainedBody() throws {
        let original=try value(),r=AXBodyRetention()
        r.store(value:original,artwork:AXLineRendering.build(original),scope:scope)
        let changed=AXBodyScope(generation:2,processID:42,windowID:7,window:scope.window,selection:scope.selection,pixels:scope.pixels,direction:"ja-ko",protection:false)
        XCTAssertNil(r.resolve(frame:try value(body:false).frame,scope:changed).0)
        XCTAssertNil(r.body)
        r.store(value:original,artwork:AXLineRendering.build(original),scope:scope);r.reset();XCTAssertNil(r.body)
    }
}
#endif
