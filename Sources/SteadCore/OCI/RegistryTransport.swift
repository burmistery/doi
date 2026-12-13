// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Запрос к реестру: адрес и заголовки. Метод всегда `GET` — Distribution API
/// читается только так (кроме загрузки блобов, которую мы не делаем).
public struct RegistryRequest: Equatable, Sendable {
    public var url: URL
    public var headers: [String: String]

    public init(url: URL, headers: [String: String] = [:]) {
        self.url = url
        self.headers = headers
    }
}

/// Ответ реестра без потоковой части: код, заголовки, тело.
public struct RegistryResponse: Equatable, Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String], body: Data) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// Заголовок без учёта регистра: HTTP-имена регистронезависимы, а серверы
    /// отвечают и `Www-Authenticate`, и `WWW-Authenticate`.
    public func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// Связь оборвалась на середине передачи — это не отказ реестра. Скачивание
/// имеет смысл повторить; `RegistryClient` так и делает.
public struct RegistryTransferInterrupted: Error, Equatable, Sendable {
    public var reason: String

    public init(reason: String) {
        self.reason = reason
    }
}

/// Сеть за протоколом, как `DockerTransport` за `DockerClient`.
///
/// Так `SteadCore` остаётся на одном Foundation: тесты реестра идут на Linux с
/// поддельным транспортом, а `URLSession` живёт в приложении
/// (`App/Sources/Stead/URLSessionRegistryTransport.swift`).
public protocol RegistryTransport: Sendable {
    func get(_ request: RegistryRequest) async throws -> RegistryResponse

    /// Скачивание тела потоком: `onChunk` получает куски по мере прихода, чтобы
    /// прогресс и SHA-256 считались по ходу, а не после сотни мегабайт.
    func download(
        _ request: RegistryRequest,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> RegistryResponse
}

public extension RegistryTransport {
    /// По умолчанию — обычный запрос одним куском. Подходит малым ответам
    /// (манифест, конфиг) и подделкам в тестах.
    func download(
        _ request: RegistryRequest,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> RegistryResponse {
        let response = try await get(request)
        onChunk(response.body)
        return response
    }
}
