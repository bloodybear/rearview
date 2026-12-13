import AppKit
import XCTest
@testable import NotionAXCore

final class AXControlTitleTests: XCTestCase {
    typealias Entry = [String: Any]

    // Exercise the actual selection path with deterministic marker responses.
    // IDs 1 and 2 are the control's endpoints, 3 and 4 its first and last text.
    private final class Resolver: ControlTextResolver {
        let owner = AXUIElementCreateApplication(100)
        var labels = [3:"📋", 4:" 案件一覧"]
        var descriptions = [1:"id=1 tab child_ids=3,4"]
        var endID = 4
        var wrongOwner: Int?
        var invalidFrame: CGRect?
        var whole = "📋 案件一覧"
        var calls: [String] = []

        private func marker(_ id: Int) -> AXTextMarker {
            var bytes = [UInt8](repeating: 0, count: 56)
            for (offset, value) in [(0,2),(4,id),(8,-2),(16,1)] {
                withUnsafeBytes(of: Int32(value).littleEndian) { bytes.replaceSubrange(offset..<offset+4, with:$0) }
            }
            bytes.replaceSubrange(20..<52, with:repeatElement(UInt8(65), count:32))
            return bytes.withUnsafeBufferPointer { AXTextMarkerCreate(nil,$0.baseAddress!,$0.count) }
        }

        override func param(_ e: AXUIElement, _ name: String, _ input: CFTypeRef) -> CFTypeRef? {
            queryCount += 1
            calls.append(name)
            switch name {
            case "AXTextMarkerRangeForUIElement": return AXTextMarkerRangeCreate(nil,marker(1),marker(2))
            case "AXStringForTextMarkerRange": return whole as CFString
            default: break
            }
            let bytes = AXTextMarkerGetBytePtr(input as! AXTextMarker)
            let id = Int(UnsafeRawPointer(bytes).loadUnaligned(fromByteOffset:4, as:Int32.self))
            switch name {
            case "AXPreviousTextMarkerForTextMarker": return marker(id == 1 ? 10 : endID)
            case "AXNextTextMarkerForTextMarker": return marker(id == 2 ? 11 : 3)
            case "AXTextMarkerNodeDebugDescription":
                return descriptions[id].map { $0 as CFString }
            case "AXUIElementForTextMarker":
                return labels[id] == nil ? nil : AXUIElementCreateApplication(pid_t(id))
            default: return nil
            }
        }

        override func many(_ element: AXUIElement, _ names: [String]) -> Entry {
            queryCount += 1
            guard let id = labels.keys.first(where: { CFEqual(element, AXUIElementCreateApplication(pid_t($0))) })
            else { return ["AXRole":"AXButton"] }
            var frame = CGRect(x:id * 20, y:4, width:20, height:18)
            if id == 4, let invalidFrame { frame = invalidFrame }
            return ["AXRole":"AXStaticText", "AXValue":labels[id]!, "AXFrame":AXValueCreate(.cgRect, &frame)!,
                    "AXParent":wrongOwner == id ? AXUIElementCreateApplication(200) : owner]
        }

        func run(title: String? = nil) -> (resolution:Entry, selected:[Entry]) {
            let frame: [String:Double] = ["x":0,"y":0,"width":200,"height":30]
            var rows: [Entry] = [["id":0,"role":"AXRadioButton","title":title ?? whole,"frame":frame]]
            var elements = [owner]
            var candidates: [Entry] = [["node":0,"text":title ?? whole,"box":frame,"textSource":"AXTitle"]]
            _ = apply(rows:&rows,elements:&elements,candidates:&candidates,
                      deadline:Date().addingTimeInterval(5),filterTiny:true)
            return (rows[0]["controlTextResolution"] as! Entry, candidates)
        }
    }

    func testIntactTitleStopsAtFirstOwnedText() {
        let resolver = Resolver()
        resolver.labels[3] = resolver.whole
        let (resolution, selected) = resolver.run()
        XCTAssertEqual(selected.count,1)
        XCTAssertEqual(resolution["titleCovered"] as? Bool,true)
        XCTAssertNil(resolution["titleRetry"])
        XCTAssertEqual(resolver.calls,["AXTextMarkerRangeForUIElement","AXPreviousTextMarkerForTextMarker",
                                      "AXNextTextMarkerForTextMarker","AXUIElementForTextMarker"])
    }

