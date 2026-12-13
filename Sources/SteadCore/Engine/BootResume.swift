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

    /// Пауза перед выгрузкой в фоне: сколько раз пробуем остановить VCPU.
    ///
    /// Отказ первого подключения к QMP-монитору на переходе к локскрину — не
    /// гибель гостя: со второй попытки `stop` проходит (замер 13.12,
    /// 12:02:57 — гость остался жив). Но ровно одна повторная попытка, а не
    /// три: подключение теперь ограничено секундой (`STEAD_QMP_CONNECT_TIMEOUT_MS`),
    /// и повтор с прежним запасом только растягивал уход в фон. Замер 14.12,
    /// запуск #110: пауза «не удалась» через 88 с после ухода в фон, гость всё
    /// это время жёг CPU, ядро гостя ушло в `soft lockup` на 81 с. Бюджет
    /// фона — секунды, поэтому задержка 300 мс, а не 1500 мс у
    /// ``BootResume/Retry``: одна быстрая переподключательная попытка, затем
    /// `unload` — корректная остановка с причиной в журнале.
    ///
    /// Пауза на `.inactive` (`unloadIfPauseFails: false`) по-прежнему одна:
    /// она обязана встать до снимка сцены, иначе сторож iOS убьёт приложение
    /// за неотрисованный кадр (`0x8BADF00D`), а повтор там ничего не спасает —
    /// выгрузки всё равно не будет.
    public struct ParkRetry: Equatable, Sendable {
        public var attempts: Int
        public var delayMilliseconds: Int

        public init(attempts: Int = 2, delayMilliseconds: Int = 300) {
            self.attempts = attempts
            self.delayMilliseconds = delayMilliseconds
        }

        public var delay: TimeInterval { Double(delayMilliseconds) / 1_000 }

        /// Чем кончилась постановка паузы.
        public struct Outcome: Equatable, Sendable {
            public enum Verdict: String, Equatable, Sendable {
                /// Пауза встала — гость жив, память и контейнеры на месте.
                case paused
                /// Гость продолжает работать: экран вернулся или выгрузка не
                /// разрешена (`.inactive`).
                case keptRunning
                /// Попытки исчерпаны, экран потерян — гостя надо гасить,
                /// иначе он жжёт CPU в фоне.
                case unload
            }

            public var verdict: Verdict
            /// Сколько попыток успели сделать.
            public var attempts: Int
            /// Чем кончилась каждая провалившаяся попытка, по порядку.
            public var failures: [String]

            public var lastError: String? { failures.last }
        }

        /// Делает до `attempts` попыток `pause`, повторяя отказ с задержкой.
        ///
        /// - Parameters:
        ///   - unloadIfPauseFails: разрешена ли выгрузка, если пауза так и не
        ///     встала. `false` — одна попытка, гость продолжает работать.
        ///   - isScreenBack: экран уже вернулся. Проверяется после каждого
        ///     отказа: пауза живому экрану не нужна, а выгрузка тем более.
        ///   - pause: сама пауза (`host.pause()` — один `stop` в QMP).
        @MainActor
        public func run(
            unloadIfPauseFails: Bool,
            isScreenBack: () -> Bool,
            pause: () async throws -> Void
        ) async -> Outcome {
            let limit = max(attempts, 1)
            // `.inactive` — ровно одна попытка: пауза там без выгрузки.
            let tries = unloadIfPauseFails ? limit : 1
            var failures: [String] = []
            for attempt in 0..<tries {
                do {
                    try await pause()
                    return Outcome(verdict: .paused, attempts: attempt + 1, failures: failures)
                } catch {
                    failures.append("\(error)")
                    if isScreenBack() {
                        return Outcome(verdict: .keptRunning, attempts: attempt + 1, failures: failures)
                    }
                    guard unloadIfPauseFails else {
                        return Outcome(verdict: .keptRunning, attempts: attempt + 1, failures: failures)
                    }
                    guard attempt + 1 < tries else { break }
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            }
            return Outcome(verdict: .unload, attempts: failures.count, failures: failures)
        }
    }

    /// Холодный перезапуск движка, когда после возврата на экран QMP мёртв.
    ///
    /// Пауза, поставленная на `.booting`, встаёт, а снять её нечем: `connect()`
    /// к QMP-монитору отбивается мгновенно, три попытки подряд (замер 13.12).
    /// Восстановить такого гостя в процессе нельзя — остаётся один холодный
    /// перезапуск. И ровно один: второй дал бы цикл «перезапуск → отказ →
    /// перезапуск», а честный отказ с кнопкой лучше бесконечной карусели.
    public struct AutoRestart: Equatable, Sendable {
        /// Больше одного автоматического перезапуска не делаем.
        public static let limit = 1

        public init() {}

        /// `used` — сколько автоматических перезапусков уже сделано.
        public func mayRestart(used: Int) -> Bool {
            used < Self.limit
        }

        /// Что экран говорит человеку, пока идёт перезапуск: правду о том,
        /// что происходит и сколько это займёт.
        public func label(attempt: Int) -> String {
            "Docker не отвечает — перезапускаю (\(attempt) из \(Self.limit)), это займёт ~2 минуты"
        }
    }
}
