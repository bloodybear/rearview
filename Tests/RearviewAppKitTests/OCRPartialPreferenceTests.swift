import AppKit
import XCTest
@testable import Rearview

final class OCRPartialPreferenceTests: XCTestCase {
    func testPreferenceIsOnByDefaultAndResetIncludesIt() throws {
        let suite = "partial-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = OCRProfile.active(in: defaults).partialEnabledKey
        XCTAssertTrue(OCRPartialPreference.enabled(in: defaults))
        defaults.set(false, forKey: key)
        XCTAssertFalse(OCRPartialPreference.enabled(in: defaults))
        AppSettings.reset(to: defaults)
        XCTAssertNil(defaults.object(forKey: key))
        XCTAssertTrue(OCRPartialPreference.enabled(in: defaults))
    }
    func testYomiPartialIntervalClampsAndResetPreservesLegacyDefaults() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "partial-interval-\(UUID())"))
        XCTAssertEqual(OCRProviderSettings.partialInterval(from: defaults), 50)
        for (stored, expected) in [(-1,0),(0,0),(100,100),(3000,2000)] {
            defaults.set(stored, forKey: OCRProviderSettings.partialIntervalKey)
            XCTAssertEqual(OCRProviderSettings.partialInterval(from: defaults), expected)
        }
        defaults.set(750, forKey: OCRProviderSettings.intervalKey(for: .vision))
        defaults.set(250, forKey: OCRProviderSettings.intervalKey(for: .yomi))
        XCTAssertEqual(OCRProviderSettings.load(provider: .vision, from: defaults).minimumIntervalMilliseconds, 750)
        XCTAssertEqual(OCRProviderSettings.load(provider: .yomi, from: defaults).minimumIntervalMilliseconds, 250)
        AppSettings.reset(to: defaults)
        XCTAssertNil(defaults.object(forKey: OCRProviderSettings.partialIntervalKey))
        XCTAssertEqual(OCRProviderSettings.partialInterval(from: defaults), 50)
        XCTAssertEqual(OCRProviderSettings.load(provider: .yomi, from: defaults).minimumIntervalMilliseconds, 250)
    }

    func testEnginePartialIntervalsAreIndependentAndBothReset() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "partial-independent-\(UUID())"))
        defaults.set(0, forKey: OCRProviderSettings.visionPartialIntervalKey)
        defaults.set(700, forKey: OCRProviderSettings.partialIntervalKey)
        XCTAssertEqual(OCRProviderSettings.partialInterval(provider: .vision, from: defaults), 0)
        XCTAssertEqual(OCRProviderSettings.partialInterval(provider: .yomi, from: defaults), 700)
        AppSettings.reset(to: defaults)
        XCTAssertNil(defaults.object(forKey: OCRProviderSettings.visionPartialIntervalKey))
        XCTAssertNil(defaults.object(forKey: OCRProviderSettings.partialIntervalKey))
        XCTAssertEqual(OCRProviderSettings.partialInterval(provider: .vision, from: defaults), 50)
        XCTAssertEqual(OCRProviderSettings.partialInterval(provider: .yomi, from: defaults), 50)
    }
}
