// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Правило «когда перестать ждать демона»: экран не должен крутить
/// «среда загружается · N с» неограниченно.
final class BootWatchTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private let limits = BootWatch.Limits(hardLimit: 900, silenceLimit: 600)

    private func watch(started: Date? = nil) -> BootWatch {
        BootWatch(started: started ?? start, limits: limits)
    }

    func testSecondsGrowWhileWaiting() {
        let times = [0.0, 5.0, 70.0]
        for offset in times {
            let verdict = watch().verdict(at: start.addingTimeInterval(offset))
            XCTAssertEqual(verdict, .waiting(seconds: Int(offset)))
        }
    }

    func testFailsAtHardLimit() {
        let verdict = watch().verdict(at: start.addingTimeInterval(900))
        guard case .failed(let reason) = verdict else {
            return XCTFail("ожидалось «не поднялась», получено \(verdict)")
        }
        XCTAssertTrue(reason.contains("Docker"), "причина объясняет, чего ждали: \(reason)")
    }

    func testStillWaitingOneSecondBeforeHardLimit() {
        XCTAssertEqual(watch().verdict(at: start.addingTimeInterval(899)), .waiting(seconds: 899))
    }

    func testFailsWhenGuestGoesSilent() {
        var watch = self.watch()
        // Гость печатал в консоль и замолчал на 600 с.
        watch.observeConsole(size: 4_096, at: start.addingTimeInterval(30))
        XCTAssertEqual(
            watch.verdict(at: start.addingTimeInterval(629)),
            .waiting(seconds: 629)
        )
        let verdict = watch.verdict(at: start.addingTimeInterval(630))
        guard case .failed(let reason) = verdict else {
            return XCTFail("ожидалось «не поднялась», получено \(verdict)")
        }
        XCTAssertTrue(reason.contains("консоль"), "причина называет молчание гостя: \(reason)")
    }

    func testConsoleGrowthResetsSilence() {
        var watch = self.watch()
        watch.observeConsole(size: 100, at: start.addingTimeInterval(10))
        // Каждые 300 с гость печатает строку — загрузка идёт, ждём дальше.
        watch.observeConsole(size: 200, at: start.addingTimeInterval(310))
        XCTAssertEqual(watch.verdict(at: start.addingTimeInterval(600)), .waiting(seconds: 600))
        watch.observeConsole(size: 300, at: start.addingTimeInterval(610))
        XCTAssertEqual(watch.verdict(at: start.addingTimeInterval(899)), .waiting(seconds: 899))
    }

    func testEmptyConsoleCountsAsSilence() {
        var watch = self.watch()
        watch.observeConsole(size: 0, at: start.addingTimeInterval(5))
        guard case .failed = watch.verdict(at: start.addingTimeInterval(605)) else {
            return XCTFail("пустая консоль 600 с — загрузка встала")
        }
    }

    func testMissingConsoleDoesNotFailEarly() {
        // Консоли нет вовсе: о молчании судить не по чему, остаётся предел.
        var watch = self.watch()
        watch.observeConsole(size: nil, at: start.addingTimeInterval(5))
        XCTAssertEqual(watch.verdict(at: start.addingTimeInterval(880)), .waiting(seconds: 880))
        guard case .failed = watch.verdict(at: start.addingTimeInterval(900)) else {
            return XCTFail("жёсткий предел действует и без консоли")
        }
    }

    func testObserveConsoleReportsChange() {
        var watch = self.watch()
        XCTAssertTrue(watch.observeConsole(size: 512, at: start), "первая строка — это прогресс")
        XCTAssertFalse(watch.observeConsole(size: 512, at: start.addingTimeInterval(15)))
        XCTAssertTrue(watch.observeConsole(size: 700, at: start.addingTimeInterval(30)))
    }

    func testDefaultLimitsAreGenerousAgainstMeasuredBoot() {
        // Замеренная загрузка — 110–127 с: предел по умолчанию обязан быть
        // в разы больше, иначе честный прогон начнёт падать с ложной ошибкой.
        let limits = BootWatch.Limits()
        XCTAssertGreaterThanOrEqual(limits.hardLimit, 600)
        XCTAssertGreaterThanOrEqual(limits.silenceLimit, 127 * 3)
    }
}
