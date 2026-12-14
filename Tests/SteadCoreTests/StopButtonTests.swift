// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Одна кнопка остановки: мягкая ступень → принудительная.
///
/// Проверяются ровно те свойства, которые владелец назвал словами: подпись
/// меняется по ходу остановки, принудительная появляется через 10 секунд, и
/// до этого срока кнопка не зовёт SIGKILL.
final class StopButtonTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 2_000_000)

    private func at(_ seconds: TimeInterval) -> Date {
        start.addingTimeInterval(seconds)
    }

    // MARK: - Подписи

    func testIdleTitleOffersSoftStop() {
        XCTAssertEqual(StopButton.stop.title(at: start), .text("stop.title.stop"))
        XCTAssertEqual(StopButton.stop.action, .stop)
        XCTAssertTrue(StopButton.stop.isEnabled)
    }

    func testStoppedTitleOffersStart() {
        XCTAssertEqual(StopButton.stopped.title(at: start), .text("stop.title.start"))
        XCTAssertEqual(StopButton.stopped.action, .start)
        XCTAssertTrue(StopButton.stopped.isEnabled)
    }

    func testStoppingTitleCountsSeconds() {
        let state = StopButton.stopping(since: start)
        XCTAssertEqual(state.title(at: at(0)), LocalizedMessage("stop.title.stopping", .number(0)))
        XCTAssertEqual(state.title(at: at(7)), LocalizedMessage("stop.title.stopping", .number(7)))
        // Неполная секунда не округляется вверх: цифра не опережает время.
        XCTAssertEqual(state.title(at: at(7.9)), LocalizedMessage("stop.title.stopping", .number(7)))
    }

    func testForceTitleIsOneButtonLabel() {
        XCTAssertEqual(
            StopButton.forceReady(since: start).title(at: at(10)),
            .text("stop.title.force")
        )
        XCTAssertEqual(StopButton.forceReady(since: start).action, .force)
    }

    func testForcingTitleSaysWhatIsHappening() {
        XCTAssertEqual(StopButton.forcing.title(at: at(11)), .text("stop.title.forcing"))
        XCTAssertEqual(StopButton.forcing.status(at: at(11)), .text("stop.title.forcing"))
    }

    // MARK: - Таймаут 10 секунд

    func testSoftStopStaysSoftBeforeGrace() {
        let state = StopButton.stopping(since: start)
        XCTAssertEqual(state.advanced(at: at(0)), state)
        XCTAssertEqual(state.advanced(at: at(9.9)), state)
        XCTAssertFalse(state.advanced(at: at(9.9)).isEnabled)
    }

    func testSoftStopBecomesForceAfterGrace() {
        let state = StopButton.stopping(since: start)
        let later = state.advanced(at: at(StopButton.softGrace))
        XCTAssertEqual(later, .forceReady(since: start))
        XCTAssertTrue(later.isEnabled)
        XCTAssertEqual(later.title(at: at(10)), .text("stop.title.force"))
    }

    func testGraceIsTenSeconds() {
        XCTAssertEqual(StopButton.softGrace, 10)
    }

    func testOtherStepsDoNotAdvance() {
        XCTAssertEqual(StopButton.stop.advanced(at: at(60)), .stop)
        XCTAssertEqual(StopButton.stopped.advanced(at: at(60)), .stopped)
        XCTAssertEqual(StopButton.forcing.advanced(at: at(60)), .forcing)
        let forced = StopButton.forceReady(since: start)
        XCTAssertEqual(forced.advanced(at: at(60)), forced)
    }

    // MARK: - Что можно нажимать

    func testOnlyIdleStepsAcceptPress() {
        XCTAssertTrue(StopButton.stop.isEnabled)
        XCTAssertTrue(StopButton.forceReady(since: start).isEnabled)
        XCTAssertTrue(StopButton.stopped.isEnabled)
        XCTAssertFalse(StopButton.stopping(since: start).isEnabled)
        XCTAssertFalse(StopButton.forcing.isEnabled)
    }

    func testStoppingStepsAreReportedAsStopping() {
        XCTAssertTrue(StopButton.stopping(since: start).isStopping)
        XCTAssertTrue(StopButton.forceReady(since: start).isStopping)
        XCTAssertTrue(StopButton.forcing.isStopping)
        XCTAssertFalse(StopButton.stop.isStopping)
        XCTAssertFalse(StopButton.stopped.isStopping)
    }

    // MARK: - Подсказки

    func testForceWarnsAboutUnsafeData() {
        let hint = StopButton.forceReady(since: start).hint
        XCTAssertEqual(hint, .text("stop.hint.data"))
    }

    func testSoftAndIdleStepsHaveNoWarning() {
        XCTAssertNil(StopButton.stop.hint)
        XCTAssertNil(StopButton.stopping(since: start).hint)
        XCTAssertNil(StopButton.stopped.hint)
    }

    func testStatusExplainsSoftAttempt() {
        // Строка статуса не обещает SIGKILL раньше времени: он появится только
        // в подписи кнопки, когда человек сам решит добить.
        XCTAssertEqual(StopButton.stopping(since: start).status(at: at(3)), .text("stop.status.waiting"))
        XCTAssertEqual(
            StopButton.forceReady(since: start).status(at: at(10)),
            LocalizedMessage("stop.status.grace", .number(10))
        )
        XCTAssertNil(StopButton.stop.status(at: start))
        XCTAssertNil(StopButton.stopped.status(at: start))
    }

    func testSymbolsDifferBetweenSoftAndForce() {
        XCTAssertEqual(StopButton.stop.symbol, "stop.circle.fill")
        XCTAssertEqual(StopButton.forceReady(since: start).symbol, "bolt.circle.fill")
        XCTAssertEqual(StopButton.stopped.symbol, "play.circle.fill")
    }

    // MARK: - «Не удалось остановить» → «Пересоздать»

    /// Отказ принудительной остановки — это не «остановлен» и не мёртвая
    /// кнопка: единственный выход, пересоздание, должен быть нажимаемым.
    func testFailedStopOffersRecreate() {
        let state = StopButton.failed(.stillRunning)
        XCTAssertEqual(state.title(at: start), .text("stop.title.recreate"))
        XCTAssertEqual(state.action, .recreate)
        XCTAssertTrue(state.isEnabled)
        XCTAssertEqual(state.symbol, "arrow.triangle.2.circlepath")
        // Карточка не смеет показывать контейнер остановленным: он мог остаться
        // работающим.
        XCTAssertTrue(state.isStopping)
    }

    /// Статус называет причину, а не просто «не удалось»: причина — то, по чему
    /// человек решает, жать ли «Пересоздать».
    func testFailedStatusNamesTheReason() {
        let refusal = StopRefusal.refused(command: "rm -f", status: 500)
        XCTAssertEqual(
            StopButton.failed(refusal).status(at: start),
            LocalizedMessage("stop.status.failed", .message(refusal.message))
        )
    }

    /// Подсказка «Пересоздать» обещает главное: папки с данными остаются.
    func testRecreateHintPromisesDataIsKept() {
        XCTAssertEqual(StopButton.failed(.engineNotAnswering).hint, .text("stop.hint.recreate"))
    }

    /// Время отказа не превращает его обратно в «принудительную»: причина
    /// остаётся на месте, пока её не уберут.
    func testFailureDoesNotAdvanceByItself() {
        let state = StopButton.failed(.stillRunning)
        XCTAssertEqual(state.advanced(at: at(600)), state)
    }
}
