import XCTest
@testable import SteadCore

final class ActiveTimeClockTests: XCTestCase {
    func testElapsedWithoutPauseIsWallTime() {
        let clock = ActiveTimeClock()
        let start = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(clock.activeElapsed(since: start, now: start.addingTimeInterval(12)), 12, accuracy: 0.001)
    }

    func testPauseTimeIsNotCounted() {
        let clock = ActiveTimeClock()
        let start = Date(timeIntervalSince1970: 1000)
        let pauseAt = start.addingTimeInterval(5)
        let resumeAt = start.addingTimeInterval(185)
        XCTAssertTrue(clock.suspend(at: pauseAt))
        XCTAssertTrue(clock.resume(at: resumeAt))
        // 190 секунд по стенным часам, но 180 из них — пауза в фоне.
        let elapsed = clock.activeElapsed(since: start, now: start.addingTimeInterval(190))
        XCTAssertEqual(elapsed, 10, accuracy: 0.001)
    }

    func testElapsedFreezesWhileSuspended() {
        let clock = ActiveTimeClock()
        let start = Date(timeIntervalSince1970: 1000)
        clock.suspend(at: start.addingTimeInterval(7))
        XCTAssertEqual(
            clock.activeElapsed(since: start, now: start.addingTimeInterval(200)),
            7,
            accuracy: 0.001
        )
        XCTAssertTrue(clock.isSuspended)
    }

    func testRepeatedSuspendDoesNotRestartPause() {
        let clock = ActiveTimeClock()
        let start = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(clock.suspend(at: start.addingTimeInterval(4)))
        XCTAssertFalse(clock.suspend(at: start.addingTimeInterval(6)))
        clock.resume(at: start.addingTimeInterval(14))
        // Пауза с 4 по 14 — 10 секунд, а не с 6.
        XCTAssertEqual(
            clock.activeElapsed(since: start, now: start.addingTimeInterval(14)),
            4,
            accuracy: 0.001
        )
    }

    func testResetClearsAccumulatedPauses() {
        let clock = ActiveTimeClock()
        let start = Date(timeIntervalSince1970: 1000)
        clock.suspend(at: start.addingTimeInterval(2))
        clock.resume(at: start.addingTimeInterval(20))
        clock.reset()
        let newStart = start.addingTimeInterval(30)
        XCTAssertEqual(
            clock.activeElapsed(since: newStart, now: newStart.addingTimeInterval(3)),
            3,
            accuracy: 0.001
        )
    }

    func testResumeWithoutSuspendIsNoOp() {
        let clock = ActiveTimeClock()
        XCTAssertFalse(clock.resume())
        XCTAssertFalse(clock.isSuspended)
    }
}
