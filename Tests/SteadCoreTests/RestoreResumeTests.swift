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

    func testPrelaunchNeedsResume() {
        // После `system_reset` из shutdown QEMU отвечает `prelaunch`, и
        // запустить гостя из этого состояния можно только через `cont`.
        XCTAssertEqual(RestoreResume.next(state: "prelaunch", resumeAttempted: false), .resume)
        XCTAssertEqual(
            RestoreResume.next(state: "prelaunch", resumeAttempted: true),
            .failed("гость не вышел из паузы")
        )
    }

    func testShutdownAfterRestoreIsFailure() {
        // `-no-shutdown` держит QEMU живым, но сама машина остановлена:
        // считать восстановление успешным нельзя, иначе ждём Docker вхолостую.
        XCTAssertEqual(
            RestoreResume.next(state: "shutdown", resumeAttempted: false),
            .failed("гость остановлен в состоянии shutdown — нужен сброс")
        )
    }

    func testResumedGuestIsDone() {
        // После успешного cont состояние «paused» уже не должно трактоваться
        // как ошибка: следующее чтение покажет running.
        XCTAssertEqual(RestoreResume.next(state: "running", resumeAttempted: true), .done)
        XCTAssertEqual(RestoreResume.next(state: "running", resumeAttempted: false), .done)
    }
}
