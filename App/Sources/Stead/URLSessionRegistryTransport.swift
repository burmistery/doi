// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

#if canImport(Darwin)
import Foundation
import SteadCore
import os
import OCIKit

private let registryLog = Logger(subsystem: "dev.stead.app", category: "registry")

/// Сеть реестра на `URLSession`.
///
/// В `SteadCore` живёт только протокол `RegistryTransport` (ядро собирается на
/// Linux без FoundationNetworking), а `URLSession` — здесь, как
/// `LoopbackDockerTransport` для движка.
///
/// Скачивание идёт потоком через делегата, а не через `bytes(for:)`: тот цикл
/// (`for try await byte in bytes`) — одна асинхронная точка на **байт**, и на
/// 372-мегабайтном образе это 372 миллиона приостановок. Ровно отсюда брались
/// 0,4 МБ/с и «15 минут на code-server» при живом LTE (`t_ba54b60d`).
///
/// Здесь куски по 16–64 КБ от сети складываются в блоки по 1 МиБ и уходят
/// загрузчику (`BlobSink` тоже копит до 1 МиБ) — запись на диск крупная, копий
/// лишних нет, а соединение переиспользуется: сессия одна на всю загрузку,
/// поэтому TLS-рукопожатие случается один раз, а не на каждый слой.
struct URLSessionRegistryTransport: RegistryTransport {
    private let session: URLSession
    /// Делегата держит сессия, но ссылку храним и мы: по ней находим загрузку.
    private let streams: RegistryStreamDelegate

    init() {
        let streams = RegistryStreamDelegate()
        self.streams = streams
        self.session = URLSession(
            configuration: URLSessionRegistryTransport.makeConfiguration(),
            delegate: streams,
            delegateQueue: nil
        )
    }

    /// Таймауты под мобильную сеть: заголовки — две минуты, весь слой — час.
    /// Соединений к хосту — столько же, сколько слоёв качаем одновременно, плюс
    /// запас на манифест и конфиг.
    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 3600
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = TransferTuning.maxConcurrentLayers + 2
        return configuration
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
        let response = try await streams.download(makeRequest(request), in: session, onChunk: onChunk)
        registryLog.debug(
            "слой \(request.url.path, privacy: .public): \(response.status) за \(Date().timeIntervalSince(started), format: .fixed(precision: 2)) с"
        )
        return response
    }

    private func makeRequest(_ request: RegistryRequest) -> URLRequest {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = "GET"
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        return urlRequest
    }

    static func headers(of response: URLResponse) -> [String: String] {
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

/// Потоковое скачивание одного блоба: `URLSessionDataDelegate` + продолжение.
///
/// Один объект на сессию: несколько слоёв качаются одновременно, и каждый
/// находит свой поток по `taskIdentifier`. Куски копятся в буфер и уходят
/// загрузчику блоками по `TransferTuning.writeBufferBytes` — так `BlobSink`
/// получает готовые крупные блоки, а не поток мелких копий.
final class RegistryStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// Сколько байт копим до одного блока.
    private static let blockSize = TransferTuning.writeBufferBytes
    /// Сколько первых байт держим для текста ошибки: у 200 они не нужны вовсе.
    private static let headLimit = 64 * 1024

    private struct Stream {
        var onChunk: @Sendable (Data) -> Void
        var continuation: CheckedContinuation<RegistryResponse, Error>
        var buffer = Data()
        var head = Data()
        var status = 0
        var headers: [String: String] = [:]
    }

    private let lock = NSLock()
    private var streams: [Int: Stream] = [:]

    func download(
        _ request: URLRequest,
        in session: URLSession,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> RegistryResponse {
        let task = session.dataTask(with: request)
        let identifier = task.taskIdentifier
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                streams[identifier] = Stream(onChunk: onChunk, continuation: continuation)
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let identifier = dataTask.taskIdentifier
        lock.lock()
        streams[identifier]?.status = (response as? HTTPURLResponse)?.statusCode ?? 0
        streams[identifier]?.headers = URLSessionRegistryTransport.headers(of: response)
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let identifier = dataTask.taskIdentifier
        // Под замком только сборка блока; запись на диск — уже без него, чтобы
        // делегат не держал очередь остальных слоёв.
        let (block, status) = takenBlock(identifier, data: data)
        guard status == 200 || status == 0 else { return }
        if let block { streams_deliver(identifier, block) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let identifier = task.taskIdentifier
        let finished = takeStream(identifier)
        guard let finished else { return }
        // Хвост дописываем только у успешного ответа: тело отказа — это текст
        // ошибки, в блоб ему нельзя.
        if finished.stream.status == 200, !finished.rest.isEmpty {
            finished.stream.onChunk(finished.rest)
        }
        if let error {
            finished.stream.continuation.resume(throwing: URLSessionRegistryTransport.transportError(from: error))
            return
        }
        finished.stream.continuation.resume(
            returning: RegistryResponse(
                status: finished.stream.status,
                headers: finished.stream.headers,
                body: finished.stream.head
            )
        )
    }

    // MARK: - Состояние потоков

    /// Забирает готовый блок и, если ответ не 200, ничего не отдаёт загрузчику:
    /// тело отказа (текст ошибки) держим отдельно и целиком в память не тянем.
    private func takenBlock(_ identifier: Int, data: Data) -> (Data?, Int) {
        lock.lock()
        defer { lock.unlock() }
        guard var stream = streams[identifier] else { return (nil, 0) }
        if stream.head.count < Self.headLimit {
            let room = Self.headLimit - stream.head.count
            stream.head.append(data.prefix(room))
        }
        var block: Data?
        stream.buffer.append(data)
        if stream.buffer.count >= Self.blockSize {
            block = stream.buffer
            stream.buffer = Data()
            stream.buffer.reserveCapacity(Self.blockSize)
        }
        let status = stream.status
        streams[identifier] = stream
        return (block, status)
    }

    /// Отдаёт блок загрузчику вне замка.
    private func streams_deliver(_ identifier: Int, _ block: Data) {
        lock.lock()
        let onChunk = streams[identifier]?.onChunk
        lock.unlock()
        onChunk?(block)
    }

    private func takeStream(_ identifier: Int) -> (stream: Stream, rest: Data)? {
        lock.lock()
        defer { lock.unlock() }
        guard let stream = streams.removeValue(forKey: identifier) else { return nil }
        return (stream, stream.buffer)
    }
}
#endif
