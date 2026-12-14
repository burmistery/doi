// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// «Docker по требованию»: сам не поднимается, поднимается под первый контейнер
/// и гаснет, когда остановлен последний.
///
/// Решение владельца: «Не делать запуск docker автоматически при открытии
/// приложения… docker запускается только при запуске первого контейнера и
/// выключается, если последний контейнер закрылся».
///
/// Правила живут здесь, а не в модели экрана: «поднимать или нет» и «гасить или
/// нет» проверяются тестом, а не прогоном на телефоне. Цена ошибки в обе стороны
/// высокая — лишний подъём ВМ на каждое открытие приложения (минуты ожидания и
/// разряд батареи) против никогда не выключенной ВМ и холодной загрузки там, где
/// хватило бы восстановления из снимка.
public enum EngineDemand {
    /// Пауза между «последний контейнер остановлен» и выключением Docker.
    ///
    /// Владелец просил короткую паузу, «чтобы не перезапускать при быстрых
    /// действиях»: остановил один контейнер, чтобы сразу запустить другой, —
    /// Docker остаётся поднятым. Минута перекрывает любое действие в интерфейсе
    /// (остановка под TCI отвечает за секунды) и не держит ВМ включённой дольше,
    /// чем нужно для снимка состояния.
    public static let idleStopDelay: TimeInterval = 60

    // MARK: - Открытие приложения

    /// Что показывает приложение, когда его открыли.
    public enum OnLaunch: Equatable, Sendable {
        /// Docker не запускаем: списки — из хранилища iPhone, состояние —
        /// «Docker не запущен».
        case idle
        /// Docker ещё ни разу не доходил до готовности: сверху постоянный баннер
        /// «Docker ещё не настроен — запустить настройку».
        case setupBanner
    }

    /// Автозапуска нет ни при какой настройке по умолчанию.
    ///
    /// Константа, а не вычисление: единственный вход в подъём ВМ — действие
    /// человека (первый контейнер, кнопка «Запустить Docker», настройка). Если
    /// когда-нибудь появится настройка «запускать сразу», она обязана быть
    /// выключенной — на это и опирается тест.
    public static let autostartOnLaunch = false

    /// - Parameter configured: Docker хотя бы раз доходил до готовности (есть
    ///   базовая точка отката или прошлый успешный запуск).
    public static func onLaunch(configured: Bool) -> OnLaunch {
        configured ? .idle : .setupBanner
    }

    // MARK: - Запуск контейнера

    /// Что сделать с Docker перед запуском контейнера.
    public enum BeforeStart: Equatable, Sendable {
        /// Docker работает: контейнер запускается сразу.
        case reuse
        /// Docker выключен: поднять его, дождаться демона, затем контейнер.
        case startNow
        /// Гость на паузе (приложение было в фоне): снять паузу и дождаться.
        case resume
        /// Docker уже поднимается: дождаться готовности, второй раз не запускать.
        case waitForBoot
    }

    public static func beforeStart(_ state: EngineState) -> BeforeStart {
        switch state {
        case .ready:
            return .reuse
        case .stopped, .failed:
            // Отказ прошлой попытки — не повод отказывать человеку: кнопка
            // «Запустить» у карточки и есть новая попытка.
            return .startNow
        case .paused:
            return .resume
        case .preparing, .booting:
            return .waitForBoot
        }
    }

    // MARK: - Окно простоя

    /// Строка «Состояние», пока идёт пауза перед выключением.
    ///
    /// Владелец: «пока идёт окно, в окне «Состояние» показывать «остановлю
    /// через N с» с кнопкой «Остановить сейчас»». Слова живут здесь, чтобы
    /// экран не придумывал свою формулировку того же отсчёта.
    public static func idleStopLabel(remaining: Int) -> LocalizedMessage {
        remaining > 0
            ? LocalizedMessage("engine.idle.stop.remaining", .number(remaining))
            : .text("engine.idle.stop.now")
    }

    // MARK: - Отказ Docker при запуске контейнера

