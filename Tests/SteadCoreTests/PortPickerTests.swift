// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Подбор порта на телефоне: правило владельца — ниже 1024 не выдаём вовсе,
/// занятый номер получает следующий свободный.
///
/// Отдельный тест на скорость — не украшение: владелец жаловался, что на порту
/// 80 приложение «слишком долго ищет свободные порты». Подбор обязан остаться
/// арифметикой в памяти — если кто-то снова вставит сюда запрос к демону, тест
/// на 10 000 прогонов это заметит.
final class PortPickerTests: XCTestCase {
    /// «80» — это порт внутри контейнера, а не адрес на телефоне: ниже 1024
    /// сервису порт не достаётся, подбор начинается с 1024.
    func testPortBelowFloorStartsAtFloor() {
        XCTAssertEqual(PortPicker.devicePort(preferred: 80, taken: []), 1024)
        XCTAssertEqual(PortPicker.devicePort(preferred: 1, taken: []), 1024)
        XCTAssertEqual(PortPicker.devicePort(preferred: 1023, taken: []), 1024)
    }

    /// 1024 занят — берём следующий, а не сползаем обратно под порог.
    func testPortBelowFloorSkipsBusyFloor() {
        XCTAssertEqual(PortPicker.devicePort(preferred: 80, taken: [1024]), 1025)
        XCTAssertEqual(PortPicker.devicePort(preferred: 80, taken: [1024, 1025, 1026]), 1027)
    }

    /// Порог — граница включительно: 1024 разрешён.
    func testFloorItselfIsAllowed() {
        XCTAssertEqual(PortPicker.devicePort(preferred: 1024, taken: []), 1024)
    }

    /// Ввод выше порога и свободный — уважаем, ничего не подменяем.
    func testFreePortAboveFloorIsKept() {
        XCTAssertEqual(PortPicker.devicePort(preferred: 8080, taken: []), 8080)
        XCTAssertEqual(PortPicker.devicePort(preferred: 65_535, taken: []), 65_535)
    }

    /// Занятый выше порога — ровно следующий, а не «ближайший»: вниз не уходим.
    func testBusyPortAboveFloorGoesUp() {
        XCTAssertEqual(PortPicker.devicePort(preferred: 8080, taken: [8080]), 8081)
        XCTAssertEqual(PortPicker.devicePort(preferred: 8080, taken: [8080, 8081]), 8082)
        // 8079 свободен, но ниже — его не берём.
        XCTAssertEqual(PortPicker.devicePort(preferred: 8080, taken: [8080, 8081, 8079]), 8082)
    }

    /// Два сервиса, оба хотят 80 (it-tools и nginx): первый получает 1024,
    /// второй — следующий свободный.
    func testTwoServicesWantingEightyGetDifferentPorts() {
        let first = PortPicker.devicePort(preferred: 80, taken: [])
        XCTAssertEqual(first, 1024)
        let second = PortPicker.devicePort(preferred: 80, taken: [first!])
        XCTAssertEqual(second, 1025)
    }

    /// Занято процессом приложения, а не контейнером: hostfwd Docker API и
    /// QMP-монитор движка — такие порты сервису тоже не отдаём.
    func testPortHeldByAppProcessIsNotGivenOut() {
        XCTAssertTrue(PortPicker.appReservedPorts.contains(23_750))
        XCTAssertEqual(
            PortPicker.devicePort(preferred: 23_750, taken: PortPicker.appReservedPorts),
            23_752
        )
        XCTAssertEqual(
            PortPicker.devicePort(preferred: 2375, taken: PortPicker.appReservedPorts),
            2376
        )
    }

    /// Весь отрезок рядом занят — честный отказ, а не вечный поиск.
    func testProbeSpanGivesUp() {
        let taken = Set(8080...(8080 + PortPicker.probeSpan))
        XCTAssertNil(PortPicker.devicePort(preferred: 8080, taken: taken))
    }

    /// Самая верхняя граница диапазона: выше некуда.
    func testUpperBound() {
        XCTAssertNil(PortPicker.devicePort(preferred: 65_535, taken: [65_535]))
        XCTAssertNil(PortPicker.devicePort(preferred: 80, taken: Set(1024...65_535)))
    }

