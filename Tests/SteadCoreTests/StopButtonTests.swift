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
        XCTAssertEqual(StopButton.stop.title(at: start), "Остановить")
        XCTAssertEqual(StopButton.stop.action, .stop)
        XCTAssertTrue(StopButton.stop.isEnabled)
    }

    func testStoppedTitleOffersStart() {
        XCTAssertEqual(StopButton.stopped.title(at: start), "Запустить")
        XCTAssertEqual(StopButton.stopped.action, .start)
        XCTAssertTrue(StopButton.stopped.isEnabled)
    }

    func testStoppingTitleCountsSeconds() {
        let state = StopButton.stopping(since: start)
        XCTAssertEqual(state.title(at: at(0)), "Останавливается… 0 с")
        XCTAssertEqual(state.title(at: at(7)), "Останавливается… 7 с")
        // Неполная секунда не округляется вверх: цифра не опережает время.
        XCTAssertEqual(state.title(at: at(7.9)), "Останавливается… 7 с")
    }

    func testForceTitleIsOneButtonLabel() {
        XCTAssertEqual(StopButton.forceReady(since: start).title(at: at(10)), "Остановить принудительно")
        XCTAssertEqual(StopButton.forceReady(since: start).action, .force)
    }

    func testForcingTitleSaysWhatIsHappening() {
        XCTAssertEqual(StopButton.forcing.title(at: at(11)), "Останавливается принудительно…")
        XCTAssertEqual(StopButton.forcing.status(at: at(11)), "Останавливается принудительно…")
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
        XCTAssertEqual(later.title(at: at(10)), "Остановить принудительно")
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
        XCTAssertEqual(hint, "данные внутри могут не сохраниться")
    }

    func testSoftAndIdleStepsHaveNoWarning() {
        XCTAssertNil(StopButton.stop.hint)
        XCTAssertNil(StopButton.stopping(since: start).hint)
        XCTAssertNil(StopButton.stopped.hint)
    }

    func testStatusExplainsSoftAttempt() {
        // Строка статуса не обещает SIGKILL раньше времени: он появится только
        // в подписи кнопки, когда человек сам решит добить.
        XCTAssertEqual(StopButton.stopping(since: start).status(at: at(3)), "ждём завершения")
        XCTAssertEqual(StopButton.forceReady(since: start).status(at: at(10)), "не остановился за 10 с")
        XCTAssertNil(StopButton.stop.status(at: start))
        XCTAssertNil(StopButton.stopped.status(at: start))
    }

    func testSymbolsDifferBetweenSoftAndForce() {
        XCTAssertEqual(StopButton.stop.symbol, "stop.circle.fill")
        XCTAssertEqual(StopButton.forceReady(since: start).symbol, "bolt.circle.fill")
        XCTAssertEqual(StopButton.stopped.symbol, "play.circle.fill")
    }
}
