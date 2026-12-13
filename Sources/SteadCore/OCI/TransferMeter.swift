// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Оценка скорости и остатка времени: «сколько байт в секунду» и «осталось ~N с».
public struct TransferEstimate: Equatable, Sendable {
    /// Байт в секунду по последнему окну. 0 — оценить нечем (мало отсчётов,
    /// данные не идут).
    public var bytesPerSecond: Double
    /// Сколько ещё секунд при текущей скорости. nil — оценить нечем.
    public var secondsRemaining: Int?

    public init(bytesPerSecond: Double = 0, secondsRemaining: Int? = nil) {
        self.bytesPerSecond = bytesPerSecond
        self.secondsRemaining = secondsRemaining
    }

    /// Оценить нечего: первый миг скачивания, пауза в сети, повтор с обрыва.
    public static let unknown = TransferEstimate()
}

/// Считает скорость и ETA по отсчётам байтов, которые приходят потоком.
///
/// Байты сами по себе говорят «сколько», но не «когда конец». Скорость берётся
/// по скользящему окну последних отсчётов: рывок одного слоя не превращает
/// остаток в мусор, а пауза в сети честно обнуляет оценку — тогда интерфейс
/// говорит «нет данных, ждём», а не показывает красивую цифру про вчерашнюю
/// скорость.
///
/// Правила (проверяются `TransferMeterTests`):
/// 1. Меньше двух отсчётов или промежуток короче `minimumSpan` — оценки нет:
///    «мгновенная скорость» по двум миллисекундам всегда врёт.
/// 2. Байты пошли назад — это новая шкала (продолжение после обрыва), окно
///    начинается заново.
/// 3. Остаток считается только при живой скорости: при нуле байт в секунду ETA
///    не существует, и вместо числа говорится «ждём».
public final class TransferMeter: @unchecked Sendable {
    /// Окно усреднения: пять секунд. Дольше — цифра отстаёт от реальности,
    /// короче — скачет на каждом крупном куске.
    public static let defaultWindow: TimeInterval = 5
    /// Промежуток, на котором скорость имеет смысл.
    public static let minimumSpan: TimeInterval = 0.5

    private let lock = NSLock()
    private let window: TimeInterval
    private var samples: [(at: Date, bytes: Int64)] = []

    public init(window: TimeInterval = TransferMeter.defaultWindow) {
        self.window = window
    }

    /// Новый отсчёт: сколько байт скачано к этому времени.
    @discardableResult
    public func sample(bytes: Int64, total: Int64, at date: Date) -> TransferEstimate {
        lock.lock()
        defer { lock.unlock() }

        if let last = samples.last, bytes < last.bytes {
            // Новая попытка или продолжение с другого места: старые отсчёты к
            // этой шкале не относятся, иначе скорость станет отрицательной.
            samples.removeAll()
        }
        samples.append((date, bytes))
        // Держим окно: один отсчёт до его начала остаётся зацепкой, чтобы
        // скорость считалась по всему окну, а не по последнему куску.
        while samples.count > 2, date.timeIntervalSince(samples[1].at) > window {
            samples.removeFirst()
        }
        return compute(total: total)
    }

    /// Оценка по накопленному окну.
    public func estimate(total: Int64) -> TransferEstimate {
        lock.lock()
        defer { lock.unlock() }
        return compute(total: total)
    }

    private func compute(total: Int64) -> TransferEstimate {
        guard samples.count >= 2,
              let first = samples.first,
              let last = samples.last
        else { return .unknown }
        let span = last.at.timeIntervalSince(first.at)
        guard span >= Self.minimumSpan else { return .unknown }
        let delta = Double(last.bytes - first.bytes)
        guard delta > 0 else { return .unknown }
        let rate = delta / span
        guard rate.isFinite, rate > 0 else { return .unknown }
        let remaining = max(0, total - last.bytes)
        if remaining == 0 {
            return TransferEstimate(bytesPerSecond: rate, secondsRemaining: 0)
        }
        return TransferEstimate(
            bytesPerSecond: rate,
            secondsRemaining: Int((Double(remaining) / rate).rounded(.up))
        )
    }
}
