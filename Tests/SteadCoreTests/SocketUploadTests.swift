// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Настоящий HTTP по настоящему сокету: проверяет не только разбор строк, но и
/// то, что до демона доезжает ровно тот tar, который мы собрали.
///
/// Сервер — свой, на `127.0.0.1:0` (порт выбирает ядро): поднимать dockerd для
/// этого теста негде и незачем, а поведение, которое важно, — HTTP/1.1 с телом
/// по `Content-Length` и NDJSON в ответе.
private final class LocalDockerServer: @unchecked Sendable {
    let port: Int
    /// Тело запроса: то, что доехало до «демона».
    private(set) var body = Data()
    private(set) var head = ""

    private let listener: Int32
    private let response: Data

    /// - Parameters:
    ///   - status: код ответа.
    ///   - lines: строки NDJSON в теле ответа (передаются chunked, как у dockerd).
    init(status: Int, lines: [String]) throws {
        #if canImport(Darwin)
        let streamType = SOCK_STREAM
        #else
        let streamType = Int32(SOCK_STREAM.rawValue)
        #endif
        let fd = socket(AF_INET, streamType, 0)
        guard fd >= 0 else { throw SocketUploadError.socket("тестовый сокет") }
        listener = fd
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bound in
                bind(fd, bound, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 1) == 0 else {
            throw SocketUploadError.socket("тестовый сокет не слушает")
        }
        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &assigned) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                getsockname(fd, pointer, &length)
            }
        }
        port = Int(UInt16(bigEndian: assigned.sin_port))

        var payload = Data()
        for line in lines {
            let chunk = Data(line.utf8)
            payload.append(Data(String(chunk.count, radix: 16).utf8))
            payload.append(Data("\r\n".utf8))
            payload.append(chunk)
            payload.append(Data("\r\n".utf8))
        }
        payload.append(Data("0\r\n\r\n".utf8))
        var header = "HTTP/1.1 \(status) STATUS\r\n"
        header += "Content-Type: application/json\r\n"
        header += "Transfer-Encoding: chunked\r\n"
        header += "Connection: close\r\n\r\n"
        response = Data(header.utf8) + payload

        let listener = self.listener
        let response = self.response
        let server = self
        Thread.detachNewThread {
            server.serve(listener: listener, response: response)
        }
    }

    deinit { close(listener) }

    private func serve(listener: Int32, response: Data) {
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        var accepted = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let client = withUnsafeMutablePointer(to: &accepted) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                accept(listener, pointer, &length)
            }
        }
        guard client >= 0 else { return }
        defer { close(client) }
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var raw = Data()
        var expected: Int?
        while true {
            if let expected, raw.count >= expected { break }
            let count = recv(client, &buffer, buffer.count, 0)
            if count <= 0 { break }
            raw.append(contentsOf: buffer[0..<count])
            if expected == nil,
               let headEnd = raw.range(of: Data("\r\n\r\n".utf8)) {
                head = String(decoding: raw[raw.startIndex..<headEnd.lowerBound], as: UTF8.self)
                expected = head
                    .components(separatedBy: "\r\n")
                    .first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) }
                    .map { $0 + (headEnd.upperBound - raw.startIndex) }
            }
        }
        if let expected {
            // Тело — всё после конца заголовков, но не больше объявленного:
            // таймаут `recv` может дать меньше, и тогда тест это увидит.
            let headEnd = raw.range(of: Data("\r\n\r\n".utf8))
            if let headEnd {
                let payload = raw[headEnd.upperBound...]
                body = Data(payload.prefix(max(0, expected - (headEnd.upperBound - raw.startIndex))))
            }
        }
        _ = send(client, [UInt8](response), response.count, 0)
    }
}

/// Транспорт на сокет: тот же путь, что у приложения на телефоне.
private struct LocalUploadTransport: DockerUploading {
    let port: Int

    func send(_ request: DockerRequest) async throws -> DockerResponse {
        DockerResponse(status: 404, body: Data())
    }

    func upload(
        _ request: DockerRequest,
        body: DockerBody,
        onSent: @escaping @Sendable (Int64) -> Void
    ) async throws -> DockerResponse {
        let uploader = DockerSocketUpload(port: port, timeoutSeconds: 10)
        return try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread {
                defer { body.close() }
                do {
                    continuation.resume(returning: try uploader.upload(request, body: body, onSent: onSent))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

final class SocketUploadTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-socket-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Образ в хранилище так, как его кладёт скачивание.
    private func makeImage() throws -> ImageLayout {
        let layout = ImageLayout(root: root)
        try layout.prepare()
        let config = Data(#"{"architecture":"arm64","os":"linux"}"#.utf8)
        let configDigest = try layout.storeBlob(config)
        let layer = Data(repeating: 0x5A, count: 200_000)
        let layerDigest = try layout.storeBlob(layer)
        let manifest: [String: Any] = [
            "schemaVersion": 2,
            "config": ["digest": configDigest, "size": config.count],
            "layers": [["digest": layerDigest, "size": layer.count]],
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        let manifestDigest = try layout.storeBlob(manifestData)
        try layout.addImage(
            OCIDescriptor(
                mediaType: "application/vnd.oci.image.manifest.v1+json",
                digest: manifestDigest,
                size: Int64(manifestData.count),
                platform: OCIPlatform(architecture: "arm64", os: "linux", variant: nil),
                annotations: [ImageLayout.referenceAnnotation: "nginx:alpine"]
            )
        )
        return layout
    }

    func testArchiveReachesFakeDaemonOverSocket() async throws {
        let server = try LocalDockerServer(
            status: 200,
            lines: [#"{"stream":"Loaded image: nginx:alpine\n"}"#]
        )
        let layout = try makeImage()
        let archive = DockerArchive(layout: layout)
        let client = DockerClient(transport: LocalUploadTransport(port: server.port))

        let loaded = try await client.loadImage(body: try archive.body(for: "nginx:alpine"))

        XCTAssertEqual(loaded, ["nginx:alpine"])
        XCTAssertTrue(
            server.head.hasPrefix("POST /images/load?quiet=1 HTTP/1.1"),
            "не тот запрос: \(server.head.prefix(80))"
        )
        XCTAssertTrue(server.head.contains("Content-Type: application/x-tar"))
        // Доехало ровно столько байт, сколько мы объявили, и это наш tar:
        // первый заголовок — `manifest.json`.
        XCTAssertEqual(Int64(server.body.count), try archive.size(of: "nginx:alpine"))
        let firstHeader = String(
            decoding: server.body.prefix(100).prefix { $0 != 0 },
            as: UTF8.self
        )
        XCTAssertEqual(firstHeader, "manifest.json")
    }

    func testDaemonRefusalComesBackWithItsText() async throws {
        let server = try LocalDockerServer(
            status: 500,
            lines: [#"{"errorDetail":{"message":"invalid tar header"},"error":"invalid tar header"}"#]
        )
        let layout = try makeImage()
        let archive = DockerArchive(layout: layout)
        let client = DockerClient(transport: LocalUploadTransport(port: server.port))

        do {
            _ = try await client.loadImage(body: try archive.body(for: "nginx:alpine"))
            XCTFail("отказ демона не должен выглядеть успехом")
        } catch let error as DockerClientError {
            guard case .unexpectedStatus(let code, let message) = error else {
                return XCTFail("ожидали unexpectedStatus, получили \(error)")
            }
            XCTAssertEqual(code, 500)
            XCTAssertEqual(message, "invalid tar header")
        }
    }
}