    /// Ошибка запуска контейнера, когда виноват не контейнер, а Docker.
    ///
    /// Владелец: «если Docker не может подняться — контейнер не «висит в
    /// очереди» молча: понятная ошибка с причиной и кнопкой «Повторить»».
    /// Поэтому отказ среды приезжает на карточку тем же путём, что и отказ
    /// контейнера, но своим родом: `blamesEnvironment` говорит, что лечить
    /// контейнер (пересоздавать, сбрасывать данные) бессмысленно.
    public static func environmentFailure(reason: LocalizedMessage, details: String) -> StartFailure {
        // Причина — одна строка: карточка показывает её строкой состояния, а не
        // простынёй. Полный текст остаётся в «Подробностях».
        StartFailure(
            kind: .environmentUnavailable,
            reason: reason,
            advice: .text("start.failure.advice.raise.docker"),
            details: details
        )
    }

    /// Показывать ли на карточке «Повторить» вместо лечения контейнера.
    ///
    /// Отказ среды лечится подъёмом Docker, а не пересозданием контейнера:
    /// «Пересоздать» на лежащей среде — это второй отказ подряд.
    public static func offersRetry(_ kind: StartFailure.Kind?) -> Bool {
        kind == .environmentUnavailable
    }
}

/// Отсчёт «последний контейнер остановлен → выключить Docker».
///
/// Отдельный тип, а не таймер внутри модели: правило «когда гасить» должно
/// проверяться тестом. Ошибка в одну сторону — Docker выключается между двумя
/// контейнерами одного действия и поднимается снова (минута на пустом месте), в
/// другую — ВМ живёт всю сессию и жжёт батарею без работы.
public struct IdleStop: Equatable, Sendable {
    /// Сколько ждём, прежде чем гасить.
    public var delay: TimeInterval
    /// Начало отсчёта. `nil` — гасить нечего: есть работающие контейнеры или
    /// Docker не работает вовсе.
    public private(set) var idleSince: Date?

    public init(delay: TimeInterval = EngineDemand.idleStopDelay) {
        self.delay = max(0, delay)
    }

    /// Контейнер работает: отсчёт снимается. Быстрое действие — не повод гасить.
    public mutating func cancel() {
        idleSince = nil
    }

    /// Работающих контейнеров нет: начать отсчёт, если Docker работает.
    ///
    /// Повторный вызов отсчёт не сдвигает: иначе регулярное обновление списка
    /// (раз в 15 с) откладывало бы выключение до бесконечности.
    public mutating func arm(at now: Date, engine: EngineState) {
        guard engine == .ready else {
            idleSince = nil
            return
        }
        guard idleSince == nil else { return }
        idleSince = now
    }

    /// Момент выключения: по нему живёт таймер модели, он же называется в журнале.
    public var deadline: Date? {
        idleSince.map { $0.addingTimeInterval(delay) }
    }

    /// Пора гасить Docker: он работает, работающих контейнеров нет и пауза прошла.
    ///
    /// `activeOperations` — идут импорт, скачивание или создание контейнера.
    /// Пока они идут, таймер простоя не имеет права выключить движок: в
    /// запуске #9 он выстрелил прямо во время `docker load`.
    public func shouldStop(
        at now: Date,
        engine: EngineState,
        runningContainers: Int,
        activeOperations: Int = 0
    ) -> Bool {
        guard engine == .ready, runningContainers == 0, activeOperations == 0, let deadline else {
            return false
        }
        return now >= deadline
    }

    /// Сколько секунд осталось до выключения. `nil` — отсчёт не идёт (Docker
    /// выключен, работают контейнеры или пауза ещё не начиналась).
    ///
    /// Секунды считаются вверх, а не «сколько целых прошло»: в окне «Состояние»
    /// «остановлю через 0 с» не должно появляться за долю секунды до настоящего
    /// выключения — по этой строке человек решает, жать ли «Остановить сейчас».
    public func remaining(at now: Date) -> Int? {
        guard let deadline else { return nil }
        return max(0, Int(deadline.timeIntervalSince(now).rounded(.up)))
    }
}

/// Одна строка состояния Docker для всех вкладок.
///
/// Индикатор показывает **фактическое** состояние, а не намерение интерфейса:
/// `.ready` без ответа демона — это «Ошибка: Docker не отвечает», а не
/// «работает». Слова, цифры и цвет подбираются здесь, чтобы вкладки не
/// придумывали свои формулировки одного и того же состояния.
public enum EngineStatus: Equatable, Sendable {
    case running
    case stopped
    /// Гость на паузе: приложение ушло в фон, VCPU стоят.
    case paused
    /// Идёт подъём; `seconds` — сколько уже ждём демона.
    case starting(seconds: Int?)
    /// Docker выключается: пауза, снимок состояния, выход движка.
    case stopping
    /// Шлюз готовности закрыт: восстановление и сбор состояния, операции
    /// недоступны. `phase` — этап словами («возврат из паузы», «сбор состояния»).
    case syncing(phase: LocalizedMessage)
    case failed(reason: LocalizedMessage)

