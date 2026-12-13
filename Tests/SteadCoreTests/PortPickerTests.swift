// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Подбор порта: ближайший свободный, без похода к движку.
///
/// Отдельный тест на скорость — не украшение: владелец жаловался, что на порту
/// 80 приложение «слишком долго ищет свободные порты». Подбор обязан остаться
/// арифметикой в памяти — если кто-то снова вставит сюда запрос к демону, тест
/// на 10 000 прогонов это заметит.
final class PortPickerTests: XCTestCase {
    func testFreePreferredPortIsTakenAsIs() {
        XCTAssertEqual(PortPicker.nearestFree(preferred: 80, taken: []), 80)
    }

    func testBusyEightyySuggestsNeighbour() {
        // Занят 80 — сразу 81, а не «любой из пула 8000–9999».
        XCTAssertEqual(PortPicker.nearestFree(preferred: 80, taken: [80]), 81)
    }

    func testNeighbourAboveBusyGoesBelow() {
        XCTAssertEqual(PortPicker.nearestFree(preferred: 80, taken: [80, 81]), 79)
        XCTAssertEqual(PortPicker.nearestFree(preferred: 80, taken: [80, 81, 79]), 82)
    }

    func testRangeIsRespected() {
        let range = 8000...8010
        // preferred вне диапазона: начинаем с ближней границы, а не ищем снаружи.
        XCTAssertEqual(
            PortPicker.nearestFree(preferred: 79, taken: [], range: range),
            8000
        )
        XCTAssertEqual(
            PortPicker.nearestFree(preferred: 79, taken: [8000, 8001], range: range),
            8002
        )
        XCTAssertEqual(
            PortPicker.nearestFree(preferred: 20_000, taken: [], range: range),
            8010
        )
        // Верхняя граница: выше 8010 не уходим.
        XCTAssertEqual(
            PortPicker.nearestFree(preferred: 8010, taken: [8010], range: range),
            8009
        )
    }

    func testUpperBoundOfAllPorts() {
        XCTAssertEqual(PortPicker.nearestFree(preferred: 65_535, taken: [65_535]), 65_534)
    }

    func testFullyOccupiedRangeReturnsNil() {
        let taken = Set(500...510)
        XCTAssertNil(
            PortPicker.nearestFree(preferred: 505, taken: taken, range: 500...510)
        )
    }

    /// 10 000 подборов занятого порта должны уложиться в заметно меньше, чем
    /// один сетевой запрос к демону (он под TCI — сотни миллисекунд).
    ///
    /// Занятость как в жизни: несколько сервисов на соседних номерах и служебные
    /// порты гостя. «80» и весь блок 80–120 заняты — ближайший свободный 79,
    /// найденный сразу, а не перебором всего диапазона.
    func testPickingBusyPortTenThousandTimesIsInstant() {
        let taken = Set(Array(80...120) + Array(7990...8100))
        let started = ContinuousClock.now
        var last = 0
        for _ in 0..<10_000 {
            last = PortPicker.nearestFree(preferred: 80, taken: taken) ?? 0
        }
        let elapsed = ContinuousClock.now - started
        XCTAssertEqual(last, 79)
        XCTAssertLessThan(
            elapsed, .milliseconds(100),
            "10 000 подборов заняли \(elapsed) — подбор снова стал медленным"
        )
    }
}
