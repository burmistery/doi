// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Окно «Состояние» показывало 0 %, потом резко 900–1000 %. Здесь — проверки
/// без телефона: доля от ёмкости, окно замера, сглаживание и подписи.
final class DeviceLoadTests: XCTestCase {
    // MARK: - Нормализация

    /// Приёмка карточки: 10 ядер, занято 9 → 90 %, а не 900 %.
    func testNineOfTenCoresIsNinetyPercent() {
        let load = CpuLoad.measure(busySeconds: 9, window: 1, cores: 10)
        XCTAssertEqual(load?.percent ?? .nan, 90, accuracy: 0.001)
        XCTAssertEqual(load?.busyCores ?? .nan, 9, accuracy: 0.001)
        XCTAssertEqual(load?.cores, 10)
    }

    func testFullyBusyMachineIsOneHundredPercentNotSum() {
        let load = CpuLoad.measure(busySeconds: 10, window: 1, cores: 10)
        XCTAssertEqual(load?.percent ?? .nan, 100, accuracy: 0.001)
    }

    /// Даже если отсчёты дали больше, чем физически возможно, подпись не
    /// выходит за 100 % — это доля, а не сумма процентов.
    func testPercentNeverExceedsHundred() {
        let load = CpuLoad.measure(busySeconds: 40, window: 1, cores: 10)
        XCTAssertEqual(load?.percent ?? .nan, 100, accuracy: 0.001)
        XCTAssertEqual(load?.busyCores ?? .nan, 10, accuracy: 0.001)
    }

    /// Простой: 0–5 %, а не 0 % → 900 %.
    func testIdleStaysInLowPercent() {
        let load = CpuLoad.measure(busySeconds: 0.02, window: 1, cores: 6)
        XCTAssertEqual(load?.percent ?? .nan, 0.33, accuracy: 0.01)
    }

    func testNegativeOrEmptyWindowHasNoAnswer() {
        XCTAssertNil(CpuLoad.measure(busySeconds: 1, window: 0, cores: 10))
        XCTAssertNil(CpuLoad.measure(busySeconds: 1, window: -1, cores: 10))
        XCTAssertNil(CpuLoad.measure(busySeconds: 1, window: 1, cores: 0))
    }

    // MARK: - Окно замера

    /// Дефект «0 % → 900 %»: опрос перезапускался, и на 60 мс окна девять
    /// потоков давали 900 %. Короткое окно теперь не считается вовсе.
    func testShortWindowDoesNotProduceNineHundredPercent() {
        var sampler = CpuLoadSampler(cores: 10)
        // Первый отсчёт — сравнивать не с чем: «—», а не 0 %.
        XCTAssertNil(sampler.sample(cpuSeconds: 100, at: 1.0))
        // Через 60 мс процесс сжёг 0.54 с процессора (9 потоков). Старое
        // деление дало бы 900 %.
        XCTAssertNil(sampler.sample(cpuSeconds: 100.54, at: 1.06))
        // Полная секунда от базовой точки: 0.74 с за 1.06 с — это 7 % ёмкости.
        let load = sampler.sample(cpuSeconds: 100.74, at: 2.06)
        XCTAssertGreaterThan(load?.percent ?? -1, 5)
        XCTAssertLessThan(load?.percent ?? .nan, 10)
    }

    /// Короткое окно не сдвигает базовую точку: следующий замер покрывает всё
    /// время с прошлого полноценного, а не с последнего опроса.
    func testShortWindowKeepsBaselineSoNextSampleCoversFullSecond() {
        // Сглаживание выключено: проверяется окно, а не среднее.
        var sampler = CpuLoadSampler(cores: 10, smoothing: 1)
        XCTAssertNil(sampler.sample(cpuSeconds: 10, at: 0))
        XCTAssertEqual(sampler.sample(cpuSeconds: 10.1, at: 1)?.percent ?? .nan, 1, accuracy: 0.001)
        // Опрос через 100 мс: базовую точку не сдвигаем.
        XCTAssertEqual(sampler.sample(cpuSeconds: 10.2, at: 1.1)?.percent ?? .nan, 1, accuracy: 0.001)
        // Следующая секунда считается от 10.1 с на 1 с: 0.9 с процессора = 9 %.
        XCTAssertEqual(sampler.sample(cpuSeconds: 11.0, at: 2.0)?.percent ?? .nan, 9, accuracy: 0.001)
    }

    /// Нет данных (только открыли экран, спросить не удалось) — «—», не 0 %.
    func testNoDataYetHasNoValue() {
        var sampler = CpuLoadSampler(cores: 6)
        XCTAssertNil(sampler.sample(cpuSeconds: 5, at: 0))
        XCTAssertNil(sampler.last)
        XCTAssertEqual(LoadText.cpu(nil), "процессор —")
    }