    /// - Parameters:
    ///   - state: состояние движка, которым живёт приложение.
    ///   - seconds: сколько идёт подъём (`nil` — секундомера ещё нет).
    ///   - daemonAnswers: демон ответил на последний запрос. `false` при
    ///     `.ready` — это отказ, а не работа. Решает не одна проба, а порог
    ///     (``DaemonHealth``): сюда приходит уже сглаженный ответ.
    ///   - operationInProgress: идёт операция с движком (запуск контейнера,
    ///     подъём среды). Пока она идёт, молчание — это «занят», а не «не
    ///     отвечает»: `docker run` держит демон, и ответ не успевает.
    ///   - stoppingEngine: Docker гасится прямо сейчас.
    ///   - failure: причина отказа словами для строки `Ошибка: …`.
    public static func of(
        state: EngineState,
        seconds: Int? = nil,
        daemonAnswers: Bool = true,
        operationInProgress: Bool = false,
        stoppingEngine: Bool = false,
        failure: LocalizedMessage? = nil,
        gatePhase: LocalizedMessage? = nil
    ) -> EngineStatus {
        // Шлюз готовности важнее состояния движка: пока он закрыт, интерфейс
        // честно говорит «Получаю состояние…» с этапом, а не «Запускается…».
        if let gatePhase { return .syncing(phase: gatePhase) }
        if stoppingEngine { return .stopping }
        switch state {
        case .ready:
            guard !daemonAnswers else { return .running }
            // Операция идёт — движок занят ею: «Запускается…» вместо приговора
            // «не отвечает», который через секунду сменился бы на «работает».
            return operationInProgress
                ? .starting(seconds: seconds)
                : .failed(reason: .text("engine.failure.no.answer"))
        case .stopped:
            return .stopped
        case .paused:
            return .paused
        case .preparing, .booting:
            return .starting(seconds: seconds)
        case .failed:
            return .failed(reason: failure ?? .text("engine.failure.not.started"))
        }
    }

    /// Строка индикатора — ровно те слова, что назвал владелец.
    public var title: LocalizedMessage {
        switch self {
        case .running:
            return .text("engine.status.running")
        case .stopped:
            return .text("engine.status.stopped")
        case .paused:
            return .text("engine.status.paused")
        case .starting(let seconds):
            guard let seconds else { return .text("engine.status.starting") }
            return LocalizedMessage("engine.status.starting.seconds", .number(seconds))
        case .stopping:
            return .text("engine.status.stopping")
        case .syncing(let phase):
            return LocalizedMessage("engine.status.collecting.phase", .message(phase))
        case .failed(let reason):
            return LocalizedMessage("engine.status.failed", .message(reason))
        }
    }

    /// Короткая подпись для панели навигации: там места меньше, чем в полосе.
    ///
    /// Длинная причина отказа (`Ошибка: Docker не отвечает`) в панели не
    /// помещается: рядом стоят «+», меню и «Запустить». Поэтому в индикаторе
    /// одно слово, а причина целиком — в окне «Состояние» и в подписи для
    /// VoiceOver.
    public var stripTitle: LocalizedMessage {
        if case .failed = self { return .text("engine.status.failed.short") }
        if case .syncing = self { return ReadinessGate.stripTitle }
        return title
    }

    /// Кнопка «Запустить» у индикатора: только у выключенного Docker.
    ///
    /// Пока Docker работает, поднимать нечего; во время подъёма — рано; у отказа
    /// кнопка живёт в окне «Состояние», где рядом стоит причина.
    public var offersStart: Bool { self == .stopped }

    /// Docker работает и готов обслуживать контейнеры.
    public var isRunning: Bool { self == .running }

    /// Причина отказа для окна «Состояние»: `nil` — отказа нет.
    public var failureReason: LocalizedMessage? {
        if case .failed(let reason) = self { return reason }
        return nil
    }
}
