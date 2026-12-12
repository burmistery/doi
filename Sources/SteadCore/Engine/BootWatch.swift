// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Правило «когда ждать `dockerd` перестаёт быть честным».
///
/// Гость под интерпретатором TCI загружается около двух минут (замеры: холодная
/// загрузка 110 с и 127 с). Всё, что длится в разы дольше, — это зависшая
/// загрузка: экран обязан сказать «среда не поднялась» и дать кнопку повтора, а
/// не крутить «среда загружается · N с» неопределённо долго (так он висел на
/// «0 с», пока ожидание стояло в запросе, который не возвращался).
///
/// Два признака вставшей загрузки: гость перестал печатать в консоль (обычная
/// загрузка печатает строки OpenRC и `stead-status`) либо истёк жёсткий предел.
public struct BootWatch: Equatable, Sendable {
    public struct Limits: Equatable, Sendable {
        /// За это время демон обязан ответить. Впятеро больше замеренной
        /// загрузки: медленный телефон не должен получать ложную ошибку.
        public var hardLimit: TimeInterval
        /// Сколько гость может молчать в консоли, прежде чем загрузка считается
        /// вставшей. Тоже с запасом: между строками OpenRC бывают минуты.
        public var silenceLimit: TimeInterval

        public init(hardLimit: TimeInterval = 900, silenceLimit: TimeInterval = 600) {
            self.hardLimit = hardLimit
            self.silenceLimit = silenceLimit
        }
    }

    public enum Verdict: Equatable, Sendable {
        /// Ждём дальше: столько секунд уже прошло.
        case waiting(seconds: Int)
        /// Ждать больше нечего: причина для экрана.
        case failed(reason: String)
    }

    public let started: Date
    public let limits: Limits
    /// Когда консоль гостя последний раз менялась. `nil` — консоли нет, и
    /// судить о молчании не по чему: действует только жёсткий предел.
    public private(set) var consoleChangedAt: Date?
    private var lastConsoleSize: UInt64?

    public init(started: Date, limits: Limits = Limits()) {
        self.started = started
        self.limits = limits
        self.consoleChangedAt = nil
        self.lastConsoleSize = nil
    }

    /// Отмечает размер `console.log` гостя. Возвращает `true`, если гость
    /// напечатал что-то новое с прошлого наблюдения.
    ///
    /// `nil` — файла консоли нет: тогда молчание не считается остановкой.
    @discardableResult
    public mutating func observeConsole(size: UInt64?, at now: Date) -> Bool {
        guard let size else { return false }
        let previous = lastConsoleSize
        lastConsoleSize = size
        if let previous {
            guard size != previous else { return false }
            consoleChangedAt = now
            return true
        }
        if size > 0 {
            consoleChangedAt = now
            return true
        }
        // Файл есть, но пуст: отсчёт молчания идёт от начала ожидания, иначе
        // полностью неподнявшийся гость молчал бы «вечно» и никогда не падал.
        consoleChangedAt = started
        return false
    }

    /// Сколько секунд длится ожидание на момент `now`.
    public func elapsed(at now: Date) -> Int {
        Int(max(0, now.timeIntervalSince(started)))
    }

    public func verdict(at now: Date) -> Verdict {
        let waited = now.timeIntervalSince(started)
        if waited >= limits.hardLimit {
            return .failed(reason: Self.minutes(
                limits.hardLimit,
                "Среда загружается уже %@, но Docker так и не ответил."
            ))
        }
        if let consoleChangedAt, now.timeIntervalSince(consoleChangedAt) >= limits.silenceLimit {
            return .failed(reason: Self.minutes(
                limits.silenceLimit,
                "Гость перестал отвечать: консоль молчит %@ — загрузка встала."
            ))
        }
        return .waiting(seconds: elapsed(at: now))
    }

    private static func minutes(_ interval: TimeInterval, _ format: String) -> String {
        let value = Int(interval / 60)
        let text = RussianPlural.form(value, one: "минуту", few: "минуты", many: "минут")
        return String(format: format, "\(value) \(text)")
    }
}
