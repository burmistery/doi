// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Бюджет памяти: сколько гостю можно до jetsam, и шаг вниз для повтора.
final class MemoryBudgetTests: XCTestCase {
    func testFallbackBudgetLeavesHeadroomForQEMUAndSafety() {
        let budget = MemoryBudget.forDevice(totalRAMBytes: 8_000_000_000)
        XCTAssertEqual(budget.appLimitMB, 1536)
        XCTAssertEqual(budget.maxGuestMemoryMB, 768)
        XCTAssertEqual(budget.recommendedGuestMemoryMB, 768)
        XCTAssertTrue(budget.fits(guestMemoryMB: 768))
        XCTAssertFalse(budget.fits(guestMemoryMB: 1024), "1 ГБ не помещается: пик упирался в jetsam")
        XCTAssertLessThanOrEqual(
            768 + budget.hostReserveMB + budget.safetyMarginMB,
            budget.appLimitMB,
            "гость плюс резерв и запас обязаны укладываться в потолок"
        )
    }

    func testMeasuredLimitFromSystemIsUsed() {
        let budget = MemoryBudget.forDevice(
            totalRAMBytes: 8_000_000_000,
            appMemoryLimitBytes: 1_400_000_000
        )
        XCTAssertEqual(budget.appLimitMB, 1400)
        XCTAssertEqual(budget.maxGuestMemoryMB, 512, "1400 − 640 = 760 → шаг 256 вниз")
        XCTAssertTrue(budget.fits(guestMemoryMB: 512))
        XCTAssertFalse(budget.fits(guestMemoryMB: 768))
    }

    func testSixGigDeviceGetsSmallerGuestAndStillFits() {
        let budget = MemoryBudget.forDevice(totalRAMBytes: 6_000_000_000)
        XCTAssertEqual(budget.appLimitMB, 1200)
        XCTAssertEqual(budget.maxGuestMemoryMB, 512)
        XCTAssertTrue(budget.fits(guestMemoryMB: 512))
        XCTAssertFalse(budget.fits(guestMemoryMB: 768))
    }

    func testSteppingDownReachesMinimumThenStops() {
        let budget = MemoryBudget.forDevice(totalRAMBytes: 8_000_000_000)
        XCTAssertEqual(budget.nextSmallerGuestMemoryMB(from: 1024), 768)
        XCTAssertEqual(budget.nextSmallerGuestMemoryMB(from: 768), 512)
        XCTAssertNil(budget.nextSmallerGuestMemoryMB(from: 512), "меньше 512 некуда")
        XCTAssertFalse(budget.fits(guestMemoryMB: 256), "ниже минимума не запускаем")
    }

    func testSteppingDownFromUserChoiceUsesWorkingDefaultNotMaximum() {
        // Предел iOS 3456 МБ → максимум гостя 2816 МБ; после jetsam на 1536 МБ
        // следующая попытка идёт на рабочий дефолт 1024, а не к максимуму.
        let budget = MemoryBudget(appLimitMB: 3456)
        XCTAssertEqual(budget.maxGuestMemoryMB, 2816)
        XCTAssertEqual(budget.recommendedGuestMemoryMB, 1024)
        XCTAssertEqual(budget.nextSmallerGuestMemoryMB(from: 1536), 1024)
        XCTAssertEqual(budget.nextSmallerGuestMemoryMB(from: 1024), 768)
        XCTAssertEqual(
            budget.nextSmallerGuestMemoryMB(from: 2816),
            1024,
            "даже с максимума откат идёт к рабочему значению, а не на шаг от максимума"
        )
        XCTAssertLessThan(
            budget.nextSmallerGuestMemoryMB(from: 1536) ?? 2816,
            budget.maxGuestMemoryMB,
            "максимум при неудачном подъёме не выбирается"
        )
    }
}

