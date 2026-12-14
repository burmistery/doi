// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Незавершённый подъём движка, переживающий смерть процесса.
///
/// Приложение может быть убито системой (jetsam) посреди подъёма: журнал
/// запуска остаётся открытым, а причина в коде не видна, потому что процесс
/// исчез без ошибки. Маркер пишется до `host.start`, обновляется по ходу
/// подъёма (пик памяти) и удаляется ровно тогда, когда подъём закончился
/// штатно — готовностью или честным отказом. Оставшийся на диске маркер на
/// следующем запуске означает: предыдущий подъём прерван системой.
public struct BootAttempt: Codable, Equatable, Sendable {
    public var runID: Int
    public var startedAt: Date
    public var guestMemoryMB: Int
    public var peakMemoryMB: Int
    public var currentMemoryMB: Int?
    /// Этот подъём — автоматический повтор после jetsam (значит, он уже один).
    public var isRetry: Bool

    public init(
        runID: Int,
        startedAt: Date,
        guestMemoryMB: Int,
        peakMemoryMB: Int = 0,
        currentMemoryMB: Int? = nil,
        isRetry: Bool = false
    ) {
        self.runID = runID
        self.startedAt = startedAt
        self.guestMemoryMB = guestMemoryMB
        self.peakMemoryMB = peakMemoryMB
        self.currentMemoryMB = currentMemoryMB
        self.isRetry = isRetry
    }

    /// Учитывает замер памяти процесса: текущий и пик.
    public mutating func record(footprintMB: Int) {
        currentMemoryMB = footprintMB
        if footprintMB > peakMemoryMB { peakMemoryMB = footprintMB }
    }
}

/// Хранилище маркера подъёма: один небольшой JSON рядом с журналами запусков.
public struct BootAttemptStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func load() -> BootAttempt? {
        guard let data = try? Data(contentsOf: fileURL),
              let attempt = try? JSONDecoder().decode(BootAttempt.self, from: data) else {
            return nil
        }
        return attempt
    }

    public func save(_ attempt: BootAttempt) {
        guard let data = try? JSONEncoder().encode(attempt) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}

/// Что делать на следующем запуске после прерванного системой подъёма.
public enum BootRecoveryDecision: Equatable, Sendable {
    /// Прерванных подъёмов не было.
    case none
    /// Один раз пробуем поднять гость с меньшей RAM.
    case retry(previousMB: Int, newMB: Int, peakMemoryMB: Int)
    /// Повтор уже был (или меньше уже некуда): показать честное сообщение.
    case giveUp(peakMemoryMB: Int, guestMB: Int)

    /// Что сказать человеку: при повторе — на сколько уменьшили, при отказе —
    /// что с этой памятью не поднялось и попытки остановлены.
    public var notice: LocalizedMessage? {
        switch self {
        case .none:
            return nil
        case .retry(let previousMB, let newMB, _):
            return LocalizedMessage(
                "boot.memory.reduced",
                .number(previousMB),
                .number(newMB)
            )
        case .giveUp(_, let guestMB):
            return LocalizedMessage("boot.memory.giveup", .number(guestMB))
        }
    }
}

/// Правило повтора после jetsam.
///
/// Один повтор с меньшей RAM, второй раз вслепую не пробуем: если система
/// убила и уменьшенный гость, проблема не в случайности, а в том, что памяти
/// не хватает, — и человеку нужно сказать это словами и показать параметр.
public enum BootRecovery {
    public static func decide(
        previous: BootAttempt?,
        budget: MemoryBudget,
        fallbackMemoryMB: Int? = nil
    ) -> BootRecoveryDecision {
        guard let previous else { return .none }
        if previous.isRetry {
            return .giveUp(peakMemoryMB: previous.peakMemoryMB, guestMB: previous.guestMemoryMB)
        }
        if let newMB = budget.nextSmallerGuestMemoryMB(from: previous.guestMemoryMB),
           newMB < previous.guestMemoryMB {
            return .retry(
                previousMB: previous.guestMemoryMB,
                newMB: newMB,
                peakMemoryMB: previous.peakMemoryMB
            )
        }
        if let fallbackMemoryMB,
           fallbackMemoryMB < previous.guestMemoryMB,
           fallbackMemoryMB <= budget.recommendedGuestMemoryMB,
           budget.fits(guestMemoryMB: fallbackMemoryMB) {
            return .retry(
                previousMB: previous.guestMemoryMB,
                newMB: fallbackMemoryMB,
                peakMemoryMB: previous.peakMemoryMB
            )
        }
        return .giveUp(peakMemoryMB: previous.peakMemoryMB, guestMB: previous.guestMemoryMB)
    }
}

/// Профиль памяти подъёма: пик, начало/конец и рост в МБ/мин.
///
/// Замеры идут раз в опрос демона (3 с), поэтому окно ограничено: длинный
/// подъём не должен сам по себе копить память. Этого достаточно, чтобы
/// отличить «вышел на полку» от линейной утечки в цикле ожидания.
public struct MemoryProfile: Equatable, Sendable {
    public struct Sample: Equatable, Sendable {
        public var at: Date
        public var footprintMB: Int

        public init(at: Date, footprintMB: Int) {
            self.at = at
            self.footprintMB = footprintMB
        }
    }

    public static let sampleLimit = 240
    public private(set) var samples: [Sample] = []

    public init() {}

    public mutating func record(_ footprintMB: Int, at: Date = Date()) {
        samples.append(Sample(at: at, footprintMB: max(footprintMB, 0)))
        if samples.count > Self.sampleLimit {
            samples.removeFirst(samples.count - Self.sampleLimit)
        }
    }

    public mutating func reset() {
        samples.removeAll()
    }

    public var peakMB: Int { samples.map(\.footprintMB).max() ?? 0 }
    public var firstMB: Int? { samples.first?.footprintMB }
    public var lastMB: Int? { samples.last?.footprintMB }

    /// Средний рост между первой и последней третью замера в МБ/мин.
    /// `nil` — данных мало (меньше четырёх замеров или короче 30 с).
    public func growthMBPerMinute() -> Double? {
        guard samples.count >= 4,
              let first = samples.first,
              let last = samples.last,
              last.at.timeIntervalSince(first.at) >= 30 else { return nil }
        let third = max(samples.count / 3, 1)
        let head = samples.prefix(third).map(\.footprintMB).reduce(0, +) / third
        let tail = samples.suffix(third).map(\.footprintMB).reduce(0, +) / third
        let minutes = last.at.timeIntervalSince(first.at) / 60
        guard minutes > 0 else { return nil }
        return Double(tail - head) / minutes
    }
}
