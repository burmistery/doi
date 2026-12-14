// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Секундомер для экрана: значение считается от опорной метки, а не накоплением
/// по тикам.
///
/// Дефект, ради которого он появился (13.12): «среда загружается · N с»
/// вычислялась из состояния, которое обновлял опрос раз в 3 секунды. Пока
/// опроса нет — нет и новой цифры, хотя время идёт независимо от него. Поэтому
/// цифра на экране считается как «сейчас − метка»: её обновляет свой таймер
/// отображения, а опрос лишь сдвигает метку прогресса и номер попытки.
///
/// Пропущенный тик значение не сдвигает: `counter += 1` по тику отстал бы на
/// каждый пропуск и потом «прыгал», догоняя.
///
/// ``accumulated`` нужен для честной паузы. Пока приложение в фоне, гость стоит,
/// и счётчик активной загрузки тоже стоит — замирает на значении, а после
/// возврата продолжает с него же, а не с нуля и не рывком.
public struct Stopwatch: Equatable, Sendable {
    /// Момент, от которого набирается первый отрезок. Не меняется никогда:
    /// от него же идут тики отображения, поэтому фаза не съезжает.
    public let startedAt: Date
    /// Сколько набежало за прошлые отрезки работы.
    public private(set) var accumulated: TimeInterval
    /// С какого момента идёт текущий отрезок; `nil` — секундомер на паузе.
    public private(set) var runningSince: Date?

    public init(startedAt: Date) {
        self.startedAt = startedAt
        self.accumulated = 0
        self.runningSince = startedAt
    }

    public init(startedAt: Date, accumulated: TimeInterval, runningSince: Date?) {
        self.startedAt = startedAt
        self.accumulated = max(0, accumulated)
        self.runningSince = runningSince
    }

    public var isRunning: Bool { runningSince != nil }

    /// Метка для таймера отображения (`TimelineView(.periodic(from:by:))`).
    /// Не двигается ни от опросов, ни от паузы: иначе фаза тиков съезжала бы и
    /// цифра приходила бы то на 0,4 с позже, то на 0,4 с раньше.
    public var tickAnchor: Date { startedAt }

    /// Ставит на паузу: значение замирает на том, что уже набежало.
    public mutating func pause(at now: Date) {
        guard let since = runningSince else { return }
        accumulated += max(0, now.timeIntervalSince(since))
        runningSince = nil
    }

    /// Снимает с паузы: счёт продолжается с накопленного, а не начинается заново.
    public mutating func resume(at now: Date) {
        guard runningSince == nil else { return }
        runningSince = now
    }

    /// Сколько прошло на момент `now`.
    public func elapsed(at now: Date) -> TimeInterval {
        guard let since = runningSince else { return accumulated }
        return accumulated + max(0, now.timeIntervalSince(since))
    }

    /// Сколько целых секунд прошло на момент `now`.
    public func seconds(at now: Date) -> Int {
        Int(max(0, elapsed(at: now)))
    }
}

/// Время словами на экране: до минуты — «40 с», после — «1 мин 05 с».
///
/// Секунды внутри минуты идут уже с нулём впереди: «1 мин 05 с» и «1 мин 15 с»
/// одной ширины. Вместе с моноширинными цифрами (`monospacedDigit`) это даёт
/// подпись, которая не дёргает вёрстку при смене значения.
///
/// Ноль впереди — это про ширину, а не про перевод: каталог не умеет `%02d`
/// (он подставляет значение как есть), поэтому секунды дополняются
/// `String(format:)` **до** подстановки — так же, как `%f` с точностью.
public enum Elapsed {
    /// Время на текущем языке приложения (`coreText(...)`).
    public static func message(_ seconds: Int) -> LocalizedMessage {
        let total = max(0, seconds)
        if total < 60 { return LocalizedMessage("elapsed.seconds", .number(total)) }
        let minutes = total / 60
        if minutes < 60 {
            return LocalizedMessage(
                "elapsed.minutes",
                .number(minutes),
                .text(String(format: "%02d", total % 60))
            )
        }
        return LocalizedMessage(
            "elapsed.hours",
            .number(minutes / 60),
            .text(String(format: "%02d", minutes % 60))
        )
    }
}
