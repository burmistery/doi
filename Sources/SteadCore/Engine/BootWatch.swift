// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Сторож подъёма: «зависание ≠ загрузка».
///
/// Гость под интерпретатором TCI загружается около двух минут (замеры: 110 с и
/// 127 с). Прежняя версия этого правила ждала пятнадцать минут и судила о
/// вставшей загрузке только по консоли гостя. Владелец получил обратное: экран
/// крутил «среда загружается · N с» больше десяти минут без единой ошибки —
/// при том, что процесс движка мог уже умереть, а образ — не открыться.
///
/// Теперь у сторожа три срока и один источник правды — прогресс:
///
/// * нет ни одного нового признака `stallLimit` (60 с) → баннер обязан
///   сказать «нет ответа», счётчик секунд дальше молчать не имеет права;
/// * нет прогресса `hardLimit` (180 с) → `failed` с причиной. Штатный подъём
///   укладывается в 130 с, поэтому порог с запасом;
/// * общий предел `absoluteLimit` (как раз на «грузится вечно, но шевелится»).
///
/// Прогрессом считается всё, что доказывает работу: новые строки консоли гостя,
/// рост `qemu.log`, смена этапа (`preparing` → движок запущен → ждём docker) и
/// ответ демона. Смерть процесса движка проверяется первым делом: мёртвый
/// движок — это не «медленно», а отказ.
public struct BootWatch: Equatable, Sendable {
    public struct Limits: Equatable, Sendable {
        /// Сколько тишины превращает «загружается» в «нет ответа».
        public var stallLimit: TimeInterval
        /// Сколько тишины превращает попытку в `failed`.
        public var hardLimit: TimeInterval
        /// Предел всего ожидания, даже если признаки прогресса есть.
        public var absoluteLimit: TimeInterval

        public init(
            stallLimit: TimeInterval = 60,
            hardLimit: TimeInterval = 180,
            absoluteLimit: TimeInterval = 600
        ) {
            self.stallLimit = stallLimit
            self.hardLimit = hardLimit
            self.absoluteLimit = absoluteLimit
        }

        /// Пределы для восстановления из сохранённого состояния.
        ///
        /// Гость приходит уже загруженным, но демон после `-incoming` заново
        /// разбирает своё состояние: в замере 13.12 он ответил через 51 с
        /// после `snapshot.restore`. Молчать про «нет ответа» на 60-й секунде
        /// здесь неправда — восстановление идёт, — поэтому тишина до 90 с, а
        /// отказ по 240 с: с запасом и с названной причиной, а не молчанием.
        public static let restoring = Limits(stallLimit: 90, hardLimit: 240)
    }

    /// Признаки того, что подъём идёт. Любое изменение — прогресс.
    public struct Progress: Equatable, Sendable {
        /// Размер `console.log` гостя. `nil` — файла ещё нет.
        public var consoleSize: UInt64?
        /// Размер `qemu.log`: движок пишет туда свои шаги и отказы.
        public var engineLogSize: UInt64?
        /// Счётчик этапа приложения: 0 — распаковка, 1 — движок запущен,
        /// 2 — ждём docker. Меняется только по делу.
        public var stage: Int
        /// Демон ответил хотя бы раз.
        public var dockerAnswered: Bool

        public init(
            consoleSize: UInt64? = nil,
            engineLogSize: UInt64? = nil,
            stage: Int = 0,
            dockerAnswered: Bool = false
        ) {
            self.consoleSize = consoleSize
            self.engineLogSize = engineLogSize
            self.stage = stage
            self.dockerAnswered = dockerAnswered
        }
    }

    /// Один замер: жив ли движок и какие признаки прогресса он оставил.
    public struct Sample: Equatable, Sendable {
        public var engineAlive: Bool
        public var exit: EngineExit?
        public var progress: Progress

        public init(engineAlive: Bool, exit: EngineExit? = nil, progress: Progress = .init()) {
            self.engineAlive = engineAlive
            self.exit = exit
            self.progress = progress
        }
    }

