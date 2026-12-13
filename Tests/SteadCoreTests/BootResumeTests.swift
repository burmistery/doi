// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Proof for the return-to-screen rule: a guest that was still booting when the
/// screen came back must have its Docker wait restarted. Without it `.booting`
/// has no task that could ever finish it, and the screen says «среда
/// загружается» forever (замер 13.12: 20 минут без единого запроса к демону).
final class BootResumeTests: XCTestCase {
    func testRestartsWaitForBootingGuestWithoutWait() {
        XCTAssertTrue(BootResume.shouldRestartWait(guest: .booting, waitIsRunning: false))
    }

    func testKeepsRunningWait() {
        // Вторая задача поверх первой — два цикла опроса и двойные записи в журнал.
        XCTAssertFalse(BootResume.shouldRestartWait(guest: .booting, waitIsRunning: true))
    }

    func testIgnoresStatesThatDoNotBoot() {
        for guest in [EngineState.stopped, .preparing, .ready, .paused, .failed] {
            XCTAssertFalse(
                BootResume.shouldRestartWait(guest: guest, waitIsRunning: false),
                "\(guest.rawValue) не грузится — опрос демона не наш"
            )
        }
    }

    func testResumeIsRetriedBeforeGivingUp() {
        let retry = BootResume.Retry(attempts: 3, delay: 1.5)
        // Один отказ QMP сразу после возврата на экран — ещё не гибель гостя.
        XCTAssertTrue(retry.shouldRetry(afterFailedAttempt: 0))
        XCTAssertTrue(retry.shouldRetry(afterFailedAttempt: 1))
        XCTAssertFalse(retry.shouldRetry(afterFailedAttempt: 2))
        XCTAssertGreaterThan(retry.delay, 0, "повтор без паузы — это тот же один запрос")
    }

    func testResumeRestartsEngineExactlyOnce() {
        // QMP мёртв: снимать паузу нечем, спасает один холодный перезапуск.
        let policy = BootResume.AutoRestart()
        XCTAssertTrue(policy.mayRestart(used: 0), "первый возврат обязан попробовать перезапуск")
        XCTAssertFalse(policy.mayRestart(used: 1), "второй перезапуск дал бы карусель")
        XCTAssertFalse(policy.mayRestart(used: 2))
    }

    func testRestartLabelSaysWhatHappensAndHowLong() {
        let label = BootResume.AutoRestart().label(attempt: 1)
        XCTAssertTrue(label.contains("перезапускаю"), label)
        XCTAssertTrue(label.contains("1 из 1"), "человек должен видеть, что попытка одна: \(label)")
        XCTAssertTrue(label.contains("2 минуты"), "без оценки времени экран выглядит зависшим: \(label)")
    }
}
