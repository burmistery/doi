// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Proof for the bounded engine stop: `quit` → wait for the QEMU thread, but not
/// forever; after the timeout the thread is cancelled and the ports are released.
final class EngineStopTests: XCTestCase {
    func testStopIsBounded() {
        XCTAssertGreaterThanOrEqual(EngineStop.timeout, 15, "остановка обязана дождаться выхода потока")
        XCTAssertLessThanOrEqual(EngineStop.timeout, 20, "предел остановки — 15–20 с, как в shim.c")
        XCTAssertEqual(EngineStop.timeout, 20)
    }

    func testQMPWaitsUpToFiveSecondsWithRetries() {
        XCTAssertEqual(EngineStop.qmpConnectTimeout, 5)
        XCTAssertGreaterThanOrEqual(EngineStop.qmpConnectAttempts, 2, "одна секунда и один отказ — регресс")
        XCTAssertGreaterThanOrEqual(EngineStop.stopAttempts, 2)
        XCTAssertTrue(EngineStop.forceTerminatesThread)
    }

    func testTimeoutIsNamedHonestly() {
        // Ядро отдаёт ключ и предел; слова выбирает приложение.
        XCTAssertEqual(EngineStop.timeoutMessage(), .number("engine.stop.timeout", 20))
    }

    func testSecondEngineIsRefusedWhileFirstIsAlive() {
        // Второй QEMU занял бы те же порты монитора и hostfwd, а на занятом
        // порту QEMU вызывает exit() — приложение умерло бы вместо отказа.
        XCTAssertFalse(EngineStop.mayStartAnother(previousEngineRunning: true))
        XCTAssertTrue(EngineStop.mayStartAnother(previousEngineRunning: false))
    }

    func testRefusalOffersRetryAndNeverAsksToCloseTheApp() throws {
        let refusal = try XCTUnwrap(EngineStop.refusal(previousEngineRunning: true))
        // Отказ — одна строка каталога: причина и совет не склеиваются из двух
        // кусков, иначе перевод не смог бы поменять их порядок.
        XCTAssertEqual(refusal.key, "engine.stop.refusal")
        let text = refusal.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
        XCTAssertTrue(text.contains("не остановился"), text)
        XCTAssertTrue(text.contains("пробую ещё раз"), "отказ обещает автоповтор: \(text)")
        XCTAssertFalse(text.contains("закройте приложение"), "тупик запрещён: \(text)")
        XCTAssertNil(EngineStop.refusal(previousEngineRunning: false), "живого Docker нет — отказ не нужен")
    }
}
