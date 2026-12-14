// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Порог и сглаживание строки состояния Docker.
///
/// Дефект запуска #114 (14.12): пока владелец запускал контейнер, индикатор
/// написал «Docker не отвечает», хотя контейнер поднялся. Причина — одна проба
/// с коротким пределом: `docker run` держит демон, ответ не успевает, и первое
/// же обновление списков объявляло среду мёртвой. Эти тесты фиксируют правило:
/// тревога — только по порогу подряд идущих новых неудач, при активной операции
/// её нет вовсе, а успех снимает сомнение сразу.
final class DaemonHealthTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_797_200_000)

    /// Строка состояния, как её считает приложение: порог решает, ответил ли
    /// демон, а не одна проба.
    private func status(_ health: DaemonHealth, operationInProgress: Bool = false) -> EngineStatus {
        EngineStatus.of(
            state: .ready,
            daemonAnswers: !health.isDown,
            operationInProgress: operationInProgress
        )
    }

    func testSingleSlowAnswerKeepsIndicatorRunning() {
        // Один таймаут занятого движка — не приговор: счётчик не дошёл до порога.
        var health = DaemonHealth()
        XCTAssertEqual(health.refused(at: start), .counted(attempt: 1, of: 3))
        XCTAssertFalse(health.isDown)
        XCTAssertEqual(status(health), .running, "статус не дёргается на единичном таймауте")
    }

    func testRefusalsInsideOneStallCountOnce() {
        // Несколько обновлений подряд внутри одного залипания — одна неудача:
        // иначе порог набирался за секунды и тревога снова была мгновенной.
        var health = DaemonHealth()
        health.refused(at: start)
        XCTAssertEqual(health.refused(at: start.addingTimeInterval(1)), .ignored)
        XCTAssertEqual(health.refused(at: start.addingTimeInterval(2)), .ignored)
        XCTAssertEqual(health.consecutiveFailures, 1)
        XCTAssertEqual(status(health), .running)
    }

    func testThreeChecksInARowReportNoAnswer() {
        // Проверки идут с интервалом (опрос списков — раз в 15 с): только три
        // такие неудачи подряд дают «не отвечает».
        var health = DaemonHealth()
        health.refused(at: start)
        health.refused(at: start.addingTimeInterval(15))
        XCTAssertFalse(health.isDown, "двух проверок мало")
        XCTAssertEqual(health.refused(at: start.addingTimeInterval(30)), .counted(attempt: 3, of: 3))
        XCTAssertTrue(health.isDown)
        XCTAssertEqual(status(health), .failed(reason: .text("engine.failure.no.answer")))
    }

    func testActiveOperationShowsStartingInsteadOfNoAnswer() {
        // Демон молчит дольше порога, но идёт операция: движок занят ею.
        var health = DaemonHealth()
        health.refused(at: start)
        health.refused(at: start.addingTimeInterval(15))
        health.refused(at: start.addingTimeInterval(30))
        XCTAssertEqual(
            status(health, operationInProgress: true),
            .starting(seconds: nil),
            "пока идёт операция — «Запускается…», а не «не отвечает»"
        )
    }

    func testSuccessfulOperationRestoresRunningAtOnce() {
        // Операция закончилась успехом: это ответ демона делом, и ждать
        // следующего опроса, чтобы нарисовать «работает», незачем.
        var health = DaemonHealth()
        health.refused(at: start)
        health.refused(at: start.addingTimeInterval(15))
        health.operationSucceeded()
        XCTAssertFalse(health.isDown)
        XCTAssertEqual(health.consecutiveFailures, 0)
        XCTAssertEqual(status(health), .running)
        // Следующая неудача — снова первая, а не продолжение старой серии.
        XCTAssertEqual(health.refused(at: start.addingTimeInterval(60)), .counted(attempt: 1, of: 3))
    }

    func testAnswerAfterAlarmRestoresRunningAtOnce() {
        var health = DaemonHealth()
        health.refused(at: start)
        health.refused(at: start.addingTimeInterval(15))
        health.refused(at: start.addingTimeInterval(30))
        XCTAssertTrue(health.isDown)
        XCTAssertEqual(health.answered(), .answered)
        XCTAssertEqual(status(health), .running, "ответ снимает тревогу сразу")
    }

    func testForgettingEngineDropsTheStreak() {
        // Движок пересоздан: молчание прежнего к новому не относится.
        var health = DaemonHealth()
        health.refused(at: start)
        health.refused(at: start.addingTimeInterval(15))
        health.forget()
        XCTAssertEqual(health.consecutiveFailures, 0)
        XCTAssertNil(health.lastCountedRefusalAt)
        XCTAssertEqual(status(health), .running)
    }

    func testJournalNamesAttemptAndThenMovesToAlarm() {
        // В журнал идут попытки до порога: «попытка 1/3», «2/3», «3/3». После
        // порога строка «не отвечает» уже стоит — журнал молчит.
        var health = DaemonHealth()
        XCTAssertEqual(health.refused(at: start).journalAttempt?.attempt, 1)
        XCTAssertNil(health.refused(at: start.addingTimeInterval(1)).journalAttempt)
        XCTAssertEqual(health.refused(at: start.addingTimeInterval(15)).journalAttempt?.attempt, 2)
        let third = health.refused(at: start.addingTimeInterval(30))
        XCTAssertEqual(third.journalAttempt?.attempt, 3)
        XCTAssertEqual(third.journalAttempt?.of, 3)
        XCTAssertNil(health.refused(at: start.addingTimeInterval(45)).journalAttempt)
        XCTAssertTrue(health.isDown, "тревога не снимается новыми неудачами")
    }

    func testProbeFailureLineCarriesAttemptAndCause() {
        // Строка журнала называет попытку и причину: по ней видно, что это
        // проверка, а не приговор.
        let catalog = StringsCatalog.bundled()
        let cause = catalog.text("journal.docker.probe.timeout", language: StringsCatalog.sourceLanguage)
        let line = catalog.format(
            "journal.docker.probe.failed",
            language: StringsCatalog.sourceLanguage,
            arguments: [1, 3, cause]
        )
        XCTAssertTrue(line.hasPrefix("docker: "), "строка журнала: \(line)")
        XCTAssertTrue(line.contains("1/3"), "номер попытки и порог: \(line)")
        XCTAssertTrue(line.contains(cause), "причина отказа: \(line)")
    }
}
