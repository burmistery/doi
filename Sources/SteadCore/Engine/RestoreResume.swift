// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Чем кончилось восстановление: гость уже шёл или его пришлось снимать с паузы.
///
/// Слово важнее описания: `paused→cont` в журнале говорит, что пауза была и мы
/// её сняли, `running` — что снимок пришёл в рабочем состоянии. Без этого «ok»
/// не отличить честное восстановление от восстановления с исправлением.
public enum RestoreResumeWay: String, Equatable, Sendable, CaseIterable {
    /// Состояние загрузилось, гость уже выполнял код.
    case running
    /// Состояние загрузилось в паузе: её снял наш `cont`.
    case resumedFromPause = "paused→cont"

    /// Как это называется в строке журнала.
    public var token: String { rawValue }
}

/// Почему гость так и не пошёл после восстановления.
///
/// Каждая причина называет факт, а не «не удалось»: `query-status` в тексте —
/// это улика из QMP, по которой видно, что именно мы увидели (`paused`).
public enum RestoreStall: Error, Equatable, Sendable {
    /// QMP не ответил вовсе: спросить состояние нечем.
    case noAnswer(seconds: Int)
    /// Состояние всё ещё грузится: `inmigrate`/`postmigrate` дольше предела.
    case stillLoading(seconds: Int)
    /// Гость стоит в паузе, и повторы `cont` её не сняли.
    case stuckInPause(status: String, attempts: Int)
    /// Гость в состоянии, из которого восстановление не продолжается
    /// (`guest-panicked`, `shutdown`, `io-error`…).
    case guestState(String)

    /// Короткий код для «Подробностей» и разбора журнала.
    public var code: String {
        switch self {
        case .noAnswer: "no-answer"
        case .stillLoading: "loading"
        case .stuckInPause: "paused"
        case .guestState: "guest-state"
        }
    }

    /// Причина словами: её видит человек и по ней ищут в журнале.
    public var reason: LocalizedMessage {
        switch self {
        case .noAnswer(let seconds):
            LocalizedMessage(
                "journal.restore.no.answer",
                .message(LocalizedMessage("unit.seconds", .number(seconds)))
            )
        case .stillLoading(let seconds):
            LocalizedMessage(
                "journal.restore.still.loading",
                .message(LocalizedMessage("unit.seconds", .number(seconds)))
            )
        case .stuckInPause(let status, let attempts):
            LocalizedMessage(
                "journal.restore.stuck.in.pause",
                .text(status),
                .number(attempts)
            )
        case .guestState(let status):
            LocalizedMessage("journal.restore.guest.state", .text(status))
        }
    }
}

extension RestoreStall: LocalizedMessageError {
    public var message: LocalizedMessage { reason }
}

/// Что сделали и что видели: строка журнала собирается из этого.
public struct RestoreResumeReport: Equatable, Sendable {
    public var way: RestoreResumeWay
    /// След по порядку: состояния из `query-status` и наши команды.
    public var trail: [String]

    public init(way: RestoreResumeWay, trail: [String] = []) {
        self.way = way
        self.trail = trail
    }
}

/// Правило «гость после восстановления обязан идти».
///
/// Снимок снимается с машины, поставленной на паузу: только так память не
/// меняется, пока её пишут в файл. Вместе с памятью QEMU пишет и состояние
/// машины — то есть `paused`. `-incoming` поднимает в нём же: гость **стоит**,
/// VCPU не запускались, и `dockerd` не ответит ни через 90, ни через 135 секунд
/// (запуск #104, 13.12). Поэтому после `loadvm` паузу снимают явно (`cont`), а
/// не надеются, что она сойдёт сама.
///
/// Здесь только правило: «что делать по свежему `query-status`». Сам опрос,
/// `cont` и сон между попытками — у вызывающего (`QEMUEngineHost`), поэтому
/// поведение проверяется на Linux без телефона и без QEMU.
public struct RestoreResume: Equatable, Sendable {
    public struct Limits: Equatable, Sendable {
        /// Сколько ждём, пока состояние загрузится (`inmigrate` → `paused`).
        /// Замер 13.12: гигабайт памяти разбирается быстрее секунды, 30 с —
        /// предел для медленной флеш-памяти, а не рабочий срок.
        public var loadLimit: TimeInterval
        /// Сколько ждём первого ответа QMP вообще.
        ///
        /// Монитор отвечает приветствием, как только запустился главный цикл, —
        /// это доли секунды. 15 с здесь запас на медленный старт библиотеки, а
        /// не рабочий срок: держать очередь движка дольше незачем, гость в это
        /// время не отвечает и по делу не работает.
        public var answerLimit: TimeInterval
        /// Сколько раз посылаем `cont`, если гость остаётся в паузе.
        public var resumeAttempts: Int
        /// Пауза между повторами `cont`: у QEMU команда асинхронная.
        public var attemptGap: TimeInterval
        /// Сколько ждём `running` после последнего `cont`.
        public var confirmLimit: TimeInterval
        /// Шаг опроса монитора.
        public var pollInterval: TimeInterval

