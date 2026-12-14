import XCTest
@testable import Rearview

final class OCRRegionPlannerTests: XCTestCase {
    let bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)

    func testSharedLineMergesSeparatedChanges() throws {
        let line = CGRect(x: 20, y: 20, width: 300, height: 30)
        let grid = OCRBoxGrid(boxes: [line])
        let plan = try XCTUnwrap(OCRRegionPlanner.plan(dirty: [
            CGRect(x: 30, y: 25, width: 5, height: 5),
            CGRect(x: 300, y: 25, width: 5, height: 5)
        ], grid: grid, bounds: bounds))
        XCTAssertEqual(plan.regions.count, 1)
        XCTAssertEqual(plan.replaced, [0])
        XCTAssertTrue(plan.regions[0].contains(line))
    }

    func testExpansionRechecksPreviouslyNonIntersectingBoxes() throws {
        let boxes = [CGRect(x: 0, y: 0, width: 100, height: 20),
                     CGRect(x: 90, y: 10, width: 100, height: 20),
                     CGRect(x: 180, y: 20, width: 100, height: 20)]
        let plan = try XCTUnwrap(OCRRegionPlanner.plan(
            dirty: [CGRect(x: 2, y: 2, width: 2, height: 2)],
            grid: OCRBoxGrid(boxes: boxes), bounds: bounds))
        XCTAssertEqual(plan.replaced, [0, 1, 2])
    }

    func testDistantChangesStaySeparate() throws {
        let plan = try XCTUnwrap(OCRRegionPlanner.plan(dirty: [
            CGRect(x: 10, y: 10, width: 10, height: 10),
            CGRect(x: 900, y: 900, width: 10, height: 10)
        ], grid: OCRBoxGrid(boxes: []), bounds: bounds))
        XCTAssertEqual(plan.regions.count, 2)
        XCTAssertTrue(plan.replaced.isEmpty)
    }

    func testLargeAreaFallsBack() {
        XCTAssertNil(OCRRegionPlanner.plan(dirty: [bounds], grid: OCRBoxGrid(boxes: []), bounds: bounds))
    }
}

extension OCRRegionPlannerTests {
    func testIncrementalGridRemovesOldMembershipAndRegistersAddedBoxes() {
        let a = CGRect(x: 20, y: 20, width: 80, height: 20)
        let b = CGRect(x: 800, y: 800, width: 80, height: 20)
        let added = CGRect(x: 300, y: 300, width: 80, height: 20)
        let grid = OCRBoxGrid(boxes: [a, b])
        let updated = grid.updating(boxes: [b, added], retained: [1: 0])
        XCTAssertTrue(updated.intersecting(a).isEmpty)
        XCTAssertEqual(updated.intersecting(b), [0])
        XCTAssertEqual(updated.intersecting(added), [1])
    }

    func testNewlyMergedBoundingBoxIncludesAnotherOldLine() throws {
        let boxes = [CGRect(x: 20, y: 20, width: 100, height: 20),
                     CGRect(x: 200, y: 60, width: 100, height: 20),
                     CGRect(x: 140, y: 40, width: 40, height: 20)]
        let plan = try XCTUnwrap(OCRRegionPlanner.plan(dirty: [CGRect(x: 25, y: 25, width: 2, height: 2),
            CGRect(x: 205, y: 65, width: 2, height: 2)].map { $0 }, grid: OCRBoxGrid(boxes: boxes), bounds: bounds))
        XCTAssertEqual(plan.regions.count, 2)
        let merged = try XCTUnwrap(OCRRegionPlanner.plan(dirty: [plan.regions.reduce(CGRect.null) { $0.union($1) }],
            grid: OCRBoxGrid(boxes: boxes), bounds: bounds, padding: 4, seedPadding: 0))
        XCTAssertEqual(merged.replaced, [0, 1, 2])
    }
}
