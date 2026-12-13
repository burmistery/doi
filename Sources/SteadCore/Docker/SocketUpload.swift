// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

public enum SocketUploadError: Error, Equatable, CustomStringConvertible {
    case socket(String)
    case connect(String)
    case read(String)
    case write(String)
    case cancelled
    case protocolViolation(String)

    public var description: String {
        switch self {
        case .socket(let reason): return "не удалось открыть соединение с движком: \(reason)"
        case .connect(let reason): return "движок не принял соединение: \(reason)"
        case .read(let reason): return "ответ движка не прочитан: \(reason)"
        case .write(let reason): return "передача образу оборвалась: \(reason)"
        case .cancelled: return "передача отменена"
        case .protocolViolation(let reason): return "движок ответил не по HTTP: \(reason)"
        }
    }
}

/// Один HTTP/1.1 запрос с телом-потоком по TCP — то, чего нет в Foundation
/// этого тулчейна.
///
/// `URLSession` здесь умеет отправлять тело только из `Data` или из файла:
/// первое — образ в памяти, второе — копия сотни мегабайт на диск. Оба пути
/// запрещены, поэтому канал — свой: `hostfwd` → `socat` → `docker.sock` — это
/// обычный TCP, и HTTP/1.1 с `Content-Length` по нему пишется в тридцать строк.
///
/// Блокирует вызывающий поток: так задумано. Пишем с отдельного потока, а не
/// из задачи, иначе блокировка на полном сокете встанет поперёк пула.
public struct DockerSocketUpload: Sendable {
    public let host: String
    public let port: Int
    /// Предел ожидания на приём. Демон под TCI отвечает медленно, но молчащий
    /// сокет не должен держать поток вечно.
    public let timeoutSeconds: Int

    public init(host: String = "127.0.0.1", port: Int, timeoutSeconds: Int = 600) {
        self.host = host
        self.port = port
        self.timeoutSeconds = timeoutSeconds
    }

    /// Отправляет запрос и читает ответ целиком.
    ///
    /// - Parameters:
    ///   - onSent: сколько байт тела уже записано в сокет.
    ///   - onSocket: дескриптор после `connect`: по нему отмена закрывает
    ///     соединение с другого потока.
    @discardableResult
    public func upload(
        _ request: DockerRequest,
        body: DockerBody,
        onSent: @escaping @Sendable (Int64) -> Void,
        onSocket: @escaping @Sendable (Int32) -> Void = { _ in }
    ) throws -> DockerResponse {
        #if canImport(Darwin)
        let streamType = SOCK_STREAM
        #else
        // В glibc `SOCK_STREAM` — тип-перечисление, а не число.
        let streamType = Int32(SOCK_STREAM.rawValue)
        #endif
        let fd = socket(AF_INET, streamType, 0)
        guard fd >= 0 else {
            throw SocketUploadError.socket(String(cString: strerror(errno)))
        }
        defer { close(fd) }

        #if canImport(Darwin)
        // Без этого запись в закрытый сокет убивает процесс сигналом SIGPIPE.
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
            throw SocketUploadError.socket("непонятный адрес «\(host)»")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            throw SocketUploadError.connect("\(host):\(port) — \(String(cString: strerror(errno)))")
        }
        onSocket(fd)

