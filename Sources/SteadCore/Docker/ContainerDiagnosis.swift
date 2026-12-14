// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что сказать человеку о контейнере вместо сырого вывода Docker.
///
/// Три вопроса, на которые карточка и экран контейнера обязаны отвечать
/// словами: почему процесс не запустился (чаще всего — образ собран для другой
/// архитектуры), почему контейнер завершился (штатно или с падением) и почему
/// ссылка на сервис не открывается. Правила живут здесь, а не во вьюхах: у них
/// есть тесты, и текст один на все экраны.
public enum ContainerDiagnosis {
    /// Признаки того, что бинарник не для этой архитектуры.
    ///
    /// Docker пишет `exec /bin/sh: exec format error` (`/bin/sh` — то, что
    /// запускали), ядро гостя — `Exec format error`, binfmt — `cannot execute
    /// binary file`. Регистр не важен: сравниваем в нижнем.
    static let foreignArchitectureMarks = [
        "exec format error",
        "cannot execute binary file"
    ]

    /// В логе видно, что процесс не запустился из-за архитектуры.
    public static func isForeignArchitecture(log: String) -> Bool {
        let text = log.lowercased()
        return foreignArchitectureMarks.contains { text.contains($0) }
    }

    /// Объяснение вместо сырой строки. `nil` — в логе нет признаков чужой
    /// архитектуры, объяснять нечего.
    public static func explain(log: String, image: String) -> LocalizedMessage? {
        guard isForeignArchitecture(log: log) else { return nil }
        let reference = image.isEmpty
            ? LocalizedMessage.text("container.architecture.subject")
            : LocalizedMessage("container.architecture.subject.image", .text(image))
        return LocalizedMessage("container.architecture.explain", .message(reference))
    }

    /// Код выхода из поля `Status` докера: `Exited (137) 5 minutes ago`.
    ///
    /// Список контейнеров отдаёт код только этой строкой; отдельный `inspect`
    /// ради одной цифры — лишний запрос к демону на каждую карточку.
    public static func exitCode(fromStatus status: String?) -> Int? {
        guard let status, status.hasPrefix("Exited") else { return nil }
        guard let open = status.firstIndex(of: "("),
              let close = status[open...].firstIndex(of: ")") else { return nil }
        return Int(status[status.index(after: open)..<close].trimmingCharacters(in: .whitespaces))
    }

    /// Причина завершения одной строкой для карточки. `nil` — контейнер жив,
    /// ещё не запускался или остановлен человеком: говорить нечего.
    ///
    /// Для busybox без команды «завершился, код 0» — нормальный ответ: он
    /// отработал и вышел, а не сломался.
    public static func stoppedReason(state: ContainerStatus?, status: String?) -> LocalizedMessage? {
        guard let state else { return nil }
        switch state {
        case .exited:
            guard let code = exitCode(fromStatus: status) else { return .text("container.state.exited") }
            return code == 0
                ? LocalizedMessage("container.state.exited.code", .number(0))
                : LocalizedMessage("container.state.crashed.code", .number(code))
        case .dead:
            return .text("container.state.dead")
        case .running, .restarting, .paused, .created, .removing:
            return nil
        }
    }

    /// Разбор завершения контейнера: причина словами (сообщение ядра),
    /// объяснение архитектуры (если в логе есть признак) и хвост лога.
    ///
    /// Части остаются частями: слова выбирает приложение, лог приходит как есть —
    /// склеивать их в ядре значило бы решать за экран, где стоит перевод, а где
    /// техническая строка.
    public struct FailureDetail: Equatable, Sendable {
        public let reason: LocalizedMessage
        public let explanation: LocalizedMessage?
        public let log: String

        public init(reason: LocalizedMessage, explanation: LocalizedMessage?, log: String) {
            self.reason = reason
            self.explanation = explanation
            self.log = log
        }
    }

    /// Подробности для экрана контейнера: код выхода, объяснение (если причина
    /// известна) и последние непустые строки лога.
    ///
    /// `nil` — контейнер жив: экран показывает лог, а не разбор.
    public static func failureDetails(
        state: ContainerStatus?,
        status: String?,
        log: String,
        image: String = "",
        lastLines: Int = 3
    ) -> FailureDetail? {
        guard let state, state == .exited || state == .dead else { return nil }
        let head = stoppedReason(state: state, status: status) ?? .text("container.state.exited")
        guard let code = exitCode(fromStatus: status), code != 0 || state == .dead else {
            // Код 0 — штатное завершение: лог не «причина», а просто вывод.
            return FailureDetail(reason: head, explanation: nil, log: "")
        }
        let tail = log
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(lastLines)
            .joined(separator: "\n")
        return FailureDetail(
            reason: head,
            explanation: explain(log: log, image: image),
            log: tail
        )
    }

    /// Почему «Открыть в браузере» недоступно. `nil` — контейнер работает и
    /// порт опубликован, открывать есть что.
    ///
    /// Иконка появлялась у работающего контейнера без опубликованного порта:
    /// нажать её было можно, а открывать — нечего.
    public static func browserUnavailability(state: ContainerStatus?, hostPort: Int?) -> LocalizedMessage? {
        guard state?.isRunning == true else { return .text("container.browser.not.running") }
        guard hostPort != nil else { return .text("container.browser.no.port") }
        return nil
    }
}
