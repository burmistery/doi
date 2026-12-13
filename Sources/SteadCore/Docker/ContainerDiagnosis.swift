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
    public static func explain(log: String, image: String) -> String? {
        guard isForeignArchitecture(log: log) else { return nil }
        let reference = image.isEmpty ? "образ" : "образ «\(image)»"
        return "\(reference) собран для другой архитектуры (обычно amd64), а устройство — arm64. "
            + "Такой образ здесь не запустится: нужна arm64-сборка (другой тег образа)."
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
    public static func stoppedReason(state: ContainerStatus?, status: String?) -> String? {
        guard let state else { return nil }
        switch state {
        case .exited:
            guard let code = exitCode(fromStatus: status) else { return "завершился" }
            return code == 0 ? "завершился, код 0" : "упал, код \(code)"
        case .dead:
            return "упал: демон не смог остановить процессы"
        case .running, .restarting, .paused, .created, .removing:
            return nil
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
    ) -> String? {
        guard let state, state == .exited || state == .dead else { return nil }
        let head = stoppedReason(state: state, status: status) ?? "завершился"
        guard let code = exitCode(fromStatus: status), code != 0 || state == .dead else {
            // Код 0 — штатное завершение: лог не «причина», а просто вывод.
            return head
        }
        var parts = [head]
        if let explanation = explain(log: log, image: image) {
            parts.append(explanation)
        }
        let tail = log
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(lastLines)
        if !tail.isEmpty {
            parts.append(tail.joined(separator: "\n"))
        }
        return parts.joined(separator: "\n")
    }

    /// Почему «Открыть в браузере» недоступно. `nil` — контейнер работает и
    /// порт опубликован, открывать есть что.
    ///
    /// Иконка появлялась у работающего контейнера без опубликованного порта:
    /// нажать её было можно, а открывать — нечего.
    public static func browserUnavailability(state: ContainerStatus?, hostPort: Int?) -> String? {
        guard state?.isRunning == true else { return "контейнер не работает" }
        guard hostPort != nil else { return "порт не опубликован" }
        return nil
    }
}
