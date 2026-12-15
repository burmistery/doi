// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Почему контейнер не запустился — словами, которые можно показать человеку.
///
/// Ошибка запуска — не повод убирать контейнер: у него могут быть данные.
/// Поэтому у карточки три выхода: «Пересоздать», «Сбросить состояние» и
/// «Подробности» с сырым текстом попытки. Удаление остаётся обычным действием
/// меню и автоматически не делается никогда.
public struct StartFailure: Equatable, Sendable {
    /// На что жалуется запуск. По роду ошибки приложение решает, что
    /// предлагать: чинить контейнер или сначала поднять среду.
    public enum Kind: String, CaseIterable, Equatable, Sendable {
        /// Порт на телефоне или в госте занят.
        case portBusy
        /// Образ не скачался или повреждён.
        case imageCorrupted
        /// Docker (движок и гость) не поднялся или не отвечает.
        case environmentUnavailable
        /// Всё остальное.
        case other
    }

    public var kind: Kind
    /// Краткая причина для карточки: «порт уже занят». Текст выбирает экран
    /// (`text(using:language:)`): ядро не знает языка приложения.
    public var reason: LocalizedMessage
    /// Что делать человеку.
    public var advice: LocalizedMessage
    /// Сырой текст ошибки и журнал попытки — для экрана «Подробности».
    /// Остаётся текстом: это ответ Docker и коды, переводить там нечего.
    public var details: String

    /// Заголовок состояния карточки.
    public static let cardTitle: LocalizedMessage = .text("start.failure.title")

    /// Причина не в контейнере: чинить его бессмысленно, пока не поднялся
    /// Docker. Текст на карточке обязан говорить именно это.
    public var blamesEnvironment: Bool { kind == .environmentUnavailable }

    public init(kind: Kind, reason: LocalizedMessage, advice: LocalizedMessage, details: String) {
        self.kind = kind
        self.reason = reason
        self.advice = advice
        self.details = details
    }
}

/// Остаток прошлой попытки: что стоит в госте под этим сервисом сейчас.
public enum ContainerRemnant: Equatable, Sendable {
    case running
    case stopped
    /// Демон ещё удаляет контейнер (409 «removal … in progress»).
    case removing
    case absent
}

/// Шаг лечения. Набор намеренно мал: остановить остаток, убрать остаток,
/// создать заново, запустить существующий.
public enum RecoveryStep: String, CaseIterable, Equatable, Sendable {
    case stopRemnant
    case removeRemnant
    case createContainer
    case startExisting

    /// Что видно на карточке, пока шаг идёт.
    ///
    /// Ключ каталога `status.*`: слова выбирает приложение, ядро хранит только
    /// адрес строки.
    public var phase: LocalizedMessage {
        switch self {
        case .stopRemnant: return .text("status.stopping.remnant")
        case .removeRemnant: return .text("status.removing.remnant")
        case .createContainer: return .text("status.creating.container")
        case .startExisting: return .text("status.starting.container")
        }
    }
}

/// Что человек попросил сделать с застрявшим сервисом.
public enum RecoveryAction: Equatable, Sendable {
    /// «Пересоздать»: тот же образ, env, порты и тома.
    case recreate
    /// «Сбросить состояние»: очистить застрявшее состояние и запустить снова.
    case resetState
    /// «Удалить» из меню — обычное действие, а не лечение.
    case delete
}

/// Настройки, с которыми создаётся контейнер.
///
/// Пересоздание берёт их из записи сервиса, а не спрашивает заново: иначе
/// «Пересоздать» означало бы «Создать с нуля» и человек вводил бы всё руками.
public struct ContainerConfig: Equatable, Sendable {
    public var image: String
    public var name: String
    public var ports: [String]
    public var volumes: [String]
    public var environment: [String: String]
    public var memoryMB: Int
    /// Расширенные параметры (DNS, лимиты, capabilities): они тоже попадают в
    /// `docker create`, поэтому входят и в отпечаток. Без них «сохранил DNS, а
    /// контейнер остался прежним».
    public var options: ContainerOptions?

