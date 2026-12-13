// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Запрос к реестру OCI Distribution API.
public struct RegistryRequest: Equatable, Sendable {
    public var url: URL
    public var headers: [String: String]
    /// Докачка блоба: `bytes=<нижняя граница>-`. `nil` — качать с начала.
    public var rangeFrom: Int64?

    public init(url: URL, headers: [String: String] = [:], rangeFrom: Int64? = nil) {
        self.url = url
        self.headers = headers
        self.rangeFrom = rangeFrom
    }
}

/// Ответ реестра. Заголовки — с ключами в нижнем регистре.
public struct RegistryResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

/// Сеть реестра — за протоколом, как `DockerTransport`.
///
/// Так `SteadCore` не тянет `URLSession` (на Linux его линковка тянет чужой
/// libcurl), а тесты идут на поддельном реестре без сети.
public protocol RegistryTransport: Sendable {
    /// Запрос без потока: манифесты, токены, `/v2/`.
    func get(_ request: RegistryRequest) async throws -> RegistryResponse

    /// Скачивание блоба сразу в файл с отчётом о байтах.
    ///
    /// `onBytes` получает **абсолютное** число записанных байт (с учётом уже
    /// лежавшего в файле при `append`), поэтому прогресс не убывает.
    /// Если `append == true`, а сервер ответил `200` (Range не поддержан),
    /// транспорт обязан перезаписать файл с начала, а не дописать в конец.
    func download(
        _ request: RegistryRequest,
        to file: URL,
        append: Bool,
        onBytes: @escaping @Sendable (Int64) -> Void
    ) async throws -> RegistryResponse
}
