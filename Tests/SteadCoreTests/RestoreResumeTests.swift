import XCTest
@testable import SteadCore

final class RestoreResumeTests: XCTestCase {
    func testIncomingIsPending() {
        XCTAssertEqual(RestoreResume.next(state: "inmigrate", resumeAttempted: false), .pending)
        XCTAssertEqual(RestoreResume.next(state: "", resumeAttempted: false), .pending)
    }

    func testPausedFirstTimeNeedsResume() {
        XCTAssertEqual(RestoreResume.next(state: "paused", resumeAttempted: false), .resume)
    }

    func testPausedAfterResumeAttemptFails() {
        XCTAssertEqual(
            RestoreResume.next(state: "paused", resumeAttempted: true),
            .failed("гость не вышел из паузы")
        )
    }

    func testResumedGuestIsDone() {
        // После успешного cont состояние «paused» уже не должно трактоваться
        // как ошибка: следующее чтение покажет running.
        XCTAssertEqual(RestoreResume.next(state: "running", resumeAttempted: true), .done)
        XCTAssertEqual(RestoreResume.next(state: "running", resumeAttempted: false), .done)
    }
}
