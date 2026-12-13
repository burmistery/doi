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
        XCTAssertEqual(EngineStop.timeoutMessage(), "Docker не остановился (таймаут 5 с)")
    }

    func testSecondEngineIsRefusedWhileFirstIsAlive() {
        // Второй QEMU занял бы те же порты монитора и hostfwd, а на занятом
        // порту QEMU вызывает exit() — приложение умерло бы вместо отказа.
        XCTAssertFalse(EngineStop.mayStartAnother(previousEngineRunning: true))
        XCTAssertTrue(EngineStop.mayStartAnother(previousEngineRunning: false))
    }

    func testRefusalTellsTheHumanWhatToDo() throws {
        let refusal = try XCTUnwrap(EngineStop.refusal(previousEngineRunning: true))
        XCTAssertTrue(refusal.contains("не остановился"), refusal)
        XCTAssertTrue(refusal.contains("Закройте приложение") || refusal.contains("закройте приложение"), refusal)
        XCTAssertNil(EngineStop.refusal(previousEngineRunning: false), "живого движка нет — отказ не нужен")
    }
}