        public init(
            loadLimit: TimeInterval = 30,
            answerLimit: TimeInterval = 15,
            resumeAttempts: Int = 3,
            attemptGap: TimeInterval = 1,
            confirmLimit: TimeInterval = 5,
            pollInterval: TimeInterval = 0.2
        ) {
            self.loadLimit = loadLimit
            self.answerLimit = answerLimit
            self.resumeAttempts = resumeAttempts
            self.attemptGap = attemptGap
            self.confirmLimit = confirmLimit
            self.pollInterval = pollInterval
        }
    }

    public enum Verdict: Equatable, Sendable {
        /// Ничего не делаем, ждём дальше.
        case waiting
        /// Гость стоит в паузе: послать `cont` (номер попытки — для журнала).
        case resume(attempt: Int)
        /// Гость идёт: восстановление доказано.
        case arrived(RestoreResumeReport)
        /// Дальше ждать нечего: причина отказа.
        case gaveUp(RestoreStall)
    }

    public let limits: Limits
    /// Когда мы впервые спросили состояние.
    public private(set) var started: Date?
    /// Сколько раз уже посылали `cont`.
    public private(set) var resumes = 0
    private var lastResumeAt: Date?
    private var trail: [String] = []
    private var lastStatus: String?

    /// Состояния, в которых состояние ещё разбирается: `cont` здесь отвергнут
    /// («in the middle of incoming migration»), поэтому ждём и не трогаем.
    static let transitional: Set<String> = [
        "inmigrate", "postmigrate", "finish-migrate", "prelaunch", "save-vm",
        "restore-vm", "setup", "finish-migrate-incoming",
    ]

    /// Состояния, в которых гость стоит, а не сломан: `cont` их снимает.
    static let stopped: Set<String> = ["paused", "suspended", "debug", "watchdog"]

    public init(limits: Limits = Limits()) {
        self.limits = limits
    }

    /// Учитывает свежий `query-status`. `nil` — монитор не ответил.
    public mutating func observe(status rawStatus: String?, at now: Date) -> Verdict {
        if started == nil { started = now }
        let began = started ?? now

        guard let status = normalise(rawStatus) else {
            let waited = now.timeIntervalSince(began)
            if waited >= limits.answerLimit {
                return .gaveUp(.noAnswer(seconds: Int(waited)))
            }
            return .waiting
        }
        note(status)

        if status == "running" {
            return .arrived(RestoreResumeReport(
                way: resumes == 0 ? .running : .resumedFromPause,
                trail: trail
            ))
        }

        if Self.transitional.contains(status) {
            let waited = now.timeIntervalSince(began)
            if waited >= limits.loadLimit {
                return .gaveUp(.stillLoading(seconds: Int(waited)))
            }
            return .waiting
        }

        if Self.stopped.contains(status) {
            // После `cont` QEMU отвечает «running» не мгновенно: даём команде
            // дойти, прежде чем решать, что она не сработала.
            if let last = lastResumeAt, now.timeIntervalSince(last) < limits.attemptGap {
                return .waiting
            }
            if resumes >= limits.resumeAttempts {
                if let last = lastResumeAt, now.timeIntervalSince(last) < limits.confirmLimit {
                    return .waiting
                }
                return .gaveUp(.stuckInPause(status: status, attempts: resumes))
            }
            resumes += 1
            lastResumeAt = now
            trail.append("cont #\(resumes)")
            return .resume(attempt: resumes)
        }

        // `guest-panicked`, `shutdown`, `io-error`, `internal-error`… —
        // восстановление продолжать нечем, и повтор `cont` не поможет.
        return .gaveUp(.guestState(status))
    }

    private func normalise(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    /// След без повторов: длинная серия одинаковых ответов не должна
    /// превращать строку журнала в список одного и того же слова.
    private mutating func note(_ status: String) {
        guard status != lastStatus else { return }
        lastStatus = status
        trail.append(status)
    }
}
