// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Правило «когда перестать ждать демона»: экран не должен крутить
/// «среда загружается · N с» неограниченно, а смерть движка — это отказ, а не
/// медленная загрузка.
final class BootWatchTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private let limits = BootWatch.Limits(stallLimit: 60, hardLimit: 180, absoluteLimit: 600)

    private func watch(started: Date? = nil) -> BootWatch {
        BootWatch(started: started ?? start, limits: limits)
    }

    /// Прогресс каждые 10 с: живая загрузка, сторож молчит.
    private func feed(_ watch: inout BootWatch, upTo seconds: Int, step: Int = 10) {
        var offset = 0
        while offset <= seconds {
            watch.observe(
                BootWatch.Sample(
                    engineAlive: true,
                    progress: BootWatch.Progress(consoleSize: UInt64(offset * 100 + 1))
                ),
                at: start.addingTimeInterval(Double(offset))
            )
            offset += step
        }
    }

    func testSecondsGrowWhileWaiting() {
        var watch = self.watch()
        for offset in [0.0, 5.0, 70.0] {
            // Прогресс есть: секунды растут, отказов нет.
            watch.observe(
                BootWatch.Sample(engineAlive: true, progress: .init(consoleSize: UInt64(offset * 10 + 1))),
                at: start.addingTimeInterval(offset)
            )
            XCTAssertEqual(watch.verdict(at: start.addingTimeInterval(offset)), .waiting(seconds: Int(offset)))
        }
    }

    func testStallIsNamedBeforeFailure() {
        // 45–60 с тишины — уже не «загружается»: баннер обязан сказать «нет ответа».
        var watch = self.watch()
        XCTAssertEqual(watch.verdict(at: start.addingTimeInterval(59)), .waiting(seconds: 59))
        XCTAssertEqual(watch.verdict(at: start.addingTimeInterval(60)), .stalled(seconds: 60, silent: 60))
        XCTAssertEqual(watch.verdict(at: start.addingTimeInterval(120)), .stalled(seconds: 120, silent: 120))
    }

    func testFailsAfterHardLimitWithoutProgress() {
        var watch = self.watch()
        guard case .failed(let failure) = watch.verdict(at: start.addingTimeInterval(180)) else {
            return XCTFail("три минуты без прогресса — это отказ")
        }
        guard case .progressTimeout(let seconds) = failure.kind else {
            return XCTFail("ожидался тайм-аут прогресса, получено \(failure.kind)")
        }
        XCTAssertEqual(seconds, 180)
        XCTAssertEqual(failure.message.key, "boot.failure.message")
        XCTAssertEqual(failure.advice.key, "boot.advice.restart", "совет говорит, что делать")
    }

    func testSlowButProgressingBootIsNotFailure() {
        var watch = self.watch()
        // Гость печатает строку каждые 50 с: медленно, но живёт.
        feed(&watch, upTo: 590, step: 50)
        XCTAssertEqual(watch.verdict(at: start.addingTimeInterval(590)), .waiting(seconds: 590))
    }

    func testEngineDeathFailsImmediately() {
        // Смерть процесса движка — отказ с первой же проверки, без ожидания
        // тайм-аута: именно это владелец видел как «висит и молчит».
        var watch = self.watch()
        feed(&watch, upTo: 20)
        guard case .failed(let failure) = watch.verdict(
            at: start.addingTimeInterval(23), engineAlive: false
        ) else {
            return XCTFail("мёртвый Docker — отказ")
        }
        guard case .engineExited = failure.kind else {
            return XCTFail("причина — завершение процесса, получено \(failure.kind)")
        }
    }

    func testExitCodeIsKeptAsDetail() {
        var watch = self.watch()
        guard case .failed(let failure) = watch.verdict(
            at: start.addingTimeInterval(5), engineAlive: false, exit: .code(1)
        ) else { return XCTFail("ожидался отказ") }
        XCTAssertEqual(failure.detail, "Docker завершился: код 1")
        XCTAssertEqual(failure.headline, LocalizedMessage("boot.failure.process.code", .number(1)), "код виден в заголовке")
    }

    func testDetectedFailureStopsWaiting() {
        var watch = self.watch()
        watch.detect(BootFailure(kind: .imageCorrupt("/Guest/guest.img"), detail: "магия 0000"))
        guard case .failed(let failure) = watch.verdict(at: start.addingTimeInterval(1)) else {
            return XCTFail("известная причина прекращает ожидание")
        }
        guard case .imageCorrupt = failure.kind else {
            return XCTFail("причина сохраняется, получено \(failure.kind)")
        }
    }

    func testEngineLogGrowthCountsAsProgress() {
        // Консоль молчит, но движок пишет в qemu.log: это прогресс.
        var watch = self.watch()
        watch.observe(BootWatch.Sample(engineAlive: true, progress: .init(engineLogSize: 100)), at: start)
        watch.observe(BootWatch.Sample(engineAlive: true, progress: .init(engineLogSize: 900)), at: start.addingTimeInterval(50))
        XCTAssertEqual(watch.verdict(at: start.addingTimeInterval(100)), .waiting(seconds: 100))
    }

    func testStageChangeCountsAsProgress() {
        var watch = self.watch()
        watch.observe(BootWatch.Sample(engineAlive: true, progress: .init(stage: 1)), at: start.addingTimeInterval(5))
        watch.observe(BootWatch.Sample(engineAlive: true, progress: .init(stage: 2)), at: start.addingTimeInterval(120))
        XCTAssertEqual(watch.verdict(at: start.addingTimeInterval(170)), .waiting(seconds: 170))
    }

    func testDockerAnswerCountsAsProgress() {
        var watch = self.watch()
        watch.observe(BootWatch.Sample(engineAlive: true, progress: .init(dockerAnswered: true)), at: start.addingTimeInterval(90))
        XCTAssertEqual(watch.verdict(at: start.addingTimeInterval(140)), .waiting(seconds: 140))
    }

    func testAbsoluteLimitStillEndsEndlessBoot() {
        var watch = self.watch()
        // Прогресс есть, но среда так и не готова: десять минут — предел.
        feed(&watch, upTo: 600, step: 30)
        guard case .failed(let failure) = watch.verdict(at: start.addingTimeInterval(600)) else {
            return XCTFail("предел всего ожидания действует")
        }
        guard case .tookTooLong = failure.kind else {
            return XCTFail("ожидалось «не стала готова», получено \(failure.kind)")
        }
    }

    func testSilenceIsMeasuredFromLastProgress() {
        var watch = self.watch()
        watch.observe(BootWatch.Sample(engineAlive: true, progress: .init(consoleSize: 500)), at: start.addingTimeInterval(40))
        XCTAssertEqual(watch.silence(at: start.addingTimeInterval(100)), 60)
        XCTAssertEqual(watch.silence(at: start.addingTimeInterval(220)), 180)
    }

    func testObserveReportsProgress() {
        var watch = self.watch()
        XCTAssertTrue(watch.observe(BootWatch.Sample(engineAlive: true, progress: .init(consoleSize: 512)), at: start))
        XCTAssertFalse(watch.observe(BootWatch.Sample(engineAlive: true, progress: .init(consoleSize: 512)), at: start.addingTimeInterval(15)))
        XCTAssertTrue(watch.observe(BootWatch.Sample(engineAlive: true, progress: .init(consoleSize: 700)), at: start.addingTimeInterval(30)))
    }

    func testDefaultLimitsAreHonestAgainstMeasuredBoot() {
        // Замеренная загрузка — 110–127 с. «Нет ответа» обязано наступать в
        // пределах 45–60 с тишины, отказ — не позже трёх минут без прогресса.
        let limits = BootWatch.Limits()
        XCTAssertGreaterThanOrEqual(limits.stallLimit, 45)
        XCTAssertLessThanOrEqual(limits.stallLimit, 60)
        XCTAssertLessThanOrEqual(limits.hardLimit, 180)
        XCTAssertGreaterThanOrEqual(limits.hardLimit, limits.stallLimit * 2)
        XCTAssertGreaterThan(limits.absoluteLimit, limits.hardLimit)
    }
}
