// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

#if canImport(Darwin)
import Foundation
import SteadCore

/// Сеть реестра поверх `URLSession` — только Apple-платформы.
///
/// `SteadCore` знает протокол `RegistryTransport` и не знает про `URLSession`:
/// на Linux тесты идут на поддельном реестре, а приложение подключает этот тип.
struct URLSessionRegistryTransport: RegistryTransport {
    let session: URLSession

    init(session: URLSession = URLSessionRegistryTransport.makeSession()) {
        self.session = session
    }

    /// Десять минут на запрос и час на всю операцию: слой в десятки мегабайт
    /// через мобильную сеть не должен падать на дефолтном таймауте.
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 600
        configuration.timeoutIntervalForResource = 3600
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }

    func get(_ request: RegistryRequest) async throws -> RegistryResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = "GET"
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        do {
            let (data, response) = try await session.data(for: urlRequest)
            let http = response as? HTTPURLResponse
            return RegistryResponse(
                status: http?.statusCode ?? 0,
                headers: Self.headers(http),
                body: data
            )
        } catch {
            throw Self.map(error)
        }
    }

    func download(
        _ request: RegistryRequest,
        to file: URL,
        append: Bool,
        onBytes: @escaping @Sendable (Int64) -> Void
    ) async throws -> RegistryResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = "GET"
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        if let offset = request.rangeFrom, offset > 0 {
            urlRequest.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }

        let existing: Int64 = {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let number = attributes[.size] as? NSNumber else { return 0 }
            return number.int64Value
        }()
        let delegate = FileDownloadDelegate(
            destination: file,
            append: append,
            offset: append ? existing : 0,
            onBytes: onBytes
        )
        do {
            let (_, response) = try await session.download(for: urlRequest, delegate: delegate)
            if let failure = delegate.failure { throw failure }
            let http = response as? HTTPURLResponse
            return RegistryResponse(
                status: delegate.status ?? http?.statusCode ?? 0,
                headers: Self.headers(http),
                body: Data()
            )
        } catch {
            throw Self.map(error)
        }
    }

    private static func headers(_ response: HTTPURLResponse?) -> [String: String] {
        guard let response else { return [:] }
        var result: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            guard let name = key as? String, let text = value as? String else { continue }
            result[name.lowercased()] = text
        }
        return result
    }

    /// `URLError` → человеческий отказ; отмена остаётся отменой.
    static func map(_ error: Error) -> Error {
        if error is CancellationError { return CancellationError() }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            let code = URLError.Code(rawValue: ns.code)
            switch code {
            case .cancelled:
                return CancellationError()
            case .notConnectedToInternet:
                return RegistryError.network("интернет не подключён")
            case .networkConnectionLost:
                return RegistryError.network("соединение прервалось")
            case .timedOut:
                return RegistryError.network("реестр не ответил вовремя")
            case .cannotFindHost, .dnsLookupFailed:
                return RegistryError.network("имя реестра не находится")
            case .cannotConnectToHost, .secureConnectionFailed:
                return RegistryError.network("не удалось соединиться с реестром")
            default:
                return RegistryError.network(error.localizedDescription)
            }
        }
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError {
            return RegistryError.outOfSpace
        }
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOSPC) {
            return RegistryError.outOfSpace
        }
        return RegistryError.network(error.localizedDescription)
    }
}

/// Кладёт тело ответа в файл по ходу скачивания и отдаёт абсолютное число байт.
///
/// `URLSession` удаляет временный файл сразу после `didFinishDownloadingTo`,
/// поэтому переносим его здесь же — в этом же методе.
final class FileDownloadDelegate: NSObject, URLSessionTaskDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let append: Bool
    private let offset: Int64
    private let onBytes: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var storedFailure: Error?
    private var storedStatus: Int?

    init(destination: URL, append: Bool, offset: Int64, onBytes: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.append = append
        self.offset = offset
        self.onBytes = onBytes
    }

    var failure: Error? {
        lock.withLock { storedFailure }
    }

    var status: Int? {
        lock.withLock { storedStatus }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let partial = (downloadTask.response as? HTTPURLResponse)?.statusCode == 206
        onBytes((partial ? offset : 0) + totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        lock.withLock { storedStatus = status }
        guard (200...299).contains(status) else { return }
        do {
            let fileManager = FileManager.default
            let resume = append && status == 206 && fileManager.fileExists(atPath: destination.path)
            if resume {
                let target = try FileHandle(forWritingTo: destination)
                defer { try? target.close() }
                try target.seekToEnd()
                let source = try FileHandle(forReadingFrom: location)
                defer { try? source.close() }
                while let chunk = try source.read(upToCount: 1 << 20), !chunk.isEmpty {
                    try target.write(contentsOf: chunk)
                }
            } else {
                if fileManager.fileExists(atPath: destination.path) {
                    try fileManager.removeItem(at: destination)
                }
                try fileManager.moveItem(at: location, to: destination)
            }
        } catch {
            lock.withLock { storedFailure = URLSessionRegistryTransport.map(error) }
        }
    }
}
#endif
