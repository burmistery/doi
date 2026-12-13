// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Правило «надо ли снова спрашивать демона после возврата на экран».
///
/// Гость грузится (`.booting`), пока его ожидает задача опроса демона. Уход в
/// фон эту задачу отменяет — иначе цикл застревает в запросе, а «среда
/// загружается · N с» замирает на числе, с которым приложение ушло в фон.
/// Но пауза не всегда встаёт: при разблокировке `.inactive` → `.active` идут
/// подряд, и `parkGuest` снимает её сам. Тогда гость жив, состояние `.booting`,
/// а опроса нет: довести его до `.ready` или честно упасть по ``BootWatch``
/// больше некому — экран навсегда показывает «среда загружается» без секунд
/// (замер 13.12: 20 минут без единого запроса к демону).
public struct BootResume: Equatable, Sendable {
    /// Демон так и не ответил, а ожидание уже не идёт — его надо запустить снова.
    /// Второй цикл поверх живого не нужен: два опроса дают двойные записи в журнал.
    public static func shouldRestartWait(guest: EngineState, waitIsRunning: Bool) -> Bool {
        guest == .booting && !waitIsRunning
    }

    /// Сколько раз пробуем снять паузу, прежде чем честно сказать об ошибке.
    ///
    /// Первое подключение к QMP сразу после возврата на экран иногда отбивается
    /// («QMP-монитор недоступен», замер 13.12: разблокировка на 59-й секунде
    /// загрузки), хотя гость жив: со второй попытки `cont` проходит. Один
    /// отказ — не повод выгружать живого гостя: прежний путь звал `restart()`,
    /// упирался в остановку застрявшего движка и оставлял «среда загружается».
    public struct Retry: Equatable, Sendable {
        public var attempts: Int
        public var delay: TimeInterval

        public init(attempts: Int = 3, delay: TimeInterval = 1.5) {
            self.attempts = attempts
            self.delay = delay
        }

        /// `index` — номер только что провалившейся попытки, начиная с нуля.
        public func shouldRetry(afterFailedAttempt index: Int) -> Bool {
            index + 1 < attempts
        }
    }
}
