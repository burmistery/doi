// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Позиция в логе контейнера и слияние снимков `tail`.
///
/// Docker отдаёт лог только хвостом (`tail=N`): пока смотрим, старые строки
/// уходят из окна. Снимки перекрываются, поэтому их нельзя ни заменять (экран
/// прыгает и теряет прочитанное), ни дописывать целиком (последние строки
/// двоятся). Здесь перекрытие ищется по самим строкам — от самого длинного
/// совпадения суффикса с началом нового снимка.
///
/// Задержку задаёт `intervalSeconds`: опрос чаще секунды, иначе требование
/// «строка видна не позже секунды» не выполняется.
public struct LogFollower: Equatable, Sendable {
    /// Период опроса лога. 700 мс — запас на ответ демона под эмуляцией:
    /// с секундным опросом строка опаздывала бы до двух секунд.
    public static let intervalSeconds: Double = 0.7

    /// Сколько строк держать в окне.
    public let limit: Int

    /// Что сейчас показано на экране.
    public private(set) var shown: [String] = []

    public init(limit: Int = 400) {
        self.limit = max(1, limit)
    }

    /// Применяет снимок хвоста и говорит, изменился ли показ.
    ///
    /// Пустой снимок — не повод стереть экран: демон мог ответить «ничего
    /// нового», пока контейнер молчит.
    @discardableResult
    public mutating func apply(_ snapshot: [String]) -> Bool {
        guard !snapshot.isEmpty else { return false }
        let merged = Self.merged(shown, with: snapshot)
        let trimmed = merged.count > limit ? Array(merged.suffix(limit)) : merged
        guard trimmed != shown else { return false }
        shown = trimmed
        return true
    }

    /// Сливает снимки: общее перекрытие не повторяется, новые строки идут в
    /// конец. Без перекрытия снимок считается новым целиком.
    public static func merged(_ previous: [String], with incoming: [String]) -> [String] {
        guard !previous.isEmpty else { return incoming }
        guard !incoming.isEmpty else { return previous }
        let overlapLimit = min(previous.count, incoming.count)
        for overlap in stride(from: overlapLimit, through: 1, by: -1) {
            if previous.suffix(overlap).elementsEqual(incoming.prefix(overlap)) {
                return previous + incoming.dropFirst(overlap)
            }
        }
        return previous + incoming
    }
}
