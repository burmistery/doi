// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Proof for the bounded engine stop: `quit` → wait for the QEMU thread, but not
/// forever. An endless `pthread_join` occupied the engine queue, so after a dead
/// QMP neither stop nor a fresh boot could ever run (замер 13.12).
final class EngineStopTests: XCTestCase {
    func testStopIsBounded() {
        XCTAssertEqual(EngineStop.timeout, 5, "предел остановки — 5 с, как в shim.c")
    }

    func testTimeoutIsNamedHonestly() {
        // Ядро отдаёт ключ и предел; слова выбирает приложение.
        XCTAssertEqual(EngineStop.timeoutMessage(), .number("engine.stop.timeout", 5))
    }

    func testSecondEngineIsRefusedWhileFirstIsAlive() {
        // Второй QEMU занял бы те же порты монитора и hostfwd, а на занятом
        // порту QEMU вызывает exit() — приложение умерло бы вместо отказа.
        XCTAssertFalse(EngineStop.mayStartAnother(previousEngineRunning: true))
        XCTAssertTrue(EngineStop.mayStartAnother(previousEngineRunning: false))
    }

    func testRefusalTellsTheHumanWhatToDo() throws {
        let refusal = try XCTUnwrap(EngineStop.refusal(previousEngineRunning: true))
        // Отказ — одна строка каталога: причина и совет не склеиваются из двух
        // кусков, иначе перевод не смог бы поменять их порядок.
        XCTAssertEqual(refusal.key, "engine.stop.refusal")
        let text = refusal.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
        XCTAssertTrue(text.contains("не остановился"), text)
        XCTAssertTrue(text.contains("поток QEMU"), "отказ объясняет, что именно держит порты: \(text)")
        XCTAssertTrue(text.contains("закройте приложение"), text)
        XCTAssertNil(EngineStop.refusal(previousEngineRunning: false), "живого Docker нет — отказ не нужен")
    }
}