    public enum Verdict: Equatable, Sendable {
        /// Ждём дальше: столько секунд уже прошло.
        case waiting(seconds: Int)
        /// Тишина дольше `stallLimit`: ещё не отказ, но счётчик секунд молчать
        /// больше не может — экран говорит «нет ответа N с…».
        case stalled(seconds: Int, silent: Int)
        /// Ждать больше нечего: причина для экрана, попытку надо останавливать.
        case failed(BootFailure)
    }

    public let started: Date
    public let limits: Limits
    /// Когда последний раз появлялся признак прогресса.
    public private(set) var lastProgressAt: Date
    public private(set) var lastProgress: Progress
    /// Причина отказа, замеченная по ходу подъёма (например, строка лога).
    public private(set) var detected: BootFailure?

    public init(started: Date, limits: Limits = Limits()) {
        self.started = started
        self.limits = limits
        self.lastProgressAt = started
        self.lastProgress = Progress()
        self.detected = nil
    }

    /// Учитывает свежий замер. Возвращает `true`, если замечен прогресс.
    @discardableResult
    public mutating func observe(_ sample: Sample, at now: Date) -> Bool {
        let previous = lastProgress
        lastProgress = sample.progress

        if sample.progress.dockerAnswered, !previous.dockerAnswered {
            lastProgressAt = now
            return true
        }
        if sample.progress.stage != previous.stage {
            lastProgressAt = now
            return true
        }
        if let size = sample.progress.consoleSize, size != previous.consoleSize {
            lastProgressAt = now
            return true
        }
        if let size = sample.progress.engineLogSize, size != previous.engineLogSize {
            lastProgressAt = now
            return true
        }
        return false
    }

    /// Старое наблюдение только за консолью: оставлено читаемым для места, где
    /// других сигналов нет (юнит-тесты и разбор логов).
    @discardableResult
    public mutating func observeConsole(size: UInt64?, at now: Date) -> Bool {
        observe(Sample(engineAlive: true, progress: Progress(consoleSize: size)), at: now)
    }

    /// Причина отказа, найденная снаружи (сканер лога, проверка образа).
    /// Останавливает ожидание с первой же проверки вердикта.
    public mutating func detect(_ failure: BootFailure) {
        if detected == nil { detected = failure }
    }

    /// Сколько секунд длится ожидание на момент `now`.
    public func elapsed(at now: Date) -> Int {
        Int(max(0, now.timeIntervalSince(started)))
    }

    /// Сколько секунд тишины на момент `now`.
    public func silence(at now: Date) -> Int {
        Int(max(0, now.timeIntervalSince(lastProgressAt)))
    }

    public func verdict(at now: Date, engineAlive: Bool = true, exit: EngineExit? = nil) -> Verdict {
        if let failure = detected {
            return .failed(failure)
        }
        if !engineAlive {
            let kind: BootFailure.Kind
            switch exit {
            case .code(let value)?:
                kind = .engineExited(code: value, signal: nil)
            case .signal(let value)?:
                kind = .engineExited(code: nil, signal: value)
            case nil:
                kind = .engineExited(code: nil, signal: nil)
            }
            return .failed(BootFailure(
                kind: kind,
                detail: exit.map { "Docker завершился: \($0.description)" }
            ))
        }
        let waited = now.timeIntervalSince(started)
        let silent = now.timeIntervalSince(lastProgressAt)
        if silent >= limits.hardLimit {
            return .failed(BootFailure(
                kind: .progressTimeout(seconds: Int(limits.hardLimit)),
                detail: exitDetail(exit)
            ))
        }
        if waited >= limits.absoluteLimit {
            return .failed(BootFailure(
                kind: .tookTooLong(seconds: Int(limits.absoluteLimit)),
                detail: "ждали \(Int(waited)) с, прогресс был \(silence(at: now)) с назад"
            ))
        }
        if silent >= limits.stallLimit {
            return .stalled(seconds: elapsed(at: now), silent: Int(silent))
        }
        return .waiting(seconds: elapsed(at: now))
    }

    private func exitDetail(_ exit: EngineExit?) -> String? {
        guard let exit else { return nil }
        return "Docker: завершился (\(exit.description))"
    }
}
