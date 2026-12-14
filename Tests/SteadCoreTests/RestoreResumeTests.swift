// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest

@testable import SteadCore

/// Гость после `snapshot.restore` обязан идти.
///
/// Снимок снимается с машины на паузе (только так память не меняется, пока её
/// пишут в файл), и `-incoming` поднимает её в том же состоянии. Запуск #104
/// (13.12): «состояние поднято» в 23:30:24, дальше 135 с «нет ответа» — гость
/// стоял, VCPU не запускались, `dockerd` не мог ответить. Проверяется ровно
/// правило: что делать по ответу `query-status` и когда сдаваться.
final class RestoreResumeTests: XCTestCase {
    private let began = Date(timeIntervalSince1970: 1_000)

    /// Причина словами — на языке-источнике: ядро отдаёт ключ и аргументы.
    private func ruText(_ message: LocalizedMessage?) -> String {
        guard let message else { return "" }
        return message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    private func limits(
        load: TimeInterval = 30,
        answer: TimeInterval = 30,
        attempts: Int = 3,
        gap: TimeInterval = 1,
        confirm: TimeInterval = 5
    ) -> RestoreResume.Limits {
        RestoreResume.Limits(
            loadLimit: load,
            answerLimit: answer,
            resumeAttempts: attempts,
            attemptGap: gap,
            confirmLimit: confirm
        )
    }

    /// Рабочий снимок: никаких команд `cont` не нужно, и это видно в журнале.
    func testRunningSnapshotNeedsNoCommand() {
        var resume = RestoreResume()
        XCTAssertEqual(resume.observe(status: "running", at: began), .arrived(
            RestoreResumeReport(way: .running, trail: ["running"])
        ))
    }

    /// Снимок из паузы — тот самый случай: сперва `cont`, потом подтверждение.
    func testPausedSnapshotIsResumedAndProven() {
        var resume = RestoreResume()
        XCTAssertEqual(resume.observe(status: "paused", at: began), .resume(attempt: 1))
        let after = began.addingTimeInterval(1.5)
        XCTAssertEqual(
            resume.observe(status: "running", at: after),
            .arrived(RestoreResumeReport(way: .resumedFromPause, trail: ["paused", "cont #1", "running"]))
        )
    }

    /// Пока `query-status` говорит `inmigrate`, `cont` отправлять нельзя: QEMU
    /// отвергнет его («in the middle of incoming migration»), и настоящая
    /// пауза после загрузки осталась бы без команды.
    func testLoadingStateWaitsInsteadOfSendingCont() {
        var resume = RestoreResume()
        XCTAssertEqual(resume.observe(status: "inmigrate", at: began), .waiting)
        XCTAssertEqual(resume.observe(status: "inmigrate", at: began.addingTimeInterval(5)), .waiting)
        XCTAssertEqual(
            resume.observe(status: "paused", at: began.addingTimeInterval(6)),
            .resume(attempt: 1)
        )
    }

    /// Пауза, которая не снимается: попытки кончились — честная причина с
    /// `query-status` в тексте, а не «не удалось».
    func testStubbornPauseGivesUpWithProof() {
        var resume = RestoreResume(limits: limits(attempts: 2, gap: 1, confirm: 5))
        var now = began
        var attempts = 0
        var stall: RestoreStall?
        for _ in 0..<40 {
            now = now.addingTimeInterval(1)
            switch resume.observe(status: "paused", at: now) {
            case .resume: attempts += 1
            case .gaveUp(let reason): stall = reason
            default: break
            }
            if stall != nil { break }
        }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(stall, .stuckInPause(status: "paused", attempts: 2))
        XCTAssertEqual(stall?.code, "paused")
        XCTAssertEqual(
            ruText(stall?.reason),
            "гость не вышел из паузы: query-status=paused после 2 команд cont"
        )
    }

    /// Молчащий QMP: ждать вечно нельзя, и причина — «не отвечает», а не
    /// «гость на паузе»: это разные отказы.
    func testSilentMonitorGivesUpByAnswerLimit() {
        var resume = RestoreResume(limits: limits(answer: 10))
        XCTAssertEqual(resume.observe(status: nil, at: began), .waiting)
        XCTAssertEqual(
            resume.observe(status: nil, at: began.addingTimeInterval(10)),
            .gaveUp(.noAnswer(seconds: 10))
        )
    }

    /// Состояние, которое так и не загрузилось: причина называет предел, а не
    /// оставляет «загружается» навсегда.
    func testLoadingForeverGivesUpByLoadLimit() {
        var resume = RestoreResume(limits: limits(load: 12))
        XCTAssertEqual(resume.observe(status: "postmigrate", at: began), .waiting)
        XCTAssertEqual(
            resume.observe(status: "postmigrate", at: began.addingTimeInterval(13)),
            .gaveUp(.stillLoading(seconds: 13))
        )
    }

    /// Гость, который не «стоит», а сломан: повтор `cont` не поможет, и это
    /// видно сразу по `guest-panicked`.
    func testBrokenGuestIsNamedImmediately() {
        var resume = RestoreResume()
        XCTAssertEqual(
            resume.observe(status: "guest-panicked", at: began),
            .gaveUp(.guestState("guest-panicked"))
        )
    }

    /// Ответ монитора нормализуется: регистр и пробелы не должны менять решение.
    func testStatusIsNormalised() {
        var resume = RestoreResume()
        XCTAssertEqual(resume.observe(status: " Running\n", at: began), .arrived(
            RestoreResumeReport(way: .running, trail: ["running"])
        ))
    }

    /// Строка журнала — то, по чему владелец и разбор понимают, что сделали.
    func testJournalLinesSayWhatHappened() {
        XCTAssertEqual(
            ruText(SnapshotJournal.restoreOK(RestoreResumeReport(way: .running, trail: ["running"]))),
            "snapshot.restore: ok (running); query-status: running"
        )
        XCTAssertEqual(
            ruText(SnapshotJournal.restoreOK(RestoreResumeReport(
                way: .resumedFromPause,
                trail: ["paused", "cont #1", "running"]
            ))),
            "snapshot.restore: ok (paused→cont, status=running); query-status: paused → cont #1 → running"
        )
        // Без следа строка всё равно называет результат: разбор журнала ищет
        // `status=running`, а не пустые скобки.
        XCTAssertEqual(
            ruText(SnapshotJournal.restoreOK(RestoreResumeReport(way: .resumedFromPause))),
            "snapshot.restore: ok (paused→cont, status=running)"
        )
        XCTAssertEqual(
            ruText(SnapshotJournal.restoreStalled(.stuckInPause(status: "paused", attempts: 3))),
            "snapshot.restore: отказ — код=paused; гость не вышел из паузы: query-status=paused после 3 команд cont"
        )
    }

    /// Повтор `cont` не чаще, чем даёт QEMU время ответить: иначе три попытки
    /// уходят в одну секунду и превращаются в одну.
    func testRepeatedContWaitsBetweenAttempts() {
        var resume = RestoreResume(limits: limits(attempts: 3, gap: 1))
        XCTAssertEqual(resume.observe(status: "paused", at: began), .resume(attempt: 1))
        XCTAssertEqual(resume.observe(status: "paused", at: began.addingTimeInterval(0.2)), .waiting)
        XCTAssertEqual(
            resume.observe(status: "paused", at: began.addingTimeInterval(1.1)),
            .resume(attempt: 2)
        )
    }
}
