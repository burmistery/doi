// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Готовность среды — только по ответу демона, а не по намерению.
///
/// Дефект запуска #110 (14.12), из журнала:
///
/// ```
/// 01:23:49 docker: 29.10.2
/// 01:29:02 snapshot.save: пропущен — код=engine-not-ready; Docker не готов (booting)
/// ```
///
/// Демон отвечал шесть минут назад, а состояние уже стояло «booting»: его
/// понижали намерением («мы вернулись на экран — значит грузимся заново»), без
/// единого запроса к демону. Отсюда три беды сразу: ложный отказ снимку (`t_23e0fe3e`),
/// лишний баннер загрузки у готовой среды и потерянная пауза.
///
/// Правило простое: понизить состояние до `.booting` можно **только** после
/// пробы, на которую демон не ответил. Пока последний факт — ответ, готовность
/// остаётся готовностью, сколько бы времени ни прошло.
public struct DaemonReadiness: Equatable, Sendable {
    /// Последний ответ демона: версия и когда именно ответил.
    public struct Answer: Equatable, Sendable {
        public var version: String
        public var at: Date

        public init(version: String, at: Date) {
            self.version = version
            self.at = at
        }
    }

    /// Ответ, который подтверждал готовность последним.
    public private(set) var answer: Answer?
    /// Когда проба последний раз не получила ответа. `nil` — отказов не было.
    public private(set) var lastRefusalAt: Date?

    public init() {}

    /// Демон ответил: это единственный факт, который делает среду готовой.
    public mutating func answered(version: String, at: Date = Date()) {
        answer = Answer(version: version, at: at)
        lastRefusalAt = nil
    }

    /// Проба не получила ответа. Сам факт отказа готовность не отменяет —
    /// отменяет только следующий ответ; но понизить состояние он разрешает.
    public mutating func refused(at: Date = Date()) {
        lastRefusalAt = at
    }

    /// Движок пересоздан или остановлен: прежние факты к нему не относятся.
    public mutating func forget() {
        answer = nil
        lastRefusalAt = nil
    }

    /// Демон отвечал, и после этого отказов не было.
    public var isConfirmed: Bool { answer != nil && lastRefusalAt == nil }

    /// Демон отвечал хотя бы раз за жизнь этого движка.
    public var everAnswered: Bool { answer != nil }

    /// Подтверждённая версия — она же то, что показывает бейдж.
    public var version: String? { answer?.version }

    /// Можно ли понизить состояние до «загрузка».
    ///
    /// `false` — готовность подтверждена ответом, и понижать её нечем: только
    /// проба, на которую демон не ответил, даёт право сказать «грузимся».
    public var allowsBooting: Bool { !isConfirmed }

    /// Сколько секунд назад демон отвечал. `nil` — не отвечал ни разу.
    public func confirmedAge(at now: Date) -> TimeInterval? {
        guard let answer else { return nil }
        return max(0, now.timeIntervalSince(answer.at))
    }
}