/// Повтор после jetsam: один раз с меньшей RAM, затем честное сообщение.
final class BootRecoveryTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testNoMarkerMeansNormalStart() {
        let budget = MemoryBudget.forDevice(totalRAMBytes: 8_000_000_000)
        XCTAssertEqual(
            BootRecovery.decide(previous: nil, budget: budget),
            .none
        )
    }

    func testFirstAbortRetriesOnceWithSmallerMemory() {
        let budget = MemoryBudget.forDevice(totalRAMBytes: 8_000_000_000)
        let previous = BootAttempt(
            runID: 7,
            startedAt: t0,
            guestMemoryMB: 1024,
            peakMemoryMB: 1490,
            isRetry: false
        )
        XCTAssertEqual(
            BootRecovery.decide(previous: previous, budget: budget),
            .retry(previousMB: 1024, newMB: 768, peakMemoryMB: 1490)
        )
    }

    func testRetryAbortGivesUpInsteadOfLooping() {
        let budget = MemoryBudget.forDevice(totalRAMBytes: 8_000_000_000)
        let previous = BootAttempt(
            runID: 8,
            startedAt: t0,
            guestMemoryMB: 768,
            peakMemoryMB: 1512,
            isRetry: true
        )
        XCTAssertEqual(
            BootRecovery.decide(previous: previous, budget: budget),
            .giveUp(peakMemoryMB: 1512, guestMB: 768)
        )
    }

    func testAbortAtMinimumGuestGivesUpImmediately() {
        let budget = MemoryBudget.forDevice(totalRAMBytes: 8_000_000_000)
        let previous = BootAttempt(
            runID: 9,
            startedAt: t0,
            guestMemoryMB: 512,
            peakMemoryMB: 1400,
            isRetry: false
        )
        XCTAssertEqual(
            BootRecovery.decide(previous: previous, budget: budget),
            .giveUp(peakMemoryMB: 1400, guestMB: 512)
        )
    }

    func testRetryAfter1536JetsamGoesDownTo1024ThenStopsAfterSecondFailure() {
        let budget = MemoryBudget(appLimitMB: 3456)
        // Первая попытка на 1536 убита jetsam: следующая — меньше, 1024, а не
        // возврат к максимуму 2816.
        let first = BootAttempt(
            runID: 11,
            startedAt: t0,
            guestMemoryMB: 1536,
            peakMemoryMB: 1873,
            isRetry: false
        )
        let firstDecision = BootRecovery.decide(previous: first, budget: budget)
        XCTAssertEqual(
            firstDecision,
            .retry(previousMB: 1536, newMB: 1024, peakMemoryMB: 1873)
        )
        // Вторая попытка (уже повтор) тоже убита: остановка, не более двух
        // попыток на запуск.
        var second = first
        second.guestMemoryMB = 1024
        second.isRetry = true
        let secondDecision = BootRecovery.decide(previous: second, budget: budget)
        XCTAssertEqual(
            secondDecision,
            .giveUp(peakMemoryMB: 1873, guestMB: 1024),
            "после двух неудач — остановка без третьего цикла"
        )
    }

    /// Сообщения «с N МБ память не поднялась… уменьшил до M» больше нет в
    /// интерфейсе: память фиксированная (2048 МБ), уменьшение RAM — только
    /// журнальная строка `journal.boot.aborted.*`.
    func testMemoryReductionMessagesAreAbsentFromUserCatalogAndApp() throws {
        let catalog = StringsCatalog.bundled()
        for key in [
            "boot.memory.reduced",
            "boot.memory.giveup",
            "boot.advice.reduce.memory",
        ] {
            XCTAssertNil(catalog.entries[key], "пользовательская строка про подбор памяти вернулась: \(key)")
        }
        for key in catalog.keys {
            let ru = catalog.translation(key, language: "ru") ?? ""
            XCTAssertFalse(
                ru.contains("Уменьшил до"),
                "каталог снова предлагает уменьшить память: \(key)"
            )
        }
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // SteadCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // корень пакета
        let appSources = root.appendingPathComponent("App/Sources/Stead")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: appSources, includingPropertiesForKeys: nil))
        while let url = files.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let source = try String(contentsOf: url, encoding: .utf8)
            for key in [
                "boot.memory.reduced",
                "boot.memory.giveup",
                "boot.advice.reduce.memory",
                "resources.memory.proposal",
                "resources.pending.memory",
                "resources.rollback",
            ] {
                XCTAssertFalse(
                    source.contains("\"\(key)\""),
                    "\(url.lastPathComponent) снова показывает сообщение про подбор памяти: \(key)"
                )
            }
        }
    }

    func testRetryNeverExceedsBudgetMaximum() {
        // Предел устройства 1400 МБ → максимум гостя 512: повтор с 1024 идёт
        // сразу на 512, а не на 768, который не влезает.
        let budget = MemoryBudget.forDevice(
            totalRAMBytes: 8_000_000_000,
            appMemoryLimitBytes: 1_400_000_000
        )
        let previous = BootAttempt(
            runID: 10,
            startedAt: t0,
            guestMemoryMB: 1024,
            peakMemoryMB: 1390
        )
        XCTAssertEqual(
            BootRecovery.decide(previous: previous, budget: budget),
            .retry(previousMB: 1024, newMB: 512, peakMemoryMB: 1390)
        )
    }

    func testMarkerSurvivesProcessDeathWithPeakAndRetryFlag() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("boot-attempt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = BootAttemptStore(fileURL: directory.appendingPathComponent("boot-attempt.json"))

        var attempt = BootAttempt(runID: 5, startedAt: t0, guestMemoryMB: 768, isRetry: true)
        attempt.record(footprintMB: 1200)
        attempt.record(footprintMB: 900)
        XCTAssertEqual(attempt.peakMemoryMB, 1200, "пик не уменьшается от последующего замера")
        XCTAssertEqual(attempt.currentMemoryMB, 900)
        store.save(attempt)

        let loaded = store.load()
        XCTAssertEqual(loaded, attempt)
        store.clear()
        XCTAssertNil(store.load())
    }

    func testMemoryProfileRecordsPeakAndLinearGrowth() {
        var profile = MemoryProfile()
        for index in 0..<6 {
            profile.record(1000 + index * 10, at: t0.addingTimeInterval(Double(index) * 10))
        }
        XCTAssertEqual(profile.peakMB, 1050)
        XCTAssertEqual(profile.firstMB, 1000)
        XCTAssertEqual(profile.lastMB, 1050)
        let growth = profile.growthMBPerMinute() ?? .nan
        XCTAssertEqual(growth, 48, accuracy: 0.1, "40 МБ за 50 с — это 48 МБ/мин")
    }

    func testMemoryProfileFlatRunShowsNoGrowth() {
        var profile = MemoryProfile()
        for index in 0..<10 {
            profile.record(1200, at: t0.addingTimeInterval(Double(index) * 5))
        }
        XCTAssertEqual(profile.growthMBPerMinute() ?? .nan, 0, accuracy: 0.001)
    }

    func testMemoryProfileIsBounded() {
        var profile = MemoryProfile()
        for index in 0..<1000 {
            profile.record(1000 + index % 5, at: t0.addingTimeInterval(Double(index)))
        }
        XCTAssertEqual(profile.samples.count, MemoryProfile.sampleLimit)
        XCTAssertLessThanOrEqual(profile.peakMB, 1004)
    }
}
