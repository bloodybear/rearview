#if DEBUG
import AppKit
import XCTest
@testable import Rearview

private actor RawYomiReader {
    var replies: [[YomiOCRResult.Line]]
    var calls: [CGSize]=[]
    init(_ replies: [[YomiOCRResult.Line]]) {self.replies=replies}
    func read(_ image:CGImage,_ scale:Double) throws -> [YomiOCRResult.Line] {
        calls.append(CGSize(width:image.width,height:image.height))
        guard !replies.isEmpty else {throw CocoaError(.coderReadCorrupt)}
        return replies.removeFirst()
    }
}
final class AXYomiRecognitionTests: XCTestCase {
    private func image(_ gray:CGFloat=0.2,width:Int=400,height:Int=600,patch:CGRect?=nil)->CGImage {
        let c=CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:0)!
        c.setFillColor(gray:gray,alpha:1);c.fill(CGRect(x:0,y:0,width:width,height:height));if let patch {c.setFillColor(gray:0.9,alpha:1);c.fill(CGRect(x:patch.minX,y:CGFloat(height)-patch.maxY,width:patch.width,height:patch.height))};return c.makeImage()!
    }
    private func line(_ y:Int=100,text:String="日本語の文章を確認します",x:Int=20)->YomiOCRResult.Line {
        let b=YomiOCRResult.Box(Min:.init(X:x,Y:y),Max:.init(X:x+100,Y:y+20))
        return .init(Box:b,Words:[.init(Text:text,Box:b,Chars:[b],Confidence:0.9)])
    }
    private func worker(_ reader:RawYomiReader)->AXYomiRecognition {AXYomiRecognition { try await reader.read($0,$1) }}
    func testExactReuseIgnoresFrameNumberButNotPixelsScopeOrCommit() async throws {
        let l=line(),r=RawYomiReader([[l],[l],[l],[l]])
        let w=worker(r),img=image()
        let a=try await w.prepare(image:img,scale:1,key:"one",frame:1,plan:nil);w.commit(a)
        let b=try await w.prepare(image:img,scale:1,key:"one",frame:2,plan:nil)
        XCTAssertEqual(b.strategy,"identical");XCTAssertEqual(b.calls,0);w.commit(b)
        let c=try await w.prepare(image:image(0.22),scale:1,key:"one",frame:3,plan:.init(reference:2,dirty:[],scroll:nil))
        XCTAssertEqual(c.strategy,"full");w.commit(c)
        let d=try await w.prepare(image:image(0.22),scale:1,key:"other",frame:4,plan:nil)
        XCTAssertEqual(d.strategy,"full");w.clear();w.commit(d)
        let e=try await w.prepare(image:image(0.22),scale:1,key:"other",frame:5,plan:nil)
        XCTAssertEqual(e.strategy,"full")
        let count=await r.calls.count;XCTAssertEqual(count,4)
    }
    func testPartialRecognitionMapsAllRawGeometryAndRetainsOtherLines() async throws {
        let r=RawYomiReader([[line(),line(400)],[line(4,text:"変更された日本語の文章",x:8)]])
        let w=worker(r),a=try await w.prepare(image:image(),scale:1,key:"k",frame:1,plan:nil);w.commit(a)
        let b=try await w.prepare(image:image(patch:CGRect(x:20,y:100,width:100,height:20)),scale:1,key:"k",frame:2,plan:.init(reference:1,dirty:[CGRect(x:20,y:100,width:100,height:20)],scroll:nil))
        XCTAssertEqual(b.strategy,"partial");XCTAssertEqual(b.calls,1);XCTAssertEqual(b.reused,1)
        XCTAssertEqual(b.lines[0].Box.Min.Y,Int(b.regions[0].minY)+4);XCTAssertEqual(b.lines[0].Words[0].Chars[0].Min.Y,b.lines[0].Box.Min.Y)
        XCTAssertEqual(b.lines[1],line(400));XCTAssertLessThan(b.regions[0].width,400)
    }
    func testEmptyCropFallsBackAndReferenceMismatchDoesNotReuse() async throws {
        let r=RawYomiReader([[line()],[],[line(100,text:"新しい日本語の文章です")],[line()]])
        let w=worker(r),a=try await w.prepare(image:image(),scale:1,key:"k",frame:1,plan:nil);w.commit(a)
        let b=try await w.prepare(image:image(patch:CGRect(x:20,y:100,width:100,height:20)),scale:1,key:"k",frame:2,plan:.init(reference:1,dirty:[CGRect(x:20,y:100,width:100,height:20)],scroll:nil))
        XCTAssertEqual(b.strategy,"full");XCTAssertEqual(b.calls,2);XCTAssertEqual(b.fallback,"partial_validation_failed");w.commit(b)
        let c=try await w.prepare(image:image(0.4),scale:1,key:"k",frame:3,plan:.init(reference:1,dirty:[CGRect(x:0,y:0,width:5,height:5)],scroll:nil))
        XCTAssertEqual(c.fallback,"reference_mismatch")
    }
    func testValidatedScrollMovesWordsAndCharactersBothDirections() async throws {
        for scale in [1.0,2.0] {
            for dy in [-2,2] {
                let width=Int(400*scale),height=Int(600*scale)
                let r=RawYomiReader([[line(),line(400)],[]]),w=worker(r)
                let a=try await w.prepare(image:image(width:width,height:height),scale:scale,key:"k",frame:1,plan:nil);w.commit(a)
                let pixels=FrameComparisonImage(frameID:1,sourceSize:CGSize(width:width,height:height),width:width,height:height,pixels:Array(repeating:255,count:width*height))
                let strip=CGRect(x:0,y:dy<0 ? height-2:0,width:width,height:2)
                let plan=OCRScrollPlan(geometry:.init(deltaY:dy,body:CGRect(x:0,y:0,width:width,height:height),error:0,support:100),alignedReference:pixels,comparison:pixels,dirty:[strip])
                let b=try await w.prepare(image:image(width:width,height:height,patch:strip),scale:scale,key:"k",frame:2,plan:.init(reference:1,dirty:[strip],scroll:plan))
                XCTAssertEqual(b.strategy,"scroll");XCTAssertEqual(b.reused,2)
                XCTAssertEqual(b.lines[0].Words[0].Box.Min.Y,100+Int(Double(dy)/scale))
                XCTAssertEqual(b.lines[0].Words[0].Chars[0].Min.Y,100+Int(Double(dy)/scale))
            }
        }
    }

    func testCancelledOrUncommittedPreparationCannotReplaceCache() async throws {
        let r=RawYomiReader([[line()],[line(200)]])
        let w=worker(r),a=try await w.prepare(image:image(),scale:1,key:"k",frame:1,plan:nil);w.commit(a)
        _ = try await w.prepare(image:image(0.4),scale:1,key:"k",frame:2,plan:nil)
        w.commit(a) // stale ticket
        let b=try await w.prepare(image:image(),scale:1,key:"k",frame:3,plan:nil)
        XCTAssertEqual(b.strategy,"identical");XCTAssertEqual(b.lines,[line()])
    }
    func testHiDPIPartialPreservesLogicalCoordinates() async throws {
        let r=RawYomiReader([[line(),line(400)],[line(4,x:8)],[]]),w=worker(r)
        let a=try await w.prepare(image:image(width:800,height:1200),scale:2,key:"k",frame:1,plan:nil);w.commit(a)
        let dirty=CGRect(x:40,y:200,width:200,height:40)
        let changed=image(width:800,height:1200,patch:dirty)
        let b=try await w.prepare(image:changed,scale:2,key:"k",frame:2,plan:.init(reference:1,dirty:[dirty],scroll:nil))
        XCTAssertEqual(b.strategy,"partial")
        XCTAssertEqual(b.lines[0].Words[0].Chars[0].Min.Y,Int(b.regions[0].minY/2)+4)
        XCTAssertEqual(b.lines[1],line(400))
    }
    func testFailedReadLeavesPreviousCommittedRecognitionAvailable() async throws {
        let r=RawYomiReader([[line()]]),w=worker(r)
        let a=try await w.prepare(image:image(),scale:1,key:"k",frame:1,plan:nil);w.commit(a)
        do { _ = try await w.prepare(image:image(0.5),scale:1,key:"k",frame:2,plan:nil);XCTFail("Expected failed recognition") } catch {}
        let b=try await w.prepare(image:image(),scale:1,key:"k",frame:3,plan:nil)
        XCTAssertEqual(b.strategy,"identical");XCTAssertEqual(b.lines,[line()])
    }
    func testLateCommitCannotOverwriteNewerResult() async throws {
        let r=RawYomiReader([[line()],[line(200)],[line(300)]]),w=worker(r)
        let a=try await w.prepare(image:image(),scale:1,key:"k",frame:1,plan:nil);w.commit(a)
        let b=try await w.prepare(image:image(0.4),scale:1,key:"k",frame:2,plan:nil)
        let c=try await w.prepare(image:image(0.6),scale:1,key:"k",frame:3,plan:nil);w.commit(c);w.commit(b)
        let d=try await w.prepare(image:image(0.6),scale:1,key:"k",frame:4,plan:nil)
        XCTAssertEqual(d.strategy,"identical");XCTAssertEqual(d.lines,[line(300)])
    }
    func testFractionalLogicalScrollFallsBackRatherThanRoundingCoordinates() async throws {
        let r=RawYomiReader([[line()],[line()]]),w=worker(r)
        let a=try await w.prepare(image:image(),scale:2,key:"k",frame:1,plan:nil);w.commit(a)
        let pixels=FrameComparisonImage(frameID:1,sourceSize:CGSize(width:400,height:600),width:400,height:600,pixels:Array(repeating:255,count:240000))
        let plan=OCRScrollPlan(geometry:.init(deltaY:3,body:CGRect(x:0,y:0,width:400,height:600),error:0,support:100),alignedReference:pixels,comparison:pixels,dirty:[CGRect(x:0,y:0,width:400,height:3)])
        let b=try await w.prepare(image:image(0.3),scale:2,key:"k",frame:2,plan:.init(reference:1,dirty:plan.dirty,scroll:plan))
        XCTAssertEqual(b.strategy,"full");XCTAssertEqual(b.fallback,"fractional_logical_motion")
    }
    func testCancellationStopsRecognitionWithoutPublishing() async throws {
        let l=line(),img=image()
        let w=AXYomiRecognition { _,_ in try await Task.sleep(for:.seconds(30));return [l] }
        let task=Task {try await w.prepare(image:img,scale:1,key:"k",frame:1,plan:nil)}
        task.cancel()
        do {_ = try await task.value;XCTFail("Expected cancellation")} catch {XCTAssertTrue(error is CancellationError)}
    }

}
#endif
