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
/// Теперь у сторожа четыре срока и один источник правды — прогресс:
///
/// * нет ни одного нового признака `stallLimit` (60 с) → баннер обязан
///   сказать «нет ответа», счётчик секунд дальше молчать не имеет права;
/// * этап не менялся `stageLimit` (300 с) → `failed` с названным этапом
///   («загрузка не завершилась на этапе «демон dockerd»»): в запуске #118
///   «три минуты без прогресса» отсчитывались от начала подъёма, хотя гость
///   в это время ещё поднимал containerd;
/// * нет прогресса `hardLimit` (180 с) → `failed` с причиной;
/// * общий предел `absoluteLimit` (900 с; как раз на «грузится вечно, но
///   шевелится»).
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
        /// Сколько секунд этап может не меняться, прежде чем это отказ.
        ///
        /// Этапы (`ядро → openrc → containerd → dockerd`) считаются не от
        /// начала подъёма, а от последней смены этапа: запуск #118 объявлял
        /// «3 минуты без прогресса» на 229-й секунде, хотя гость в это время
        /// ещё поднимал containerd под интерпретатором TCI. Пять минут на один
        /// этап — с запасом к замеренной холодной загрузке (110–127 с целиком),
        /// и отказ после них называет этап, а не «Docker упал».
        public var stageLimit: TimeInterval
        /// Предел всего ожидания, даже если признаки прогресса есть.
        ///
        /// Поднят с 600 до 900 с: медленная загрузка под TCI — не отказ, пока
        /// этапы сменяются и консоль растёт. Отказ теперь говорит этап
        /// (``stageLimit``), поэтому длинное ожидание перестало быть молчаливым.
        public var absoluteLimit: TimeInterval

        public init(
            stallLimit: TimeInterval = 60,
            hardLimit: TimeInterval = 180,
            stageLimit: TimeInterval = 300,
            absoluteLimit: TimeInterval = 900
        ) {
            self.stallLimit = stallLimit
            self.hardLimit = hardLimit
            self.stageLimit = stageLimit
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

    /// Сколько этап импорта образов (`images`) может длиться без смены этапа.
    ///
    /// `ctr -n moby images import --no-unpack` с code-server ISO в Linux-госте
    /// под TCI занимает 94–141 с (замер `t_6d5df9d1`), а на медленном
    /// устройстве дольше. Пять минут этапа (`stageLimit`) объявляли отказ
    /// посреди живого импорта; пятнадцать минут — запас, а не обрыв. Тишину
    /// внутри этого времени стережёт `hardLimit`: гость печатает прогресс
    /// каждые ~5 с, и если прогресс пропал — это отказ, как и раньше.
    public static let imagesStageLimit: TimeInterval = 900
    /// Общий предел ожидания, пока идёт импорт образов: 30 минут на всё
    /// подъём вместе с ядром, OpenRC и containerd.
    public static let imagesAbsoluteLimit: TimeInterval = 1800

    /// Признаки того, что подъём идёт. Любое изменение — прогресс.
    public struct Progress: Equatable, Sendable {
        /// Размер `console.log` гостя. `nil` — файла ещё нет.
        public var consoleSize: UInt64?
        /// Размер `qemu.log`: движок пишет туда свои шаги и отказы.
        public var engineLogSize: UInt64?
        /// Этап загрузки, названный консолью гостя. Меняется только вперёд.
        public var stage: BootStage
        /// Демон ответил хотя бы раз.
        public var dockerAnswered: Bool

        public init(
            consoleSize: UInt64? = nil,
            engineLogSize: UInt64? = nil,
            stage: BootStage = .kernel,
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
    /// Когда последний раз менялся этап загрузки.
    public private(set) var lastStageAt: Date
    public private(set) var lastProgress: Progress
    /// Причина отказа, замеченная по ходу подъёма (например, строка лога).
    public private(set) var detected: BootFailure?

    public init(started: Date, limits: Limits = Limits()) {
        self.started = started
        self.limits = limits
        self.lastProgressAt = started
        self.lastStageAt = started
        self.lastProgress = Progress()
        self.detected = nil
    }

    /// Учитывает свежий замер. Возвращает `true`, если замечен прогресс.
    @discardableResult
    public mutating func observe(_ sample: Sample, at now: Date) -> Bool {
        let previous = lastProgress
        var progress = sample.progress
        // Этап идёт только вперёд: окно консоли читается хвостом, и старые
        // строки из него выпадают. Возврат на прошлый этап был бы откатом
        // правды, а не прогрессом.
        if progress.stage < previous.stage { progress.stage = previous.stage }
        lastProgress = progress

        if progress.stage != previous.stage {
            lastStageAt = now
            lastProgressAt = now
            return true
        }
        if progress.dockerAnswered, !previous.dockerAnswered {
            lastProgressAt = now
            return true
        }
        if let size = progress.consoleSize, size != previous.consoleSize {
            lastProgressAt = now
            return true
        }
        if let size = progress.engineLogSize, size != previous.engineLogSize {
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

    /// Сколько секунд этап не меняется на момент `now`.
    public func stageSilence(at now: Date) -> Int {
        Int(max(0, now.timeIntervalSince(lastStageAt)))
    }

    /// Текущий этап по последнему замеру: его показывают баннер и бейдж.
    public var stage: BootStage { lastProgress.stage }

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
        // Этап не меняется — это отказ с названным этапом, а не «Docker упал»:
        // движок в этот момент жив и грузится, а не падает.
        //
        // Импорт образов — исключение по срокам: он идёт минутами (94–141 с на
        // code-server ISO под TCI), и обрывать его по общему `stageLimit` или
        // `absoluteLimit` значит не дать образу появиться. Пока этап
        // `images`, сроки этапа и всего подъёма подняты; отсутствие прогресса
        // по-прежнему ловит `hardLimit` выше.
        let importing = lastProgress.stage == .images
        let stageLimit = importing ? max(limits.stageLimit, Self.imagesStageLimit) : limits.stageLimit
        let absoluteLimit = importing ? max(limits.absoluteLimit, Self.imagesAbsoluteLimit) : limits.absoluteLimit
        let stageSilent = now.timeIntervalSince(lastStageAt)
        if stageSilent >= stageLimit {
            return .failed(BootFailure(
                kind: .stageTimeout(stage: lastProgress.stage, seconds: Int(stageLimit)),
                detail: "ждали \(Int(waited)) с, этап держится \(Int(stageSilent)) с"
            ))
        }
        if waited >= absoluteLimit {
            return .failed(BootFailure(
                kind: .tookTooLong(seconds: Int(absoluteLimit)),
                detail: "ждали \(Int(waited)) с, прогресс был \(silence(at: now)) с назад, этап «\(lastProgress.stage)»"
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
