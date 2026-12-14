import XCTest
@testable import Rearview

final class OCRRefreshScheduleTests: XCTestCase {
    func testHybridYomiRespectsOnlyTheApplicableIntervalAndItsSharedBudget() {
        var schedule = OCRRefreshSchedule()
        let start = ContinuousClock.now
        schedule.started(.full, at: start)
        XCTAssertEqual(schedule.hybridYomiWait(for: .full, fullMilliseconds: 300, partialMilliseconds: 1900,
                                               now: start + .milliseconds(300)), .zero)
        XCTAssertEqual(schedule.hybridYomiWait(for: .partial, fullMilliseconds: 1900, partialMilliseconds: 50,
                                               now: start + .milliseconds(100)), .milliseconds(150))
        schedule.started(.partial, at: start + .milliseconds(250))
        XCTAssertEqual(schedule.hybridYomiWait(for: .full, fullMilliseconds: 600, partialMilliseconds: 800,
                                               now: start + .milliseconds(450)), .milliseconds(150))
        XCTAssertEqual(schedule.hybridYomiWait(for: .partial, fullMilliseconds: 600, partialMilliseconds: 800,
                                               now: start + .milliseconds(450)), .milliseconds(600))
    }

    func testComparisonWaitsUntilFirstAvailablePath() {
        let start = ContinuousClock.now
        var schedule = OCRRefreshSchedule()
        XCTAssertNil(schedule.comparisonWaitKind(fullMilliseconds: 200, partialMilliseconds: 100, now: start))
        schedule.started(.full, at: start)
        XCTAssertEqual(schedule.comparisonWaitKind(fullMilliseconds: 200, partialMilliseconds: 100,
            now: start + .milliseconds(50)), .partial)
        XCTAssertNil(schedule.comparisonWaitKind(fullMilliseconds: 200, partialMilliseconds: 100,
            now: start + .milliseconds(100)))
        schedule.started(.partial, at: start + .milliseconds(150))
        XCTAssertEqual(schedule.comparisonWaitKind(fullMilliseconds: 200, partialMilliseconds: 100,
            now: start + .milliseconds(180)), .full)
        XCTAssertNil(schedule.comparisonWaitKind(fullMilliseconds: 200, partialMilliseconds: 100,
            now: start + .milliseconds(200)))
        XCTAssertNil(schedule.comparisonWaitKind(fullMilliseconds: 200, partialMilliseconds: 0,
            now: start + .milliseconds(180)))
    }
    func testPartialWorkDoesNotPostponeFullDeadline() {
        let start = ContinuousClock.now
        var schedule = OCRRefreshSchedule()
        schedule.started(.full, at: start)
        schedule.started(.partial, at: start + .milliseconds(150))
        XCTAssertEqual(schedule.remaining(for: .full, fullMilliseconds: 200,
            partialMilliseconds: 100, now: start + .milliseconds(180)), .milliseconds(20))
        XCTAssertEqual(schedule.remaining(for: .partial, fullMilliseconds: 200,
            partialMilliseconds: 100, now: start + .milliseconds(180)), .milliseconds(70))
    }
    func testUnlimitedPartialAndInitialRecognitionDoNotWait() {
        let now = ContinuousClock.now
        var schedule = OCRRefreshSchedule()
        XCTAssertEqual(schedule.remaining(for: .full, fullMilliseconds: 500,
            partialMilliseconds: 100, now: now), .zero)
        schedule.started(.full, at: now)
        XCTAssertEqual(schedule.remaining(for: .partial, fullMilliseconds: 500,
            partialMilliseconds: 0, now: now), .zero)
    }
}
