// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Proof for the background-pause rule: the guest has to stop on `.inactive`,
/// before iOS starts the background snapshot that the watchdog killed the app
/// over, and pausing must never unload a guest the user only peeked away from.
final class SceneParkTests: XCTestCase {
    private func action(
        _ phase: ScenePark.Phase,
        _ guest: EngineState,
        _ parked: ScenePark.Park = .none,
        critical: Bool = false
    ) -> ScenePark.Action {
        ScenePark.action(phase: phase, guest: guest, parked: parked, critical: critical)
    }

    func testInactiveParksRunningGuestWithoutUnloading() {
        XCTAssertEqual(action(.inactive, .ready), .pause(unloadIfItFails: false))
    }

    func testInactiveDoesNotPauseBootingGuest() {
        // Запуск #118: пауза на `.booting` (12:02:37) дала второй
        // `OpenRC is starting up` сразу после возврата — гость перезапустился,
        // а не продолжился. Поэтому загрузку не ставим на паузу вовсе.
        XCTAssertEqual(action(.inactive, .booting), .none)
        XCTAssertEqual(action(.inactive, .preparing), .none)
    }

    func testBackgroundDefersPauseForBootingGuest() {
        // Запуск #4 (14,12): уход в фон в `.booting` отдавал `.none`, гость
        // оставался без CPU и ловил soft lockup на 393 с. Пауза ждёт готовности.
        XCTAssertEqual(action(.background, .booting), .deferPause)
        XCTAssertEqual(action(.background, .preparing), .deferPause)
    }

    func testInactiveLeavesColdGuestAlone() {
        XCTAssertEqual(action(.inactive, .stopped), .none)
        XCTAssertEqual(action(.inactive, .failed), .none)
        XCTAssertEqual(action(.inactive, .paused), .none)
    }

    func testInactiveDoesNotInterruptBootInProgress() {
        // `host.start` ждёт готовности гостя: пауза здесь — ложная ошибка старта.
        XCTAssertEqual(action(.inactive, .preparing), .none)
    }

    func testBackgroundParksAndMayUnloadWhenPauseFails() {
        XCTAssertEqual(action(.background, .ready), .pause(unloadIfItFails: true))
    }

    func testBackgroundKeepsExistingPark() {
        XCTAssertEqual(action(.background, .ready, .paused), .none)
        XCTAssertEqual(action(.background, .stopped, .unloaded), .none)
    }

    func testReturnResumesPausedGuestAndRestartsUnloadedOne() {
        XCTAssertEqual(action(.active, .paused, .paused), .resume)
        XCTAssertEqual(action(.active, .stopped, .unloaded), .restart)
    }

    func testReturnWithoutParkAsksNothing() {
        XCTAssertEqual(action(.active, .ready), .none)
    }

    // MARK: - Критические секции

    func testPauseIsDeferredDuringCriticalSection() {
        XCTAssertEqual(action(.inactive, .ready, critical: true), .deferPause)
        XCTAssertEqual(action(.background, .ready, critical: true), .deferPause)
    }

    func testCriticalSectionDoesNotBlockResumeOrRestart() {
        XCTAssertEqual(action(.active, .paused, .paused, critical: true), .resume)
        XCTAssertEqual(action(.active, .stopped, .unloaded, critical: true), .restart)
    }
}
