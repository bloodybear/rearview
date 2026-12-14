import XCTest
import NotionAXCore
@testable import Rearview
final class AXYomiMatchingTests: XCTestCase {
    func testIndependentIdentitiesAndConsensusAreRequired() {
        typealias M=AXYomiMatching.Match
        let good=(0..<3).map { M(detection:$0,node:$0,line:0,dy:190+Double($0)) }
        XCTAssertEqual(AXYomiMatching.displacement(good),191)
        XCTAssertNil(AXYomiMatching.displacement(Array(good.prefix(2))))
        XCTAssertNil(AXYomiMatching.displacement((0..<3).map { M(detection:$0,node:1,line:0,dy:190) }))
        let conflicting=good+(3..<6).map { M(detection:$0,node:$0,line:0,dy:-190) }
        XCTAssertNil(AXYomiMatching.displacement(conflicting))
    }
    func testTraceEvidenceUsesTheActualChosenClusterRatherThanDistanceFromMedian() {
        let matches=[0.0,0,0,4,8].enumerated().map { AXYomiMatching.Match(detection:$0.offset,node:$0.offset,line:0,dy:$0.element) }
        let solution=AXYomiMatching.solution(matches)
        XCTAssertEqual(solution?.dy,0)
        XCTAssertEqual(solution?.matches.count,5)
        XCTAssertTrue(solution?.matches.contains(matches[4]) == true)
    }
    func testMatchingDoesNotDependOnNearbyCoordinatesAndRejectsRepeatedSource() {
        typealias B=YomiOCRResult.Box;typealias P=YomiOCRResult.Point
        let box=B(Min:P(X:10,Y:20),Max:P(X:200,Y:36))
        let word=YomiOCRResult.Word(Text:"これは検証用の日本語です",Box:box,Chars:[],Confidence:1)
        let line=YomiOCRResult.Line(Box:box,Words:[word])
        let source=AXYomiMatching.Source(node:1,line:0,text:word.Text,y:800,height:16)
        let values=AXYomiMatching.matches(sources:[source],lines:[(0,line)],originY:100)
        XCTAssertEqual(values.first?.dy,-680)
        XCTAssertTrue(AXYomiMatching.matches(sources:[source,source],lines:[(0,line)],originY:100).isEmpty)
    }

    func testCentersUseAllWordInkAndIgnorePaddedDetectorBox() throws {
        typealias Box = YomiOCRResult.Box
        let words = [
            YomiOCRResult.Word(Text: "はじめの", Box: Box(Min: .init(X: 10, Y: 25), Max: .init(X: 80, Y: 36)), Chars: [], Confidence: 1),
            YomiOCRResult.Word(Text: "テキスト", Box: Box(Min: .init(X: 80, Y: 23), Max: .init(X: 140, Y: 37)), Chars: [], Confidence: 1)
        ]
        let line = YomiOCRResult.Line(Box: Box(Min: .init(X: 0, Y: 12), Max: .init(X: 150, Y: 44)), Words: words)
        let source = AXYomiMatching.Source(node: 9, line: 0, text: "はじめのテキスト", y: 120.25, height: 20)
        for delta in [-250, -3, -1, 0, 1, 3, 240] {
            let moved = AXYomiRecognition.moved(line, y: delta)
            let match = try XCTUnwrap(AXYomiMatching.matches(sources: [source], lines: [(1, moved)], originY: 100.25).first)
            XCTAssertEqual(match.dy, Double(delta))
        }
    }

    func testStationaryCandidateRequiresActualLocalAXReuse() {
        let selection = CGRect(x: 100, y: 60, width: 800, height: 600)
        let patch = CGRect(x: 120, y: 70, width: 40, height: 40)
        func candidate(_ strategy: String?, _ changes: [CGRect], scroll: AXScrollReuse? = nil) -> Bool {
            AXYomiAlignment.isLocalReuse(strategy: strategy, scroll: scroll, changes: changes, selection: selection)
        }
        XCTAssertTrue(candidate("partial", [patch]))
        XCTAssertFalse(candidate("scroll", [patch]))
        XCTAssertFalse(candidate("partial", [patch], scroll: .init(deltaY: 1, body: selection)))
        XCTAssertFalse(candidate("full", [patch]))
        XCTAssertFalse(candidate(nil, [patch]))
        XCTAssertFalse(candidate("partial", []))
        XCTAssertFalse(candidate("partial", [selection]))
    }
}
