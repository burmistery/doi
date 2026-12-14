// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Прогресс должен отвечать не только «сколько», но и «когда конец»
/// (`t_6d0e7bb4`). Скорость и остаток считаются по отсчётам байтов и времени:
/// отсюда проверки арифметики, а не экрана.
final class TransferMeterTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)
    private let megabyte: Int64 = 1_048_576

    /// Один отсчёт — это ещё не скорость: цифра по двум миллисекундам врёт.
    func testSingleSampleHasNoEstimate() {
        let meter = TransferMeter()
        let estimate = meter.sample(bytes: 512, total: 4096, at: base)
        XCTAssertEqual(estimate, .unknown)
    }

    /// Два отсчёта с известным промежутком: скорость — деление, остаток — из
    /// общего объёма манифеста.
    func testRateAndRemainingFromKnownSpan() {
        let meter = TransferMeter()
        meter.sample(bytes: 0, total: 4 * megabyte, at: base)
        let estimate = meter.sample(bytes: megabyte, total: 4 * megabyte, at: base.addingTimeInterval(1))

        XCTAssertEqual(estimate.bytesPerSecond, Double(megabyte), accuracy: 1)
        // Осталось три мегабайта при мегабайте в секунду — три секунды.
        XCTAssertEqual(estimate.secondsRemaining, 3)
    }

    /// Остаток округляется вверх: «~1 с» на 0.2 с остатка — обещание, которого
    /// не будет, а «~2 с» честно покрывает.
    func testRemainingRoundsUp() {
        let meter = TransferMeter()
        meter.sample(bytes: 0, total: 10 * megabyte, at: base)
        // 5 МБ за 3 с → 1.67 МБ/с, осталось 5 МБ → 3 с ровно.
        var estimate = meter.sample(bytes: 5 * megabyte, total: 10 * megabyte, at: base.addingTimeInterval(3))
        XCTAssertEqual(estimate.secondsRemaining, 3)

        let second = TransferMeter()
        second.sample(bytes: 0, total: 1000, at: base)
        // 100 Б за 3 с = 33.3 Б/с, остаток 900 Б → 27 с (27.0 ровно).
        estimate = second.sample(bytes: 100, total: 1000, at: base.addingTimeInterval(3))
        XCTAssertEqual(estimate.secondsRemaining, 27)

        let third = TransferMeter()
        third.sample(bytes: 0, total: 1000, at: base)
        // 10 Б за 10 с = 1 Б/с, остаток 990 → 990 с.
        estimate = third.sample(bytes: 10, total: 1000, at: base.addingTimeInterval(10))
        XCTAssertEqual(estimate.secondsRemaining, 990)
    }

    /// Данные не идут вовсе: скорость нулевая, остатка нет. Интерфейс в этом
    /// случае говорит «нет данных, ждём», а не «осталось 3 с» третий раз подряд.
    func testSilenceGivesNoEstimate() {
        let meter = TransferMeter()
        meter.sample(bytes: 1000, total: 10_000, at: base)
        let estimate = meter.sample(bytes: 1000, total: 10_000, at: base.addingTimeInterval(5))
        XCTAssertEqual(estimate, .unknown)
    }

    /// Байты пошли назад — это продолжение с другого места (или новая попытка).
    /// Окно начинается заново, скорость остаётся положительной.
    func testBytesGoingBackStartsNewScale() {
        let meter = TransferMeter()
        meter.sample(bytes: 0, total: 4 * megabyte, at: base)
        meter.sample(bytes: 3 * megabyte, total: 4 * megabyte, at: base.addingTimeInterval(1))

        let restarted = meter.sample(bytes: 1024, total: 4 * megabyte, at: base.addingTimeInterval(2))
        XCTAssertEqual(restarted, .unknown, "по одному отсчёту новой шкалы скорости не бывает")

        let estimate = meter.sample(bytes: 1024 + megabyte, total: 4 * megabyte, at: base.addingTimeInterval(3))
        XCTAssertEqual(estimate.bytesPerSecond, Double(megabyte), accuracy: 1)
        XCTAssertGreaterThan(estimate.bytesPerSecond, 0)
    }

    /// Окно короткое: старая медленная часть не тянет оценку вниз. Десять
    /// секунд по 100 КБ/с, потом десять — по 10 МБ/с. Скорость должна быть
    /// близка к последней, а не к средней за всё время.
    func testWindowForgetsOldSlowPart() {
        let meter = TransferMeter()
        var bytes: Int64 = 0
        let total = 400 * megabyte
        for second in 0...20 {
            let estimate = meter.sample(bytes: bytes, total: total, at: base.addingTimeInterval(Double(second)))
            if second == 20 {
                XCTAssertGreaterThan(estimate.bytesPerSecond, 8_000_000, "скорость должна отражать последнее окно")
                XCTAssertLessThan(estimate.bytesPerSecond, 12_000_000)
                XCTAssertNotNil(estimate.secondsRemaining)
            }
            bytes += second < 10 ? 100_000 : 10 * megabyte
        }
    }

    /// Скачали всё — остатка нет, и это не «неизвестно».
    func testReachingTotalGivesZeroRemaining() {
        let meter = TransferMeter()
        meter.sample(bytes: 0, total: megabyte, at: base)
        let estimate = meter.sample(bytes: megabyte, total: megabyte, at: base.addingTimeInterval(1))
        XCTAssertEqual(estimate.secondsRemaining, 0)
        XCTAssertEqual(estimate.bytesPerSecond, Double(megabyte), accuracy: 1)
    }

    /// Троттлинг: смену фазы пропускаем всегда, байты — не чаще пяти раз в
    /// секунду. Иначе 400-мегабайтный образ даёт тысячи обновлений экрана.
    func testThrottleKeepsPhaseChangesAndLimitsBytes() {
        let throttle = ProgressThrottle()
        XCTAssertTrue(throttle.shouldEmit(.downloading, at: base))
        XCTAssertFalse(throttle.shouldEmit(.downloading, at: base.addingTimeInterval(0.05)))
        XCTAssertFalse(throttle.shouldEmit(.downloading, at: base.addingTimeInterval(0.19)))
        XCTAssertTrue(throttle.shouldEmit(.downloading, at: base.addingTimeInterval(0.2)))
        // Новая фаза проходит сразу, даже если интервал не истёк.
        XCTAssertTrue(throttle.shouldEmit(.verifying, at: base.addingTimeInterval(0.21)))
        XCTAssertTrue(throttle.shouldEmit(.registering, at: base.addingTimeInterval(0.22)))
    }
}