    /// Занятость собирается одним множеством: контейнеры, наши сервисы (кроме
    /// своего) и порты самого приложения.
    func testOccupiedUnionsContainersServicesAndApp() {
        let containers = [
            ContainerSummary(id: "a", names: ["/a"], image: "x", state: .running, publicPorts: [1024]),
            ContainerSummary(id: "b", names: ["/b"], image: "x", state: .running, publicPorts: [8080]),
        ]
        let used = PortPicker.occupied(
            containers: containers,
            services: ["mine": 9000, "other": 9001],
            ignoring: "mine"
        )
        XCTAssertTrue(used.contains(1024))
        XCTAssertTrue(used.contains(8080))
        XCTAssertTrue(used.contains(9001))
        // Свой порт не занят: сервис перезапускают на том же номере.
        XCTAssertFalse(used.contains(9000))
        // Порты, которые держит само приложение, тоже заняты.
        XCTAssertTrue(used.isSuperset(of: PortPicker.appReservedPorts))
    }

    /// Итоговый выбор: правило выше, а если рядом всё занято — далёкий порт из
    /// пула, но всё равно не ниже 1024.
    func testChooseFallsBackAboveFloor() {
        let busy = Array(8080...(8080 + PortPicker.probeSpan))
        let containers = [ContainerSummary(
            id: "a",
            names: ["/a"],
            image: "x",
            state: .running,
            publicPorts: busy
        )]
        let port = PortPicker.choose(preferred: 8080, containers: containers, services: [:])
        XCTAssertGreaterThanOrEqual(port, PortPicker.deviceFloor)
        XCTAssertFalse(busy.contains(port))
    }

    /// Ни один сервис не получает порт ниже 1024 — на любом вводе.
    func testNothingBelowFloorEver() {
        let taken = Set(1...2000)
        for preferred in [1, 22, 80, 443, 1000, 1023, 1024, 2000, 8080, 65_535] {
            let port = PortPicker.devicePort(preferred: preferred, taken: taken)
            XCTAssertGreaterThanOrEqual(port ?? Int.max, PortPicker.deviceFloor)
            XCTAssertFalse(taken.contains(port ?? -1))
        }
    }

    /// 10 000 подборов занятого порта должны уложиться в заметно меньше, чем
    /// один сетевой запрос к демону (он под TCI — сотни миллисекунд).
    ///
    /// Занятость как в жизни: несколько сервисов на соседних номерах и служебные
    /// порты гостя. «80» и весь блок 1024–1124 заняты — ближайший свободный 1125
    /// находится десятком сравнений, а не перебором всего диапазона.
    func testPickingBusyPortTenThousandTimesIsInstant() {
        let taken = Set(Array(80...120) + Array(1024...1124))
        let started = ContinuousClock.now
        var last = 0
        for _ in 0..<10_000 {
            last = PortPicker.devicePort(preferred: 80, taken: taken) ?? 0
        }
        let elapsed = ContinuousClock.now - started
        XCTAssertEqual(last, 1125)
        XCTAssertLessThan(
            elapsed, .milliseconds(100),
            "10 000 подборов заняли \(elapsed) — подбор снова стал медленным"
        )
    }

    /// Боевой вход формы — `occupied` + выбор по снимку контейнеров: 10 000
    /// подборов с двадцатью работающими контейнерами должны уложиться в секунду,
    /// то есть один ответ — не больше 100 мкс. Требование «меньше 100 мс на ввод
    /// порта» здесь превышено в тысячу раз по запасу: одна строка не должна
    /// стоить как сетевой раунд-трип.
    func testFormEntryPicksInMicroseconds() {
        let containers = (0..<20).map { index in
            ContainerSummary(
                id: "c\(index)",
                names: ["/c\(index)"],
                image: "x",
                state: .running,
                publicPorts: [1024 + index * 7]
            )
        }
        let services = Dictionary(uniqueKeysWithValues: (0..<10).map { ("s\($0)", 9000 + $0) })
        let started = ContinuousClock.now
        var last = 0
        for _ in 0..<10_000 {
            last = PortPicker.choose(preferred: 80, containers: containers, services: services)
        }
        let elapsed = ContinuousClock.now - started
        // 1024 занят первым контейнером — значит 1025, и это не ниже порога.
        XCTAssertEqual(last, 1025)
        XCTAssertLessThan(
            elapsed, .seconds(1),
            "10 000 подборов через боевой вход заняли \(elapsed) — это сотни микросекунд на ответ"
        )
        // И прямой замер приёмки: один ответ формы — меньше 100 мс.
        let single = ContinuousClock.now
        _ = PortPicker.choose(preferred: 8080, containers: containers, services: services)
        XCTAssertLessThan(ContinuousClock.now - single, .milliseconds(100))
    }
}
