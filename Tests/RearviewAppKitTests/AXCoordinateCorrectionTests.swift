import XCTest
@testable import Rearview

final class AXCoordinateCorrectionTests: XCTestCase {
    private func withDefaults(_ body: (UserDefaults) -> Void) {
        let name = "AXCoordinateCorrectionTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        body(defaults)
    }
    func testNewInstallDefaultsOnAndPersistsToggle() {
        withDefaults { defaults in
            XCTAssertTrue(AXCoordinateCorrection.load(from: defaults))
            XCTAssertEqual(defaults.object(forKey: AXCoordinateCorrection.enabledKey) as? Bool, true)
            AXCoordinateCorrection.save(false, to: defaults)
            XCTAssertFalse(AXCoordinateCorrection.load(from: defaults))
            AXCoordinateCorrection.save(true, to: defaults)
            XCTAssertTrue(AXCoordinateCorrection.load(from: defaults))
        }
    }
    func testMigratesEveryLegacyModeAndRemovesRetiredKeys() {
        for (mode, enabled) in [("yomi", true), ("none", false), ("scroll", false)] {
            withDefaults { defaults in
                defaults.set(mode, forKey: AXCoordinateCorrection.legacyKey)
                defaults.set(true, forKey: AppDefaults.axScrollCoordinateCorrectionKey)
                defaults.set("ax", forKey: "axScrollMethod")
                XCTAssertEqual(AXCoordinateCorrection.load(from: defaults), enabled)
                for key in [AXCoordinateCorrection.legacyKey, AppDefaults.axScrollCoordinateCorrectionKey, "axScrollMethod"] {
                    XCTAssertNil(defaults.object(forKey: key))
                }
                XCTAssertEqual(AXCoordinateCorrection.load(from: defaults), enabled)
            }
        }
    }
    func testOldScrollBooleanMigratesOffForBothValues() {
        for enabled in [false, true] {
            withDefaults { defaults in
                defaults.set(enabled, forKey: AppDefaults.axScrollCoordinateCorrectionKey)
                XCTAssertFalse(AXCoordinateCorrection.load(from: defaults))
            }
        }
    }
    func testNewPreferenceTakesPriorityAndResetRestoresDefault() {
        withDefaults { defaults in
            defaults.set(false, forKey: AXCoordinateCorrection.enabledKey)
            defaults.set("yomi", forKey: AXCoordinateCorrection.legacyKey)
            XCTAssertFalse(AXCoordinateCorrection.load(from: defaults))
            AXCoordinateCorrection.save(false, to: defaults)
            AppSettings.reset(to: defaults)
            XCTAssertTrue(AXCoordinateCorrection.load(from: defaults))
        }
    }
}
