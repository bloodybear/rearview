import XCTest
@testable import Rearview

final class AXCoordinateCorrectionTests: XCTestCase {
    func testLegacyPreferenceAndExplicitSelection() {
        let name = "AXCoordinateCorrectionTests.\(UUID())"
        let defaults = UserDefaults(suiteName:name)!
        defer { defaults.removePersistentDomain(forName:name) }
        XCTAssertEqual(AXCoordinateCorrection.load(from:defaults), .yomi)
        defaults.set(true,forKey:AppDefaults.axScrollCoordinateCorrectionKey)
        XCTAssertEqual(AXCoordinateCorrection.load(from:defaults), .scroll)
        defaults.set("yomi",forKey:AXCoordinateCorrection.defaultsKey)
        XCTAssertEqual(AXCoordinateCorrection.load(from:defaults), .yomi)
        defaults.set("none",forKey:AXCoordinateCorrection.defaultsKey)
        XCTAssertEqual(AXCoordinateCorrection.load(from:defaults), .none)
    }
}
