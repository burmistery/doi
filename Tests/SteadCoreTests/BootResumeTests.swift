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

    func testDefaultParkRetryIsOneQuickSecondAttempt() {
        let park = BootResume.ParkRetry()
        // Одна быстрая переподключательная попытка: подключение к QMP теперь
        // ограничено секундой, и прежние три попытки только растягивали уход в
        // фон (замер 14.12, #110: «пауза не удалась» через 88 с).
        XCTAssertEqual(park.attempts, 2)
        // Бюджет фона — секунды, поэтому задержка меньше, чем у снятия с
        // паузы: 300 мс против 1500 мс.
        XCTAssertEqual(park.delayMilliseconds, 300)
        XCTAssertLessThan(park.delay, BootResume.Retry().delay)
    }
}

/// Ошибка QMP, с которой гость ещё жив: монитор не принял подключение.
private struct QMPUnavailable: Error, CustomStringConvertible {
    var description: String { "QMP-монитор недоступен" }
}

/// Пауза на переходе в фон не должна выгружать гостя после одного отказа QMP:
/// прежний путь звал `host.stop()` с первой неудачи, и возврат на экран был
/// холодной загрузкой 110–127 с (замер 13.12, 12:02:57.088).
@MainActor
final class ParkRetryTests: XCTestCase {
    func testFailureIsRetriedBeforeUnload() async {
        let retry = BootResume.ParkRetry(attempts: 3, delayMilliseconds: 0)
        var calls = 0
        let outcome = await retry.run(
            unloadIfPauseFails: true,
            isScreenBack: { false },
            pause: {
                calls += 1
                throw QMPUnavailable()
            }
        )
        XCTAssertEqual(calls, 3, "одна попытка вместо трёх — это ровно дефект: гость выгружен зря")
        XCTAssertEqual(outcome.verdict, .unload, "выгрузка — только когда попытки кончились")
        XCTAssertEqual(outcome.attempts, 3)
        XCTAssertEqual(outcome.failures.count, 3)
        XCTAssertEqual(outcome.lastError, "QMP-монитор недоступен")
    }

    func testSuccessOnSecondAttemptDoesNotUnload() async {
        let retry = BootResume.ParkRetry(attempts: 3, delayMilliseconds: 0)
        var calls = 0
        let outcome = await retry.run(
            unloadIfPauseFails: true,
            isScreenBack: { false },
            pause: {
                calls += 1
                if calls == 1 { throw QMPUnavailable() }
            }
        )
        XCTAssertEqual(calls, 2, "второй отказ QMP — не повод выгружать: пауза ставится со второй попытки")
        XCTAssertEqual(outcome.verdict, .paused, "гость на паузе, значит ни выгрузки, ни перезапуска")
        XCTAssertEqual(outcome.attempts, 2)
        XCTAssertEqual(outcome.failures, ["QMP-монитор недоступен"])
    }

    func testFirstAttemptPauseIsNotRetried() async {
        let retry = BootResume.ParkRetry(attempts: 3, delayMilliseconds: 0)
        var calls = 0
        let outcome = await retry.run(
            unloadIfPauseFails: true,
            isScreenBack: { false },
            pause: { calls += 1 }
        )
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(outcome.verdict, .paused)
        XCTAssertEqual(outcome.attempts, 1)
        XCTAssertTrue(outcome.failures.isEmpty)
    }

    func testScreenBackStopsRetryingAndKeepsGuest() async {
        let retry = BootResume.ParkRetry(attempts: 3, delayMilliseconds: 0)
        var calls = 0
        let outcome = await retry.run(
            unloadIfPauseFails: true,
            isScreenBack: { true },
            pause: {
                calls += 1
                throw QMPUnavailable()
            }
        )
        // Пауза живому экрану не нужна, выгрузка — тем более: ждать повтора
        // на глазах у пользователя незачем.
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(outcome.verdict, .keptRunning)
    }

    func testInactivePauseIsNotRetriedAndKeepsGuest() async {
        let retry = BootResume.ParkRetry(attempts: 3, delayMilliseconds: 0)
        var calls = 0
        let outcome = await retry.run(
            unloadIfPauseFails: false,
            isScreenBack: { false },
            pause: {
                calls += 1
                throw QMPUnavailable()
            }
        )
        // `.inactive` не изменился: пауза обязана встать до снимка сцены,
        // выгрузки там нет — повтор только задержал бы снимок.
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(outcome.verdict, .keptRunning)
        XCTAssertEqual(outcome.attempts, 1)
    }
}