        try writeHead(fd, request: request, body: body)
        try writeBody(fd, body: body, onSent: onSent)
        return try readResponse(fd)
    }

    private func writeHead(_ fd: Int32, request: DockerRequest, body: DockerBody) throws {
        var head = "\(request.method) \(Self.target(request)) HTTP/1.1\r\n"
        head += "Host: \(host):\(port)\r\n"
        // Сервер закроет соединение сам: ответ читаем до конца потока, а не по
        // границам чанков на стороне клиента.
        head += "Connection: close\r\n"
        for (key, value) in request.headers.sorted(by: { $0.key < $1.key }) {
            head += "\(key): \(value)\r\n"
        }
        if let length = body.contentLength {
            head += "Content-Length: \(length)\r\n"
        } else {
            head += "Transfer-Encoding: chunked\r\n"
        }
        head += "\r\n"
        try writeAll(fd, Data(head.utf8))
    }

    private func writeBody(_ fd: Int32, body: DockerBody, onSent: @escaping @Sendable (Int64) -> Void) throws {
        var sent: Int64 = 0
        let chunked = body.contentLength == nil
        while let chunk = try body.next() {
            if chunk.isEmpty { continue }
            if chunked {
                try writeAll(fd, Data(String(chunk.count, radix: 16).utf8) + Data("\r\n".utf8))
            }
            try writeAll(fd, chunk)
            if chunked {
                try writeAll(fd, Data("\r\n".utf8))
            }
            sent += Int64(chunk.count)
            onSent(sent)
        }
        if chunked {
            try writeAll(fd, Data("0\r\n\r\n".utf8))
        }
    }

    private func readResponse(_ fd: Int32) throws -> DockerResponse {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
                continue
            }
            if count == 0 { break }
            if errno == EINTR { continue }
            // Таймаут или закрытый с другой стороны сокет: у нас уже может
            // быть годный ответ — разберём то, что пришло.
            if data.isEmpty {
                throw SocketUploadError.read(String(cString: strerror(errno)))
            }
            break
        }
        return try Self.parse(data)
    }

    /// Разбор ответа: стартовая строка, заголовки, тело.
    ///
    /// `Connection: close` избавляет от границ чанков на отправке, но демон
    /// вправе ответить `Transfer-Encoding: chunked` — такие тела распаковываем.
    static func parse(_ data: Data) throws -> DockerResponse {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = data.range(of: separator) else {
            throw SocketUploadError.protocolViolation("нет конца заголовков")
        }
        let head = String(decoding: data[data.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw SocketUploadError.protocolViolation("пустой ответ")
        }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2)
        guard statusParts.count >= 2, statusParts[0].hasPrefix("HTTP/"), let status = Int(statusParts[1]) else {
            throw SocketUploadError.protocolViolation("непонятная строка состояния «\(statusLine)»")
        }
        lines.removeFirst()
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        var body = Data(data[headerEnd.upperBound...])
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            body = try unchunk(body)
        }
        return DockerResponse(status: status, body: body)
    }

    /// Тело `Transfer-Encoding: chunked` → тело без рамок.
    static func unchunk(_ data: Data) throws -> Data {
        var result = Data()
        var index = data.startIndex
        while index < data.endIndex {
            guard let lineEnd = data.range(of: Data("\r\n".utf8), in: index..<data.endIndex) else {
                throw SocketUploadError.protocolViolation("чанк без перевода строки")
            }
            let sizeText = String(decoding: data[index..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map(String.init) ?? ""
            guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16) else {
                throw SocketUploadError.protocolViolation("непонятный размер чанка «\(sizeText)»")
            }
            if size == 0 { break }
            let start = lineEnd.upperBound
            guard let end = data.index(start, offsetBy: size, limitedBy: data.endIndex) else {
                throw SocketUploadError.protocolViolation("чанк короче объявленного")
            }
            result.append(data[start..<end])
            index = data.index(end, offsetBy: 2, limitedBy: data.endIndex) ?? data.endIndex
        }
        return result
    }

    static func target(_ request: DockerRequest) -> String {
        guard !request.query.isEmpty else { return request.path }
        var components = URLComponents()
        components.path = request.path
        components.queryItems = request.query.sorted { $0.key < $1.key }.map {
            URLQueryItem(name: $0.key, value: $0.value)
        }
        return components.string ?? request.path
    }

    private func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                #if canImport(Darwin)
                let written = write(fd, base.advanced(by: offset), raw.count - offset)
                #else
                let written = send(fd, base.advanced(by: offset), raw.count - offset, Int32(MSG_NOSIGNAL))
                #endif
                if written > 0 {
                    offset += written
                    continue
                }
                if written < 0 && errno == EINTR { continue }
                if written < 0 && (errno == EPIPE || errno == ECONNRESET) {
                    throw SocketUploadError.cancelled
                }
                if written < 0 {
                    throw SocketUploadError.write(String(cString: strerror(errno)))
                }
                throw SocketUploadError.write("сокет не принял данные (0 байт)")
            }
        }
    }
}
