import XCTest
@testable import NotionAXCore

final class AXTextRecoveryTests: XCTestCase {
    private let frame: [String:Double] = ["x":0,"y":0,"width":300,"height":40]
    private func probe(_ id:Int, _ text:String, status:String = "complete_unverified") -> [String:Any] {
        ["sourceNode":id,"lineSourceText":text,"lineRangeStatus":status,"lineMethod":"markers-local-reverse",
         "coveredUTF16Length":status == "complete_unverified" ? text.utf16.count : 0,
         "lineRanges":status == "complete_unverified" ? [["rangeStart":0,"rangeLength":text.utf16.count,"text":text,"box":frame]] : []]
    }
    private func build(_ leaves:[[String:Any]], observed:String) -> [[String:Any]] {
        let fallback = AXTextRecoveryPolicy.leafFallback(leaves, observed:observed)
        var nodes: [[String:Any]] = [["id":0,"role":"AXButton","title":leaves.map{$0["lineSourceText"] as! String}.joined(),"frame":frame,"paragraphLineInvestigation":fallback]]
        for leaf in leaves { nodes.append(["id":leaf["sourceNode"]!,"parent":0,"role":"AXStaticText","value":leaf["lineSourceText"]!,"frame":frame]) }
        let selected = leaves.map { ["node":$0["sourceNode"]!,"text":$0["lineSourceText"]!,"textSource":"AXValue","box":frame] }
        return AXParagraphBuilder.build(nodes:nodes,selected:selected)
    }
    func testFilterChipToolbarRemainsIndependentNativeLeaves() throws {
        let leaves = [probe(1,"優先順位"),probe(2,"PM"),probe(3,"初期化")]
        let observed = "優先順位PM: 値を含むM…\u{FFFC}初期化"
        let result = AXTextRecoveryPolicy.leafFallback(leaves, observed:observed)
        XCTAssertEqual(result["lineRangeStatus"] as? String,"complete_unverified")
        let units = build(leaves,observed:observed)
        XCTAssertEqual(units.count,3)
        XCTAssertEqual(units.compactMap{$0["text"] as? String},["優先順位","PM","初期化"])
        XCTAssertEqual(units.compactMap{$0["node"] as? Int},[1,2,3])
        for unit in units {
            let paragraph = try JSONDecoder().decode(AXParagraph.self,from:JSONSerialization.data(withJSONObject:unit))
            XCTAssertNotNil(paragraph.translationSourceText)
            XCTAssertEqual(paragraph.lineRanges.first?.rangeStart,0)
        }
    }
    func testDirectLeafOwnsParagraphRegardlessOfCandidateOrder() {
        let leaves = [probe(1,"日本語"), probe(2,"Filter")]
        let fallback = AXTextRecoveryPolicy.leafFallback(leaves,observed:"日本語Filter")
        let nodes: [[String:Any]] = [
            ["id":0,"role":"AXButton","title":"日本語 Filter","frame":frame,"paragraphLineInvestigation":fallback],
            ["id":1,"parent":0,"role":"AXStaticText","frame":frame,"controlTextOwner":0,
             "paragraphLineInvestigation":probe(1,"日本語",status:"marker_string_mismatch")],
            ["id":2,"parent":0,"role":"AXStaticText","frame":frame]]
        let parent: [String:Any] = ["node":0,"text":"日本語 Filter","textSource":"AXTitle","box":frame]
        let child: [String:Any] = ["node":1,"text":"日本語","textSource":"AXValue","box":frame,"controlTextOwner":0]
        for selected in [[parent,child],[child,parent]] {
            let units = AXParagraphBuilder.build(nodes:nodes,selected:selected)
            XCTAssertEqual(Set(units.compactMap{$0["node"] as? Int}),Set([1,2]))
            XCTAssertEqual(units.count,2)
            let direct = units.first{$0["node"] as? Int == 1}!
            XCTAssertEqual(direct["lineRangeStatus"] as? String,"marker_string_mismatch")
            XCTAssertEqual(direct["box"] as? [String:Double],frame)
        }
    }
    func testFallbackAndDirectLeavesPreserveContentGeometryAndClipping() throws {
        let first: [String:Double] = ["x":10,"y":10,"width":60,"height":17]
        let second: [String:Double] = ["x":100,"y":10,"width":60,"height":17]
        let clip: [String:Double] = ["x":10,"y":10,"width":30,"height":17]
        var leaves = [probe(1,"同じ"),probe(2,"同じ")]
        for i in leaves.indices {
            var lines = leaves[i]["lineRanges"] as! [[String:Any]]
            lines[0]["box"] = i == 0 ? first : second
            leaves[i]["lineRanges"] = lines
        }
        let fallback = AXTextRecoveryPolicy.leafFallback(leaves,observed:"同じ同じ")
        let nodes: [[String:Any]] = [
            ["id":0,"role":"AXButton","title":"同じ同じ","frame":frame,"paragraphLineInvestigation":fallback],
            ["id":1,"parent":0,"role":"AXStaticText","frame":first,"controlTextOwner":0,"paragraphLineInvestigation":leaves[0]],
            ["id":2,"parent":0,"role":"AXStaticText","frame":second,"controlTextOwner":0,"paragraphLineInvestigation":leaves[1]]]
        let parent: [String:Any] = ["node":0,"text":"同じ同じ","textSource":"AXTitle","box":frame]
        let direct: [[String:Any]] = [
            ["node":1,"text":"同じ","textSource":"AXValue","box":clip,"originalBox":first,"controlTextOwner":0],
            ["node":2,"text":"同じ","textSource":"AXValue","box":second,"controlTextOwner":0]]
        for selected in [[parent], [parent]+direct, direct+[parent]] {
            let units = AXParagraphBuilder.build(nodes:nodes,selected:selected)
            XCTAssertEqual(units.count,2)
            XCTAssertEqual(Set(units.compactMap{$0["node"] as? Int}),Set([1,2]))
            XCTAssertEqual(units.compactMap{$0["text"] as? String},["同じ","同じ"])
        }
        let expected = AXParagraphBuilder.build(nodes:nodes,selected:direct)
        let combined = AXParagraphBuilder.build(nodes:nodes,selected:[parent]+direct)
        XCTAssertEqual(try JSONSerialization.data(withJSONObject:expected,options:.sortedKeys),
                       try JSONSerialization.data(withJSONObject:combined,options:.sortedKeys))
    }
    func testHoverObjectsDoNotEraseTitleOrShiftUTF16Ranges() {
        let text = "配達員報酬クエスト導入"
        let leaves = [probe(1,text),probe(2,"👩‍💻")]
        let result = AXTextRecoveryPolicy.leafFallback(leaves,observed:text+"\u{FFFC}👩‍💻")
        XCTAssertEqual((result["sourceComparison"] as? [String:Any])?["equalWithoutEmbeddedObjects"] as? Bool,true)
        let units = build(leaves,observed:text+"\u{FFFC}👩‍💻")
        XCTAssertEqual(units.first?["lineSourceText"] as? String,text)
        let lines = units.last?["lineRanges"] as? [[String:Any]]
        XCTAssertEqual(lines?.first?["rangeStart"] as? Int,0)
        XCTAssertEqual(lines?.first?["rangeLength"] as? Int,"👩‍💻".utf16.count)
    }
    func testMissingLeafIsStillIncompleteAndUnavailableForTranslation() throws {
        let leaves = [probe(1,"優先順位"),probe(2,"日本語",status:"marker_string_mismatch")]
        XCTAssertEqual(AXTextRecoveryPolicy.leafFallback(leaves,observed:"foreign")["lineRangeStatus"] as? String,"partial_leaf_fallback")
        let units = build(leaves,observed:"foreign")
        let failed = try JSONDecoder().decode(AXParagraph.self,from:JSONSerialization.data(withJSONObject:units[1]))
        XCTAssertNil(failed.translationSourceText)
        XCTAssertNotEqual(failed.lineRangeStatus,"complete_unverified")
        XCTAssertEqual(AXTextRecoveryPolicy.leafFallback([],observed:"")["lineRangeStatus"] as? String,"partial_leaf_fallback")
        XCTAssertEqual(AXTextRecoveryPolicy.leafFallback([probe(1,"")],observed:"")["lineRangeStatus"] as? String,"partial_leaf_fallback")
    }
    func testUncoveredControlTitleCannotBecomeSuccessfulCheckboxTranslation() throws {
        var leaf = probe(1,"☑")
        leaf["lineSourceNodes"] = [1]
        let nodes: [[String:Any]] = [
            ["id":0,"role":"AXButton","title":"☑ Milestones 日本語","frame":frame,
             "controlTextResolution":["titleCovered":false,"chromiumInternalPath":false],
             "paragraphLineInvestigation":leaf]]
        let units = AXParagraphBuilder.build(nodes:nodes,selected:[
            ["node":0,"text":"☑ Milestones 日本語","textSource":"AXTitle","box":frame]])
        XCTAssertEqual(units.first?["lineRangeStatus"] as? String,"control_title_not_covered")
        let paragraph = try JSONDecoder().decode(AXParagraph.self,from:JSONSerialization.data(withJSONObject:units[0]))
        XCTAssertNil(paragraph.translationSourceText)
    }
    func testMultilineTitleCannotBeReplacedByCheckboxOrFirstLine() {
        let title = "☑ Milestones\n配達員報酬クエスト導入"
        XCTAssertFalse(AXTextRecoveryPolicy.coversTitle(title,recovered:["☑"]))
        XCTAssertFalse(AXTextRecoveryPolicy.coversTitle(title,recovered:["☑ Milestones"]))
        XCTAssertTrue(AXTextRecoveryPolicy.coversTitle(title,recovered:["☑","Milestones","配達員報酬クエスト導入"]))
        XCTAssertFalse(AXTextRecoveryPolicy.coversTitle("日本語",recovered:["日本"]))
        XCTAssertFalse(AXTextRecoveryPolicy.coversTitle("",recovered:["☑"]))
    }
}
