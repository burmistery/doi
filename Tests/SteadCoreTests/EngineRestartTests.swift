// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// «Перезапустить среду» ведёт двумя путями: живой движок перезагружается
/// горячо, завершившийся — запускается заново после выгрузки библиотеки.
/// Разница не косметическая: второй `qemu_init` в том же образе библиотеки зовёт
/// `abort()` (крэши 13.12 12:26 и 12:29), и ошибка в выборе пути стоит приложения.
final class EngineRestartTests: XCTestCase {
    func testLivingEngineIsResetNotRestarted() {
        XCTAssertEqual(EngineRestart.plan(alive: true), .resetGuest)
    }

    func testDeadEngineStartsCold() {
        XCTAssertEqual(EngineRestart.plan(alive: false), .coldStart)
    }

    func testEngineThatNeverStartedStartsCold() {
        // `nil` — движок ещё не запускали: qemu_init в этом процессе не звался,
        // выгружать нечего, запуск обычный.
        XCTAssertEqual(EngineRestart.plan(alive: nil), .coldStart)
    }

    func testJournalLineNamesThePath() {
        XCTAssertEqual(
            EngineRestart.journalLine(for: .resetGuest),
            "перезапуск: гость перезагружен (system_reset)"
        )
        XCTAssertEqual(
            EngineRestart.journalLine(for: .coldStart),
            "перезапуск: движок запускается заново"
        )
    }

    /// Строка журнала попадает в разбор прогона: по ней видно, каким путём пошёл
    /// перезапуск. Пустой она быть не имеет права ни на одном пути.
    func testEveryPlanHasJournalLine() {
        for plan in [EngineRestart.Plan.resetGuest, .coldStart] {
            XCTAssertFalse(EngineRestart.journalLine(for: plan).isEmpty)
        }
    }
}
