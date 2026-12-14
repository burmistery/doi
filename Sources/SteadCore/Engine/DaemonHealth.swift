// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Порог отказов демона: «не отвечает» — приговор, а не первое эхо.
///
/// Дефект запуска #114 (14.12): владелец запускал контейнер и увидел «Docker не
/// отвечает», хотя контейнер поднялся. Запрос к занятому демону (`docker run`
/// держит его, пока идёт создание) не вернулся за короткий предел — и одиночная
/// проба, которую делает очередной опрос списков, сразу перекрашивала строку
/// состояния в «Ошибка: Docker не отвечает». Дальше ответ приходил, и о тревоге
/// не оставалось ни следа, кроме испорченного впечатления.
///
/// Правило здесь: отказ считается, только если это **новая** неудача — между
/// ним и предыдущим прошёл ``Limits/spacing``. Два запроса внутри одного
/// залипания (несколько обновлений списка подряд) — одна неудача, а не две.
/// Тревога (`isDown`) наступает на ``Limits/failureThreshold``-й такой неудаче и
/// снимается немедленно любым ответом демона или успехом операции: ждать
/// следующего опроса незачем, факт уже есть.
public struct DaemonHealth: Equatable, Sendable {
    public struct Limits: Equatable, Sendable {
        /// Сколько подряд неудачных проверок превращают сомнение в тревогу.
        public var failureThreshold: Int
        /// Минимальный промежуток между неудачами, которые считаются разными.
        ///
        /// Опрос списков идёт каждые 15 с, а действий на экране может быть
        /// несколько за секунду: без этого промежутка три обновления подряд
        /// «набирали» порог за две секунды и тревога снова становилась
        /// мгновенной.
        public var spacing: TimeInterval

        public init(failureThreshold: Int = 3, spacing: TimeInterval = 3) {
            self.failureThreshold = failureThreshold
            self.spacing = spacing
        }
    }

    /// Чем кончилась проверка для индикатора.
    public enum Verdict: Equatable, Sendable {
        /// Демон ответил: сомнений нет, тревога снята.
        case answered
        /// Отказ внутри той же неудачи: в порог не идёт и в журнал не пишется.
        case ignored
        /// Отказ посчитан: номер попытки и порог — для строки журнала.
        case counted(attempt: Int, of: Int)

        /// Попытка, которую стоит назвать в журнале (`nil` — называть нечего).
        ///
        /// После порога журнал молчит: строка «не отвечает» уже стоит, и
        /// «попытка 4 из 3» ничего к ней не добавляет.
        public var journalAttempt: (attempt: Int, of: Int)? {
            guard case .counted(let attempt, let of) = self, attempt <= of else { return nil }
            return (attempt, of)
        }
    }

    public private(set) var limits: Limits

    public init(limits: Limits = Limits()) {
        self.limits = limits
    }

    /// Сколько новых неудач подряд.
    public private(set) var consecutiveFailures = 0
    /// Когда была посчитана последняя неудача: по нему решается «новая» она или та же.
    public private(set) var lastCountedRefusalAt: Date?

    /// Демон ответил — единственный факт, снимающий сомнения.
    @discardableResult
    public mutating func answered() -> Verdict {
        consecutiveFailures = 0
        lastCountedRefusalAt = nil
        return .answered
    }

    /// Операция (запуск контейнера, подъём движка) завершилась успешно.
    ///
    /// Это ответ демона **делом**: контейнер создан и запущен, значит движок
    /// работал. Ждать следующего опроса, чтобы нарисовать «работает», нельзя —
    /// человек только что видел эту операцию.
    @discardableResult
    public mutating func operationSucceeded() -> Verdict {
        answered()
    }

    /// Проверка не получила ответа демона.
    ///
    /// Отказ ближе ``Limits/spacing`` к предыдущему посчитанному — та же
    /// неудача: порог он не двигает (сглаживание).
    @discardableResult
    public mutating func refused(at now: Date = Date()) -> Verdict {
        if let last = lastCountedRefusalAt, now.timeIntervalSince(last) < limits.spacing {
            return .ignored
        }
        consecutiveFailures += 1
        lastCountedRefusalAt = now
        return .counted(attempt: consecutiveFailures, of: limits.failureThreshold)
    }

    /// Движок пересоздан или остановлен: прежние неудачи к нему не относятся.
    public mutating func forget() {
        consecutiveFailures = 0
        lastCountedRefusalAt = nil
    }

    /// Порог пройден: демон молчит столько проверок подряд, что это уже не эхо.
    public var isDown: Bool { consecutiveFailures >= limits.failureThreshold }
}