    func testSplitTitlePreservesBothNativeFramesAndWhitespace() {
        let resolver = Resolver()
        let (resolution, selected) = resolver.run()
        XCTAssertEqual(resolution["status"] as? String,"native_endpoints_resolved")
        XCTAssertEqual(resolution["chromiumInternalPath"] as? Bool,false)
        XCTAssertEqual(selected.compactMap { $0["text"] as? String },["📋"," 案件一覧"])
        XCTAssertEqual(selected.compactMap { ($0["box"] as? [String:Double])?["x"] },[60,80])
        XCTAssertEqual(selected.compactMap { $0["controlTextOwner"] as? Int },[0,0])
        XCTAssertFalse(resolver.calls.contains("AXStringForTextMarkerRange"))
    }

    func testEndpointCannotStandForARepeatedWordOrAnotherControl() {
        for invalid in [CGRect(x:10,y:4,width:1,height:18),CGRect(x:230,y:4,width:10,height:18),nil] {
            let resolver = Resolver()
            resolver.invalidFrame = invalid
            if invalid == nil { resolver.wrongOwner = 4 }
            let (resolution, selected) = resolver.run()
            XCTAssertEqual(resolution["titleCovered"] as? Bool,false)
            XCTAssertEqual(selected.first?["textSource"] as? String,"AXTitle")
        }
        let repeated = Resolver()
        repeated.labels[3] = "同じ"
        repeated.whole = "同じ同じ"
        repeated.endID = 3
        XCTAssertEqual(repeated.run().resolution["titleCovered"] as? Bool,false)
    }

    func testOnlyCompleteOrderedDescendantsCanRecoverMiddleLabel() {
        for complete in [true,false] {
            let resolver = Resolver()
            resolver.whole = "📋 本日の 案件一覧"
            resolver.labels[5] = "本日の"
            resolver.descriptions = [1:"id=1 tab labelledby_ids=99 child_ids=3,6,4,7",
                                     3:"id=3 staticText",6:"id=6 genericContainer child_ids=5",
                                     5:"id=5 staticText",4:"id=4 staticText"]
            if complete { resolver.descriptions[7] = "id=7 genericContainer" }
            let (resolution, selected) = resolver.run()
            XCTAssertEqual(resolution["chromiumInternalPath"] as? Bool,true)
            XCTAssertEqual(resolution["requiresTitleCoverage"] as? Bool,true)
            XCTAssertEqual(resolution["complete"] as? Bool,complete)
            XCTAssertEqual(resolution["titleCovered"] as? Bool,complete)
            XCTAssertEqual(selected.compactMap { $0["text"] as? String },
                           complete ? ["📋","本日の"," 案件一覧"] : [resolver.whole])
        }
    }

    func testRejectedInternalRetryCannotFallBackToAnIconOnlyParagraph() {
        let resolver = Resolver()
        resolver.whole = "📋 重要 案件一覧"
        resolver.descriptions[3] = "id=3 staticText"
        resolver.descriptions[4] = "id=4 staticText"
        let (resolution, selected) = resolver.run()
        XCTAssertEqual(resolution["complete"] as? Bool,true)
        XCTAssertEqual(resolution["titleCovered"] as? Bool,false)
        let nodes: [Entry] = [["id":0, "role":"AXRadioButton", "title":resolver.whole,
            "frame":selected[0]["box"]!, "controlTextResolution":resolution,
            "paragraphLineInvestigation":["lineRangeStatus":"complete_unverified", "lineSourceText":"📋"] as Entry]]
        let units = AXParagraphBuilder.build(nodes:nodes,selected:selected)
        XCTAssertEqual(units.first?["lineRangeStatus"] as? String,"control_title_not_covered")
        XCTAssertNil(units.first?["translationSourceText"])
    }

    func testInternalWalkCannotReorderWordsOrDropAnUnavailableLeaf() {
        for children in ["4,3","3,4,5"] {
            let resolver = Resolver()
            resolver.endID = 3
            resolver.descriptions = [1:"id=1 tab child_ids=\(children)", 3:"id=3 staticText",
                                     4:"id=4 staticText", 5:"id=5 staticText"]
            let (resolution, selected) = resolver.run()
            XCTAssertEqual(resolution["complete"] as? Bool,children == "4,3")
            XCTAssertEqual(resolution["titleCovered"] as? Bool,false)
            XCTAssertEqual(selected.first?["textSource"] as? String,"AXTitle")
        }
    }

    func testActionTitleIsNotRenderedFromAnIconOrGuessedFrame() {
        let resolver = Resolver()
        resolver.endID = 3
        resolver.whole = "📋"
        let (resolution, selected) = resolver.run(title:"📋 Open menu")
        XCTAssertEqual(resolution["titleCovered"] as? Bool,false)
        XCTAssertEqual(resolution["chromiumInternalPath"] as? Bool,false)
        XCTAssertEqual(selected.first?["textSource"] as? String,"AXTitle")
    }
}
