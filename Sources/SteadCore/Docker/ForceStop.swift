// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Почему контейнер не встал даже после жёсткой остановки.
///
/// Причина называется словами и с кодом: владелец видел «Docker не отвечает»
/// без объяснения и не знал, ждать, пересоздавать или перезапускать среду.
public enum StopRefusal: Equatable, Sendable {
    /// Демон не ответил на команду за отведённый срок.
    case noAnswer(command: String, seconds: TimeInterval)
    /// Демон ответил отказом.
    case refused(command: String, status: Int)
    /// SIGKILL доставлен, а контейнер продолжает работать.
    case stillRunning
    /// Демон не отвечает ни на что: вопрос не в контейнере, а в движке.
    case engineNotAnswering

    /// Что показать человеку рядом с кнопкой «Пересоздать».
    public var message: LocalizedMessage {
        switch self {
        case .noAnswer(let command, let seconds):
            return LocalizedMessage(
                "stop.refusal.noAnswer",
                .text(command),
                .number(Int(seconds.rounded()))
            )
        case .refused(let command, let status):
            return LocalizedMessage("stop.refusal.refused", .text(command), .number(status))
        case .stillRunning:
            return .text("stop.refusal.stillRunning")
        case .engineNotAnswering:
            return .text("stop.refusal.engineNotAnswering")
        }
    }

    /// Движок не отвечает: лечится перезапуском среды, а не пересозданием.
    public var needsEngineRestart: Bool {
        self == .engineNotAnswering
    }
}

/// Чем кончилась принудительная остановка.
public enum ForceStopVerdict: Equatable, Sendable {
    /// Контейнер встал (или уже стоял): карточка показывает «Запустить».
    case stopped
    /// Не встал: причина, кнопка «Пересоздать» вместо «Остановить».
    case failed(StopRefusal)
}

/// Одна попытка остановки: что послали, что пришло и сколько это заняло.
///
/// Строка журнала собирается из неё: команда, код и время на каждую попытку —
/// требование разбора «почему не встал» без догадок.
public struct StopAttempt: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        /// Демон ответил успехом (2xx).
        case ok
        /// Демон отказал — код ответа.
        case status(Int)
        /// Ответа не было за срок.
        case timedOut
        /// Связь оборвалась (сокет, hostfwd, отмена).
        case failed
    }

    /// Команда так, как она выглядит в `docker` (`kill --signal KILL`, `rm -f`).
    public var command: String
    public var outcome: Outcome
    /// Сколько заняла попытка (у таймаута — сам срок).
    public var seconds: TimeInterval

    public init(command: String, outcome: Outcome, seconds: TimeInterval) {
        self.command = command
        self.outcome = outcome
        self.seconds = seconds
    }

    /// Код ответа словами каталога: «выполнено», «код 409», «нет ответа за 10 с».
    public var code: LocalizedMessage {
        switch outcome {
        case .ok:
            return .text("stop.code.ok")
        case .status(let status):
            return LocalizedMessage("stop.code.status", .number(status))
        case .timedOut:
            return LocalizedMessage("stop.code.timeout", .number(Int(seconds.rounded())))
        case .failed:
            return .text("stop.code.no.connection")
        }
    }
}

/// Итог принудительной остановки: вердикт и журнал каждой попытки.
public struct ForceStopReport: Equatable, Sendable {
    public var verdict: ForceStopVerdict
    public var attempts: [StopAttempt]

    public init(verdict: ForceStopVerdict, attempts: [StopAttempt]) {
        self.verdict = verdict
        self.attempts = attempts
    }
}

/// Принудительная остановка: SIGKILL → `rm -f` → проверка движка.
///
/// Порядок задан ценой отказа, а не красотой:
///
/// 1. `kill --signal KILL` с жёстким сроком — жёсткий стоп обязан срабатывать;
/// 2. ответа нет или контейнер всё равно работает — `rm -f`: он снимает и
///    контейнер в `Removal In Progress`, и залипшее состояние;
/// 3. не вышло и это — спрашиваем движок о нём самом (`ping`): молчащий демон
///    лечится перезапуском среды, а не пересозданием контейнера.
///
/// Шаги приходят замыканиями: ядро не знает про QEMU и `hostfwd`, а проверки
/// подставляют зависший демон вместо настоящего.
public struct ForceStop: Sendable {
    /// Срок одного вызова демона. Десять секунд — с запасом на медленный TCI и
    /// без риска держать кнопку минутами.
    public static let callTimeout: TimeInterval = 10
    /// Сколько ждём выхода после SIGKILL, прежде чем пробовать `rm -f`.
    public static let exitTimeout: TimeInterval = 5

    public typealias Step = @Sendable () async throws -> Void
    public typealias Probe = @Sendable () async throws -> Bool

