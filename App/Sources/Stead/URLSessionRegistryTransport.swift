// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

#if canImport(Darwin)
import Foundation
import SteadCore
import os

private let registryLog = Logger(subsystem: "dev.stead.app", category: "registry")

/// Сеть реестра на `URLSession`.
///
/// В `SteadCore` живёт только протокол `RegistryTransport` (ядро собирается на
/// Linux без FoundationNetworking), а `URLSession` — здесь, как
/// `LoopbackDockerTransport` для движка. Скачивание идёт потоком: слои по
/// сотни мегабайт в память целиком не собираем.
struct URLSessionRegistryTransport: RegistryTransport {
    private let session: URLSession

    init(session: URLSession = URLSessionRegistryTransport.makeSession()) {
        self.session = session
    }

    /// Таймауты под мобильную сеть: заголовки — минута, весь слой — час.
    /// Под эмуляцией здесь ничего нет, но WiFi на телефоне тоже бывает медленным.
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 3600
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: configuration)
    }

    func get(_ request: RegistryRequest) async throws -> RegistryResponse {
        let started = Date()
        do {
            let (data, response) = try await session.data(for: makeRequest(request))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            registryLog.debug(
                "GET \(request.url.path, privacy: .public) → \(status) за \(Date().timeIntervalSince(started), format: .fixed(precision: 2)) с"
            )
            return RegistryResponse(status: status, headers: Self.headers(of: response), body: data)
        } catch {
            registryLog.error("GET \(request.url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw Self.transportError(from: error)
        }
    }

    func download(
        _ request: RegistryRequest,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> RegistryResponse {
        let started = Date()
        do {
            let (bytes, response) = try await session.bytes(for: makeRequest(request))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            var body = Data()
            var chunk = Data()
            chunk.reserveCapacity(64 * 1024)
            for try await byte in bytes {
                chunk.append(byte)
                if chunk.count >= 64 * 1024 {
                    body.append(chunk)
                    onChunk(chunk)
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            if !chunk.isEmpty {
                body.append(chunk)
                onChunk(chunk)
            }
            registryLog.debug(
                "скачано \(body.count) Б за \(Date().timeIntervalSince(started), format: .fixed(precision: 2)) с (\(status))"
            )
            return RegistryResponse(status: status, headers: Self.headers(of: response), body: body)
        } catch {
            registryLog.error("скачивание: \(error.localizedDescription, privacy: .public)")
            throw Self.transportError(from: error)
        }
    }

    private func makeRequest(_ request: RegistryRequest) -> URLRequest {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = "GET"
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        return urlRequest
    }

    private static func headers(of response: URLResponse) -> [String: String] {
        guard let http = response as? HTTPURLResponse else { return [:] }
        var result: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let name = key as? String, let text = value as? String {
                result[name] = text
            }
        }
        return result
    }

    /// Ошибку сети превращаем в «связь оборвалась»: клиент повторит, а не
    /// покажет человеку сырой домен `NSURLErrorDomain`. Отмену не трогаем —
    /// это решение пользователя.
    static func transportError(from error: Error) -> Error {
        if error is CancellationError { return error }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            if ns.code == NSURLErrorCancelled { return error }
            return RegistryTransferInterrupted(reason: ns.localizedDescription)
        }
        return RegistryTransferInterrupted(reason: String(describing: error))
    }
}
#endif
