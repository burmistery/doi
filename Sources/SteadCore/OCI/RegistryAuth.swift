// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Учётные данные реестра: сервер, логин и токен.
///
/// Токен — Personal Access Token Docker Hub или пароль закрытого реестра.
/// Хранится он не здесь, а в Keychain приложения (`RegistryCredentialsKeychain`);
/// в ядро попадает уже готовым значением на время скачивания. Поэтому тип
/// умеет только одно: назвать себя так, чтобы токен не попал в журнал.
public struct RegistryCredentials: Equatable, Sendable {
    /// Адрес реестра, как его пишет человек: `docker.io`, `ghcr.io`, `10.0.0.5:5000`.
    public var server: String
    public var login: String
    public var token: String

    public init(server: String, login: String, token: String) {
        self.server = server
        self.login = login
        self.token = token
    }

    /// Ключ реестра для поиска: `docker.io`, `index.docker.io` и
    /// `registry-1.docker.io` — один и тот же Docker Hub, а `https://ghcr.io/`
    /// и `ghcr.io` — один и тот же реестр.
    public var host: String { Self.host(for: server) }

    /// Что показывать человеку вместо токена: он не должен читать его на экране,
    /// даже когда сам вводил. Последние четыре знака — чтобы отличить один
    /// токен от другого.
    public var maskedToken: String { Self.maskToken(token) }

    /// Строка для журнала и списков: `docker.io — burmistery (токен ••••1f2e)`.
    public var masked: String {
        "\(host) — \(login) (токен \(maskedToken))"
    }

    public static func maskToken(_ token: String) -> String {
        guard token.count > 8 else { return "••••" }
        return "••••" + String(token.suffix(4))
    }

    public static func host(for server: String) -> String {
        var text = server.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in ["https://", "http://"] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
        }
        if let slash = text.firstIndex(of: "/") {
            text = String(text[text.startIndex..<slash])
        }
        while text.hasSuffix("/") { text.removeLast() }
        if text == "docker.io" || text == "index.docker.io" {
            return "registry-1.docker.io"
        }
        return text
    }

    /// Docker Hub называем отдельно: у него свой предел для анонимов и своя
    /// кнопка входа, поэтому текст отказа и подсказка другие, чем у прочих.
    public static func isDockerHub(_ registry: String) -> Bool {
        host(for: registry) == "registry-1.docker.io"
    }

    /// Похоже ли имя реестра на то, что можно вписать в настройках: хост или
    /// хост с портом, без пробелов и схем.
    public static func isValidServer(_ server: String) -> Bool {
        let host = host(for: server)
        guard !host.isEmpty, !host.contains(" "), host.contains(".") || host.contains(":") || host == "localhost" else {
            return false
        }
        return true
    }
}

/// Откуда клиент берёт учётные данные. В приложении это Keychain, в тестах —
/// готовый набор в памяти.
public protocol RegistryCredentialSource: Sendable {
    func credentials(for registry: String) -> RegistryCredentials?
}

/// Набор учётных данных в памяти: один реестр — одна строка.
public struct RegistryCredentialBook: RegistryCredentialSource, Equatable, Sendable {
    public private(set) var entries: [RegistryCredentials]

    public init(_ entries: [RegistryCredentials] = []) {
        self.entries = entries
    }

    public var isEmpty: Bool { entries.isEmpty }

    public func credentials(for registry: String) -> RegistryCredentials? {
        let host = RegistryCredentials.host(for: registry)
        return entries.first { $0.host == host }
    }

    /// Новая запись заменяет прежнюю для того же реестра: два токена на один
    /// сервер не нужны и путают вход.
    public mutating func upsert(_ credential: RegistryCredentials) {
        let host = credential.host
        entries.removeAll { $0.host == host }
        entries.append(credential)
        entries.sort { $0.host < $1.host }
    }

    public mutating func remove(host rawHost: String) {
        let host = RegistryCredentials.host(for: rawHost)
        entries.removeAll { $0.host == host }
    }
}

/// Прячет секреты в тексте, который уходит в журнал.
///
/// Токен не должен попадать ни в `docker-api.log`, ни в журнал запусков, ни в
/// syslog — их читают при разборе проблем и показывают в интерфейсе. Поэтому
/// любая строка с `Bearer <токен>` или известным значением токена выходит с
/// `••••`.
public enum RegistrySecrets {
    /// Заменяет `Bearer <всё до пробела/конца строки>` на `Bearer ••••`.
    public static func maskBearer(in text: String) -> String {
        var result = ""
        var rest = Substring(text)
        while let range = rest.range(of: "Bearer ") ?? rest.range(of: "bearer ") {
            result += rest[rest.startIndex..<range.upperBound]
            rest = rest[range.upperBound...]
            let end = rest.firstIndex { $0 == "\n" || $0 == "\r" || $0 == "\"" || $0 == " " } ?? rest.endIndex
            let secret = rest[rest.startIndex..<end]
            result += secret.isEmpty ? "" : "••••"
            rest = rest[end...]
        }
        result += rest
        return result
    }

    /// Дополнительно прячет известные значения токенов: тело ответа реестра
    /// иногда цитирует запрос, и токен может оказаться там.
    public static func mask(_ text: String, secrets: [String]) -> String {
        var result = maskBearer(in: text)
        for secret in secrets where !secret.isEmpty && secret.count >= 4 {
            result = result.replacingOccurrences(of: secret, with: "••••")
        }
        return result
    }
}

/// Сколько раз и с какой паузой повторять запрос к реестру.
///
/// Повторяем **только** обрыв связи. Отказ реестра (401/403/429) — это ответ, а
/// не помеха: его надо показать человеку сразу, иначе он восемь минут ждёт
/// «нужны учётные данные» (`t_0a098f2a`).
public struct RegistryRetryPolicy: Equatable, Sendable {
    /// Всего попыток, включая первую.
    public var attempts: Int
    /// Пауза перед вторым заходом; дальше — вдвое больше (0,5 с → 1 с → 2 с).
    public var firstDelay: Duration

    public init(attempts: Int = 3, firstDelay: Duration = .milliseconds(500)) {
        self.attempts = attempts
        self.firstDelay = firstDelay
    }

    public static let standard = RegistryRetryPolicy()

    /// Пауза перед попыткой с номером `attempt` (с единицы).
    public func delay(forAttempt attempt: Int) -> Duration {
        guard attempt > 1 else { return .zero }
        var delay = firstDelay
        var steps = attempt - 2
        while steps > 0 {
            delay = delay * 2
            steps -= 1
        }
        return delay
    }

    /// Жёсткий предел ожидания повторами: 0,5 + 1 = 1,5 с на три попытки.
    public var totalDelay: Duration {
        (1..<attempts).reduce(Duration.zero) { $0 + delay(forAttempt: $1 + 1) }
    }
}
