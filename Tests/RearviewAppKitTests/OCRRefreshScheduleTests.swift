import XCTest
@testable import Rearview

final class OCRRefreshScheduleTests: XCTestCase {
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