    public init(
        image: String,
        name: String,
        ports: [String],
        volumes: [String],
        environment: [String: String],
        memoryMB: Int,
        options: ContainerOptions? = nil
    ) {
        self.image = image
        self.name = name
        self.ports = ports
        self.volumes = volumes
        self.environment = environment
        self.memoryMB = memoryMB
        self.options = options
    }

    /// Конфиг из записи сервиса. Ничего не спрашивает и ничего не выдумывает.
    public init(service: CatalogService) {
        self.init(
            image: service.imageReference,
            name: service.resolvedName,
            ports: service.ports,
            volumes: service.volumes,
            environment: service.environment,
            memoryMB: service.memoryLimitMB,
            options: service.options
        )
    }

    /// Отпечаток настроек: по нему видно, что пересоздание сохранило конфиг.
    public var fingerprint: String {
        [
            image,
            name,
            ports.joined(separator: ","),
            volumes.joined(separator: ","),
            environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ","),
            String(memoryMB),
            Self.optionsFingerprint(options)
        ].joined(separator: "|")
    }

    /// Отпечаток параметров: стабильный порядок ключей, чтобы один и тот же
    /// набор всегда давал одну строку.
    static func optionsFingerprint(_ options: ContainerOptions?) -> String {
        guard let options, !options.isEmpty else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(options) {
            return String(decoding: data, as: UTF8.self)
        }
        return options.assignedKeys.map(\.rawValue).joined(separator: ",")
    }
}

/// План лечения: что сделать с остатком и с каким конфигом создать заново.
public struct RecoveryPlan: Equatable, Sendable {
    public var action: RecoveryAction
    public var remnant: ContainerRemnant
    public var config: ContainerConfig
    public var steps: [RecoveryStep]

    public init(action: RecoveryAction, remnant: ContainerRemnant, config: ContainerConfig, steps: [RecoveryStep]) {
        self.action = action
        self.remnant = remnant
        self.config = config
        self.steps = steps
    }

    /// Шаги, которые остаются после выполнения одного: нужны, чтобы повторное
    /// нажатие продолжало с места, а не начинало с нуля.
    public func remaining(after step: RecoveryStep) -> [RecoveryStep] {
        guard let index = steps.firstIndex(of: step) else { return steps }
        return Array(steps[(index + 1)...])
    }
}

/// Правила лечения запуска, не зависящие от интерфейса: их можно проверить
/// тестом без телефона.
public enum StartRecovery {
    /// План действия. Удаление контейнера появляется только тогда, когда
    /// человек этого прямо попросил: `recreate` (пересоздать — да, убрать
    /// остаток) или `delete` (меню). Ошибка сама по себе не убирает ничего.
    public static func plan(
        for action: RecoveryAction,
        config: ContainerConfig,
        remnant: ContainerRemnant
    ) -> RecoveryPlan {
        RecoveryPlan(
            action: action,
            remnant: remnant,
            config: config,
            steps: steps(for: action, remnant: remnant)
        )
    }

    /// Шаги по действию и остатку. Идемпотентность: для любого остатка план
    /// заканчивается одним и тем же — созданием (пересоздание) или запуском
    /// (сброс состояния), и повторный вызов даёт тот же план.
    public static func steps(for action: RecoveryAction, remnant: ContainerRemnant) -> [RecoveryStep] {
        switch action {
        case .recreate:
            switch remnant {
            case .absent:
                return [.createContainer]
            case .stopped, .removing:
                return [.removeRemnant, .createContainer]
            case .running:
                return [.stopRemnant, .removeRemnant, .createContainer]
            }
        case .resetState:
            // Сброс состояния контейнер не трогает: только приводит в порядок
            // то, что приложение о нём помнит, и пробует запустить снова.
            return [.startExisting]
        case .delete:
            switch remnant {
            case .absent:
                return []
            case .stopped, .removing:
                return [.removeRemnant]
            case .running:
                return [.stopRemnant, .removeRemnant]
            }
        }
    }