    private let kill: Step
    private let remove: Step
    private let isRunning: Probe
    private let ping: Step
    private let callTimeout: TimeInterval
    private let exitTimeout: TimeInterval

    public init(
        callTimeout: TimeInterval = ForceStop.callTimeout,
        exitTimeout: TimeInterval = ForceStop.exitTimeout,
        kill: @escaping Step,
        remove: @escaping Step,
        isRunning: @escaping Probe,
        ping: @escaping Step
    ) {
        self.callTimeout = callTimeout
        self.exitTimeout = exitTimeout
        self.kill = kill
        self.remove = remove
        self.isRunning = isRunning
        self.ping = ping
    }

    public func run() async -> ForceStopReport {
        var attempts: [StopAttempt] = []

        // 1. Жёсткий стоп. `docker kill --signal KILL` не ждёт вежливости
        //    процесса: встать он обязан.
        let killCommand = "kill --signal KILL"
        let killed = await attempt(killCommand, kill)
        attempts.append(killed.attempt)
        var refusal: StopRefusal
        switch killed.outcome {
        case .ok:
            if await exited() {
                return ForceStopReport(verdict: .stopped, attempts: attempts)
            }
            // SIGKILL доставлен, а контейнер работает: процесс в `D`-состоянии
            // или демон потерял его. Снять это может только удаление.
            refusal = .stillRunning
        case .status(304), .status(409):
            // 304 «уже остановлен», 409 «не работает» — вставать нечему.
            return ForceStopReport(verdict: .stopped, attempts: attempts)
        case .status(let status):
            refusal = .refused(command: killCommand, status: status)
        case .timedOut, .failed:
            refusal = .noAnswer(command: killCommand, seconds: callTimeout)
        }

        // 2. Эскалация: `rm -f`. Даже если демон молчал на `kill`, удаление
        //    снимает контейнер целиком — данные в папках остаются.
        let removeCommand = "rm -f"
        let removed = await attempt(removeCommand, remove)
        attempts.append(removed.attempt)
        switch removed.outcome {
        case .ok, .status(404):
            return ForceStopReport(verdict: .stopped, attempts: attempts)
        case .status(let status):
            refusal = .refused(command: removeCommand, status: status)
        case .timedOut, .failed:
            refusal = .noAnswer(command: removeCommand, seconds: callTimeout)
        }

        // 3. Движок: если он не отвечает даже на `ping`, дело не в контейнере —
        //    среду надо перезапускать.
        let pinged = await attempt("ping", ping)
        attempts.append(pinged.attempt)
        guard case .ok = pinged.outcome else {
            return ForceStopReport(verdict: .failed(.engineNotAnswering), attempts: attempts)
        }
        return ForceStopReport(verdict: .failed(refusal), attempts: attempts)
    }

    /// Один вызов со сроком: и попытка для журнала, и её итог.
    private func attempt(
        _ command: String,
        _ step: @escaping Step
    ) async -> (outcome: StopAttempt.Outcome, attempt: StopAttempt) {
        let started = ContinuousClock.now
        do {
            try await CallDeadline.run(seconds: callTimeout) { try await step() }
            let seconds = Self.elapsed(since: started)
            return (.ok, StopAttempt(command: command, outcome: .ok, seconds: seconds))
        } catch {
            let outcome = Self.outcome(for: error, callTimeout: callTimeout)
            // У таймаута время — сам срок: часы гонки могли сработать на
            // несколько миллисекунд раньше планировщика, и «9,98 с» в журнале
            // читалось бы как «почти успел».
            let seconds = outcome == .timedOut ? callTimeout : Self.elapsed(since: started)
            return (outcome, StopAttempt(command: command, outcome: outcome, seconds: seconds))
        }
    }

    /// Ждём, что контейнер перестал работать. `false` — работает или ответа нет.
    private func exited() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(exitTimeout)
        while true {
            if let running = try? await CallDeadline.run(seconds: callTimeout, isRunning),
               running == false {
                return true
            }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    /// Чем был отказ вызова: срок, код ответа или оборванная связь.
    ///
    /// Открыт наружу: мягкая остановка в приложении переводит свой отказ тем
    /// же правилом, чтобы строка журнала у обеих ступеней выглядела одинаково.
    public static func outcome(for error: Error, callTimeout: TimeInterval) -> StopAttempt.Outcome {
        if error is CallTimeout { return .timedOut }
        if let docker = error as? DockerClientError,
           case .unexpectedStatus(let code, _) = docker {
            return .status(code)
        }
        if let url = error as? URLError {
            return url.code == .timedOut ? .timedOut : .failed
        }
        return .failed
    }

    private static func elapsed(since start: ContinuousClock.Instant) -> TimeInterval {
        let duration = ContinuousClock.now - start
        return TimeInterval(duration.components.seconds)
            + TimeInterval(duration.components.attoseconds) / 1e18
    }
}
