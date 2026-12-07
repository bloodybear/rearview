import XCTest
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
        let source=AXYomiMatching.Source(node:1,line:0,text:word.Text,y:800)
        let values=AXYomiMatching.matches(sources:[source],lines:[(0,line)],originY:100)
        XCTAssertEqual(values.first?.dy,-680)
        XCTAssertTrue(AXYomiMatching.matches(sources:[source,source],lines:[(0,line)],originY:100).isEmpty)
    }
}