    /// Шаги, которые приложение делает само, получив ошибку запуска.
    ///
    /// Пусто и останется пустым: показ причины — всё лечение по умолчанию.
    /// Удалять контейнер после ошибки нельзя ни при какой причине.
    public static func automaticSteps(after failure: StartFailure) -> [RecoveryStep] {
        []
    }

    /// Удаляется ли контейнер автоматически после этой ошибки. Нет: удаление
    /// доступно только пунктом меню и только по нажатию.
    public static func removesContainerAutomatically(after failure: StartFailure) -> Bool {
        false
    }
}

/// Разбор ошибки запуска: из кода, домена и текста — слова для человека.
public enum StartFailureRules {
    /// Классифицирует ошибку. `log` — журнал попытки (строки приложения и
    /// Docker API), он уходит в «Подробности» целиком.
    public static func classify(_ error: Error, log: [String] = []) -> StartFailure {
        let kind = kind(of: error)
        var details = "\(error)"
        if !log.isEmpty {
            details += "\n\nЖурнал попытки:\n" + log.suffix(40).joined(separator: "\n")
        }
        return StartFailure(
            kind: kind,
            reason: reason(for: kind, error: error),
            advice: advice(for: kind),
            details: details
        )
    }

    public static func kind(of error: Error) -> StartFailure.Kind {
        // Наши часы закрыли вызов демона: это среда, а не контейнер.
        if error is CallTimeout { return .environmentUnavailable }
        // Имя занято чужим контейнером — не среда и не образ.
        if error is ContainerNameConflict { return .other }
        let text = "\(error)".lowercased()
        if isPortBusyText(text) { return .portBusy }
        if let client = error as? DockerClientError {
            switch client {
            case .unexpectedStatus(let code, let message):
                let body = message.lowercased()
                if isPortBusyText(body) { return .portBusy }
                if isImageText(body) { return .imageCorrupted }
                // 5xx при создании контейнера при живом Docker — это не Docker.
                if (500...599).contains(code), !isEnvironmentText(body) { return .other }
            case .decoding, .emptyResponse, .imageNotLoaded:
                return .other
            }
        }
        if isImageText(text) { return .imageCorrupted }
        if isEnvironmentText(text) || isNetworkError(error) { return .environmentUnavailable }
        return .other
    }

    /// Демон говорит «порт занят»: `Bind for 0.0.0.0:8080 failed: port is
    /// already allocated`, `address already in use`, hostfwd QEMU на телефоне.
    static func isPortBusyText(_ text: String) -> Bool {
        text.contains("port is already allocated")
            || text.contains("address already in use")
            || text.contains("port is already in use")
            || text.contains("bind for")
            || text.contains("ports are not available")
            || text.contains("порт уже занят")
            || text.contains("порт занят")
    }

    /// Номер порта из текста отказа, если отказ именно о занятом порте.
    ///
    /// Нужен, чтобы сообщение называло держателя: `порт 5230 занят контейнером
    /// «web»`, а не «порт уже занят» без номера (`t_b2002cb4`).
    public static func busyPort(in error: Error) -> Int? {
        let text = "\(error)"
        guard isPortBusyText(text.lowercased()) else { return nil }
        return firstPort(in: text)
    }

    /// Первое `:число` в строке: в текстах демона порт стоит после двоеточия
    /// (`0.0.0.0:5230`, `[::]:5230`, `0.0.0.0:5230: bind`).
    static func firstPort(in message: String) -> Int? {
        let characters = Array(message)
        var index = 0
        while index < characters.count {
            guard characters[index] == ":" else {
                index += 1
                continue
            }
            var cursor = index + 1
            var digits = ""
            while cursor < characters.count, characters[cursor].isNumber, digits.count < 5 {
                digits.append(characters[cursor])
                cursor += 1
            }
            // За числом не должно идти ещё цифр или букв: иначе это не порт.
            let terminated = cursor >= characters.count || !characters[cursor].isLetter
            if digits.count >= 2, terminated, let port = Int(digits), (1...65_535).contains(port) {
                return port
            }
            index = max(cursor, index + 1)
        }
        return nil
    }

