#if DEBUG
import CoreGraphics
import XCTest
@testable import Rearview

final class OCRScrollUpdateTests: XCTestCase {
    private func line(_ text: String, _ rect: CGRect, id: UUID = UUID()) -> RecognizedLine {
        RecognizedLine(id: id, sourceText: text, normalizedRect: OCRPartialSnapshot.normalized(rect,
            size: CGSize(width: 600, height: 800)), confidence: 1, background: .lightBackground, foreground: .darkText,
            selectionFragments: [.init(text: text, normalizedRect: OCRPartialSnapshot.normalized(rect,
                size: CGSize(width: 600, height: 800)))])
    }
    func testProjectionPreservesIdentityTranslationAndSpatialIndex() throws {
        let body = CGRect(x: 100, y: 80, width: 500, height: 720)
        let moving = line("本文", CGRect(x: 140, y: 300, width: 200, height: 30))
        let fixed = line("一覧", CGRect(x: 5, y: 200, width: 60, height: 30))
        let boundary = line("境界", CGRect(x: 140, y: 130, width: 200, height: 30))
        let size = CGSize(width: 600, height: 800)
        let bitmap = FrameComparisonImage(frameID: 1, sourceSize: size, width: 600, height: 800,
            pixels: Array(repeating: 255, count: 600*800))
        let plan = OCRScrollPlan(geometry: OCRScrollGeometry(deltaY: -70, body: body, error: 0, support: 100),
            alignedReference: bitmap, comparison: bitmap, dirty: [])
        let batch = OCRService.RecognitionBatch(lines: [moving, fixed, boundary], debugItems: [],
            rawObservationCount: 3, missingCandidateCount: 0, confidenceRejected: [])
        let baseline = OCRPartialSnapshot(batch: batch, key: "same", frameID: 1, size: size,
            scale: 1, translations: [moving.id:"본문", fixed.id:"목록", boundary.id:"경계"])
        let (projected, dirty) = plan.project(baseline, scale: 1)
        XCTAssertEqual(projected.batch.lines.map(\.id), [moving.id, fixed.id])
        XCTAssertEqual(projected.translations[moving.id], "본문")
        XCTAssertNil(projected.translations[boundary.id])
        let box = OCRPartialSnapshot.pixels(projected.batch.lines[0].normalizedRect, size: size)
        XCTAssertEqual(box.minY, 230, accuracy: 0.001)
        XCTAssertEqual(projected.batch.lines[0].selectionFragments[0].normalizedRect,
                       projected.batch.lines[0].normalizedRect)
        XCTAssertEqual(projected.batch.lines[1].normalizedRect, fixed.normalizedRect)
        XCTAssertTrue(projected.grid.intersecting(CGRect(x: 140,y: 230,width: 20,height: 20)).contains(0))
        XCTAssertFalse(projected.grid.intersecting(CGRect(x: 140,y: 310,width: 20,height: 10)).contains(0))
        XCTAssertFalse(dirty.isEmpty, "Discarded boundary content needs re-recognition")
    }
    func testReferenceShiftAndPatchRetainUnprocessedChanges() {
        let size = CGSize(width: 10,height: 12)
        let old = FrameComparisonImage(frameID: 1, sourceSize: size, width: 10,height: 12,
            pixels: (0..<120).map { UInt8($0) })
        let geometry = OCRScrollGeometry(deltaY: -2,body: CGRect(x: 2,y: 2,width: 8,height: 10),error: 0,support: 10)
        var aligned = old.moving(geometry)
        XCTAssertEqual(aligned.pixels[4*10+3], old.pixels[6*10+3])
        XCTAssertEqual(aligned.pixels[4*10], old.pixels[4*10], "Fixed columns must stay in place")
        let current = FrameComparisonImage(frameID: 2,sourceSize: size,width: 10,height: 12,
            pixels: Array(repeating: 255,count: 120))
        aligned.apply(current,inside: [CGRect(x: 2,y: 10,width: 8,height: 2)])
        XCTAssertEqual(aligned.pixels[10*10+3],255)
        XCTAssertEqual(aligned.pixels[4*10+3],old.pixels[6*10+3], "Do not silently accept unprocessed pixels")
        XCTAssertEqual(aligned.frameID,2)
    }
    func testPreferenceDefaultsAndGlobalReset() throws {
        let suite = "OCRScrollUpdateTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(OCRScrollPreference.enabled(in: defaults))
        for choice in OCRProviderChoice.allCases {
            choice.save(to: defaults)
            let profile = OCRProfile(choice)
            XCTAssertTrue(OCRScrollPreference.enabled(in: defaults), choice.rawValue)
            defaults.set(false, forKey: profile.partialEnabledKey)
            XCTAssertFalse(OCRScrollPreference.enabled(in: defaults), choice.rawValue)
            XCTAssertTrue(OCRScrollPreference.load(from: defaults), choice.rawValue)
            defaults.set(true, forKey: profile.partialEnabledKey)
            XCTAssertTrue(OCRScrollPreference.enabled(in: defaults), choice.rawValue)
            defaults.set(false, forKey: profile.scrollEnabledKey)
            XCTAssertFalse(OCRScrollPreference.enabled(in: defaults), choice.rawValue)
        }

        AppSettings.reset(to: defaults)
        for choice in OCRProviderChoice.allCases {
            let profile = OCRProfile(choice)
            XCTAssertNil(defaults.object(forKey: profile.partialEnabledKey))
            XCTAssertNil(defaults.object(forKey: profile.scrollEnabledKey))
        }
        XCTAssertTrue(OCRScrollPreference.enabled(in: defaults))
    }
}
#endif
