// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Загрузка процессора как доля ёмкости, а не «сумма процентов по ядрам».
///
/// Дефект 14.12: в окне «Состояние» почти всегда было 0 %, а потом резко
/// 900–1000 %. Причина — два разных числа были перемешаны. Сумма занятости
/// всех потоков за секунду (у полностью занятой 10-ядерной машины это 10
/// секунд процессора) печаталась как проценты: 9 занятых ядер давали «900 %».
/// Доля от ёмкости — это то же число, делённое на число ядер, и она по
/// построению не выходит за 100 %.
public struct CpuLoad: Equatable, Sendable {
    /// Занятая доля ёмкости телефона, 0…100.
    public var percent: Double
    /// Сколько ядер занято целиком: 9 из 10 при 90 %.
    public var busyCores: Double
    /// Ёмкость, по которой считали — число ядер телефона.
    public var cores: Int

    public init(percent: Double, busyCores: Double, cores: Int) {
        self.percent = percent
        self.busyCores = busyCores
        self.cores = cores
    }

    /// Замер за окно `window`: `busySeconds` — сколько секунд процессора
    /// израсходовано за это окно.
    ///
    /// `nil` — мерить нечем: нулевое окно или неизвестная ёмкость. Врать
    /// нулём в этом случае нельзя, иначе «нет данных» выглядит как простой.
    public static func measure(busySeconds: Double, window: TimeInterval, cores: Int) -> CpuLoad? {
        guard window > 0, cores > 0 else { return nil }
        let busy = max(0, busySeconds) / window
        // Доля от ёмкости: потолок 100 % — это доля, а не сумма.
        let share = min(100, busy / Double(cores) * 100)
        return CpuLoad(percent: share, busyCores: min(busy, Double(cores)), cores: cores)
    }
}

/// Скользящее среднее по последним замерам: цифра меняется шагом, а не
/// прыжком «0 % → 90 %» между двумя кадрами.
public struct LoadSmoother: Equatable, Sendable {
    /// Сколько замеров помним.
    public let capacity: Int
    private var samples: [Double] = []

    public init(capacity: Int = 4) {
        self.capacity = max(1, capacity)
    }

    public var isEmpty: Bool { samples.isEmpty }

    /// Добавить замер и получить среднее. Значение вне 0…100 обрезается:
    /// среднее не должно выносить подпись за потолок.
    @discardableResult
    public mutating func add(_ percent: Double) -> Double {
        samples.append(min(100, max(0, percent)))
        if samples.count > capacity {
            samples.removeFirst(samples.count - capacity)
        }
        return average
    }

    public var average: Double {
        guard !samples.isEmpty else { return 0 }
        return samples.reduce(0, +) / Double(samples.count)
    }

    public mutating func reset() {
        samples.removeAll()
    }
}

/// Два отсчёта процессорного времени → загрузка в долях ёмкости.
///
/// Окно замера фиксированное (`window`), и короткие окна не считаются вовсе:
/// при окне в 50 мс девять занятых потоков дают «900 %» — именно так дефект и
/// выглядел в окне «Состояние», когда опрос перезапускался на каждом
/// обновлении экрана.
public struct CpuLoadSampler: Sendable {
    /// Окно замера — секунда, и обновление раз в секунду.
    public static let window: TimeInterval = 1
    /// Короче этого окно бесполезно: погрешность больше измеряемого.
    public static let minimumWindow: TimeInterval = 0.4

    public let cores: Int
    private var lastCPUSeconds: Double?
    private var lastSampleAt: TimeInterval?
    private var smoother: LoadSmoother

    /// Последнее посчитанное значение: его показывают, пока новый замер не готов.
    public private(set) var last: CpuLoad?

    public init(cores: Int, smoothing: Int = 4) {
        self.cores = cores
        self.smoother = LoadSmoother(capacity: smoothing)
    }

    /// `cpuSeconds` — сколько секунд процессора израсходовал процесс всего
    /// (user + system). `nil` — спросить не удалось: остаётся прошлое значение.
    ///
    /// `nil` в ответе — данных ещё нет (первый отсчёт или слишком короткое
    /// окно): экран показывает «—», а не 0 %.
    public mutating func sample(cpuSeconds: Double?, at now: TimeInterval) -> CpuLoad? {
        guard let cpu = cpuSeconds, cpu.isFinite else { return last }
        guard let previousCPU = lastCPUSeconds, let previousAt = lastSampleAt else {
            lastCPUSeconds = cpu
            lastSampleAt = now
            return nil
        }
        let window = now - previousAt
        guard window >= Self.minimumWindow else {
            // Базовую точку не сдвигаем: иначе следующий полноценный замер
            // начнётся с середины и потеряет накопленное время.
            return last
        }
        lastCPUSeconds = cpu
        lastSampleAt = now
        guard let measured = CpuLoad.measure(busySeconds: cpu - previousCPU, window: window, cores: cores) else {
            return last
        }
        let smoothed = smoother.add(measured.percent)
        // «N из M ядер» считаем из сглаженной доли: два числа в одной строке
        // не должны противоречить друг другу.
        let load = CpuLoad(
            percent: smoothed,
            busyCores: smoothed / 100 * Double(measured.cores),
            cores: measured.cores
        )
        last = load
        return load
    }
}

/// Подписи нагрузки на экране «Состояние».
///
/// «—» вместо нуля: пока данных нет, ноль — это утверждение, а не отсутствие
/// данных (и его принимают за «среда простаивает»).
public enum LoadText {
    /// «процессор 42 %» или «процессор —».
    ///
    /// Потолок в 100 % — здесь же, в подписи: ни одно число на экране не может
    /// выйти за него, даже если придёт испорченный замер.
    public static func cpu(_ load: CpuLoad?) -> String {
        guard let load else { return "процессор —" }
        return String(format: "процессор %.0f %%", min(100, max(0, load.percent)))
    }

    /// «2.5 из 6 ядер» или «—»: деталь для «Подробнее».
    public static func cores(_ load: CpuLoad?) -> String {
        guard let load else { return "—" }
        let ceiling = max(0, Double(load.cores))
        let busy = (min(max(0, load.busyCores), ceiling) * 10).rounded() / 10
        return String(format: "%.1f из %d ядер", busy, load.cores)
    }

    /// «память 312 из 1024 МБ (30 %)» или «память —».
    ///
    /// Абсолют без базы («память 1024 МБ») ничего не значит: непонятно, много
    /// это или мало.
    public static func memory(usedMB: Int?, totalMB: Int) -> String {
        guard let used = usedMB, let percent = memoryPercent(usedMB: used, totalMB: totalMB) else {
            return "память —"
        }
        return "память \(max(0, used)) из \(totalMB) МБ (\(percent) %)"
    }

    /// Занятая доля памяти в процентах. `nil` — базы нет, считать не от чего.
    public static func memoryPercent(usedMB: Int, totalMB: Int) -> Int? {
        guard totalMB > 0, usedMB >= 0 else { return nil }
        return min(100, Int((Double(usedMB) / Double(totalMB) * 100).rounded()))
    }
}