    /// Образ: нет в госте, не скачался, повреждён.
    static func isImageText(_ text: String) -> Bool {
        text.contains("no such image")
            || text.contains("не скачал")
            || text.contains("invalid image")
            || text.contains("failed to register layer")
            || text.contains("unexpected eof")
            || text.contains("corrupt")
            || text.contains("образ поврежд")
    }

    /// Docker: движок, гость, связь с демоном.
    static func isEnvironmentText(_ text: String) -> Bool {
        text.contains("docker не отвечает")
            || text.contains("docker не готов")
            || text.contains("docker не стал готов")
            || text.contains("docker не поднялся")
            || text.contains("docker не запустился")
            || text.contains("связь с демоном")
            || text.contains("environment unavailable")
    }

    static func isNetworkError(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        switch ns.code {
        case NSURLErrorTimedOut,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorCannotConnectToHost,
             NSURLErrorCannotFindHost,
             NSURLErrorNotConnectedToInternet:
            return true
        default:
            return false
        }
    }

    /// Краткая причина для карточки: одна строка, без кодов и доменов.
    static func reason(for kind: StartFailure.Kind, error: Error) -> LocalizedMessage {
        // «демон не отвечает (N с)» — точный факт ожидания, а не «подробности».
        if let timeout = error as? CallTimeout {
            return LocalizedMessage("error.docker.call.timeout", .number(Int(timeout.seconds.rounded())))
        }
        // Имя занято чужим контейнером: понятная строка вместо сырого 409.
        if error is ContainerNameConflict
            || "\(error)".lowercased().contains("is already in use by container")
        {
            return .text("start.failure.reason.name.taken")
        }
        switch kind {
        case .portBusy:
            return .text("start.failure.reason.port.busy")
        case .imageCorrupted:
            let text = "\(error)".lowercased()
            if text.contains("no such image") || text.contains("не скачал") {
                return .text("start.failure.reason.image.not.downloaded")
            }
            return .text("start.failure.reason.image.corrupted")
        case .environmentUnavailable:
            return .text("start.failure.reason.environment")
        case .other:
            if let daemon = daemonMessage(from: error) {
                if case DockerClientError.unexpectedStatus = error {
                    return LocalizedMessage("start.failure.reason.daemon", .text(daemon))
                }
                return LocalizedMessage("start.failure.reason.other.detail", .text(daemon))
            }
            return .text("start.failure.reason.details")
        }
    }

    /// Одна человеческая строка с ответом демона: `{"message": …}` из тела
    /// Docker API или первая непустая строка описания ошибки. Пробелы и
    /// переводы строк схлопываются, длинный текст обрезается.
    public static func daemonMessage(from error: Error) -> String? {
        let raw: String
        if case let DockerClientError.unexpectedStatus(_, message) = error {
            raw = jsonMessage(message) ?? message
        } else {
            raw = "\(error)"
        }
        var cleaned = raw
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        for prefix in ["Error response from daemon:"] where cleaned.hasPrefix(prefix) {
            cleaned = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        guard !cleaned.isEmpty else { return nil }
        return cleaned.count > 200 ? String(cleaned.prefix(200)) + "…" : cleaned
    }

    /// Поле `message` из JSON-ответа Docker (`{"message":"…"}`), если это JSON.
    static func jsonMessage(_ raw: String) -> String? {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = object["message"] as? String,
              !message.isEmpty else { return nil }
        return message
    }

    /// Что делать. Для ошибки Docker текст прямо говорит, что дело не в
    /// контейнере: иначе человек «лечит» его пересозданием впустую.
    static func advice(for kind: StartFailure.Kind) -> LocalizedMessage {
        switch kind {
        case .portBusy:
            return .text("start.failure.advice.port.busy")
        case .imageCorrupted:
            return .text("start.failure.advice.image")
        case .environmentUnavailable:
            return .text("start.failure.advice.environment")
        case .other:
            return .text("start.failure.advice.other")
        }
    }
}