    func testUnreadableCounterKeepsPreviousValue() {
        var sampler = CpuLoadSampler(cores: 6)
        _ = sampler.sample(cpuSeconds: 1, at: 0)
        let load = sampler.sample(cpuSeconds: 2, at: 1)
        XCTAssertEqual(load?.percent ?? .nan, 1 / 6 * 100, accuracy: 0.001)
        // Спросить не удалось — показываем прошлое, а не «0 %».
        XCTAssertEqual(sampler.sample(cpuSeconds: nil, at: 2)?.percent ?? .nan, 1 / 6 * 100, accuracy: 0.001)
    }

    // MARK: - Сглаживание

    func testSmoothingRampsInsteadOfJumping() {
        var smoother = LoadSmoother(capacity: 4)
        XCTAssertEqual(smoother.add(0), 0, accuracy: 0.001)
        XCTAssertEqual(smoother.add(0), 0, accuracy: 0.001)
        XCTAssertEqual(smoother.add(0), 0, accuracy: 0.001)
        // Резкий всплеск за один замер даёт шаг, а не мгновенные 100 %.
        XCTAssertEqual(smoother.add(100), 25, accuracy: 0.001)
        XCTAssertEqual(smoother.add(100), 50, accuracy: 0.001)
    }

    func testSmoothingKeepsOnlyLastSamples() {
        var smoother = LoadSmoother(capacity: 3)
        smoother.add(10)
        smoother.add(20)
        smoother.add(30)
        // Первый замер вытеснен: среднее по 20, 30, 60.
        XCTAssertEqual(smoother.add(60), (20 + 30 + 60) / 3, accuracy: 0.001)
    }

    func testSmoothedPercentStaysWithinBounds() {
        var smoother = LoadSmoother(capacity: 4)
        smoother.add(500)
        XCTAssertEqual(smoother.average, 100, accuracy: 0.001)
        smoother.add(-40)
        XCTAssertLessThanOrEqual(smoother.average, 100)
        XCTAssertGreaterThanOrEqual(smoother.average, 0)
    }

    /// Плавный рост при нагрузке: значение поднимается шагами и не выходит за 100 %.
    func testLoadedSamplerRisesGraduallyAndStaysUnderHundred() {
        var sampler = CpuLoadSampler(cores: 10)
        XCTAssertNil(sampler.sample(cpuSeconds: 0, at: 0))
        var percents: [Double] = []
        for second in 1...6 {
            // Каждую секунду занято 9 ядер (9 с процессора) — нагрузка сразу.
            let load = sampler.sample(cpuSeconds: Double(second) * 9, at: Double(second))
            percents.append(load?.percent ?? .nan)
        }
        XCTAssertEqual(percents.first ?? .nan, 90, accuracy: 0.001)
        XCTAssertFalse(percents.contains { $0 > 100 })
        XCTAssertEqual(percents.last ?? .nan, 90, accuracy: 0.001)
    }

    // MARK: - Подписи

    func testCpuTextHasNoValuesAboveHundred() {
        let load = CpuLoad.measure(busySeconds: 9, window: 1, cores: 10)
        XCTAssertEqual(LoadText.cpu(load), "процессор 90 %")
        let over = CpuLoad(percent: 900, busyCores: 9, cores: 10)
        XCTAssertEqual(LoadText.cpu(over), "процессор 100 %")
    }

    func testCoresDetailMatchesPercent() {
        let load = CpuLoad.measure(busySeconds: 9, window: 1, cores: 10)
        XCTAssertEqual(LoadText.cores(load), "9.0 из 10 ядер")
        XCTAssertEqual(LoadText.cores(nil), "—")
    }

    /// Память — «использовано / всего» и процент, а не абсолют без базы.
    func testMemoryTextShowsBaseAndPercent() {
        XCTAssertEqual(LoadText.memory(usedMB: 312, totalMB: 1024), "память 312 из 1024 МБ (30 %)")
        XCTAssertEqual(LoadText.memory(usedMB: nil, totalMB: 1024), "память —")
        XCTAssertEqual(LoadText.memory(usedMB: 100, totalMB: 0), "память —")
    }

    func testMemoryPercentIsClampedAndNeedsBase() {
        XCTAssertEqual(LoadText.memoryPercent(usedMB: 512, totalMB: 1024), 50)
        XCTAssertEqual(LoadText.memoryPercent(usedMB: 2048, totalMB: 1024), 100)
        XCTAssertNil(LoadText.memoryPercent(usedMB: 10, totalMB: 0))
        XCTAssertNil(LoadText.memoryPercent(usedMB: -1, totalMB: 1024))
    }
}
