// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Маленький http-слушатель на `127.0.0.1`, который отдаёт профиль `.mobileconfig`.
///
/// Работает на BSD-сокетах, а не на `Network.framework`: во-первых,
/// `Network` есть только в Darwin, а правила раздачи проверяются тестами ядра
/// на Linux; во-вторых, слушатель крошечный — один путь, один ответ. Никакого
/// состояния между запросами нет, поэтому потокобезопасность сводится к
/// одному сокету, который закрывает ``stop()``.
public final class ProfileServer: @unchecked Sendable {
    public enum Failure: Error, Equatable, CustomStringConvertible, LocalizedMessageError {
        case socket(Int32)
        case bind(Int32)
        case listen(Int32)
        case notStarted

        /// Причина словами: ключ и аргументы, слова выбирает приложение.
        public var message: LocalizedMessage {
            switch self {
            case let .socket(code):
                return LocalizedMessage("https.profile.error.socket", .text("\(code)"))
            case let .bind(code):
                return LocalizedMessage("https.profile.error.bind", .text("\(code)"))
            case let .listen(code):
                return LocalizedMessage("https.profile.error.listen", .text("\(code)"))
            case .notStarted:
                return .text("https.profile.error.not.started")
            }
        }

        /// Машинная запись для журнала и отладки.
        public var description: String { message.logText }
    }

    private let lock = NSLock()
    private var socketFD: Int32 = -1
    private var _port: Int = 0
    private let profile: @Sendable () -> Data?
    private let queue = DispatchQueue(label: "dev.stead.profile-server")

    /// - Parameters:
    ///   - port: 0 — выбрать свободный порт самим (так и делает приложение);
    ///     номер нужен только тестам.
    ///   - profile: содержимое профиля на момент запроса. `nil` — CA ещё не
    ///     создан: ответ 404.
    public init(port: Int = 0, profile: @escaping @Sendable () -> Data?) {
        self.requestedPort = port
        self.profile = profile
    }

    private let requestedPort: Int

    /// Порт, который слушатель занял на самом деле.
    public var port: Int {
        lock.lock(); defer { lock.unlock() }
        return _port
    }

    /// Адрес профиля; `nil`, пока слушатель не запущен.
    public var url: URL? {
        let current = port
        return current > 0 ? ProfileServing.url(port: current) : nil
    }

    /// Поднять слушатель и начать принимать запросы.
    public func start() throws {
        #if canImport(Darwin)
        let streamType = SOCK_STREAM
        #else
        let streamType = Int32(SOCK_STREAM.rawValue)
        #endif
        let fd = socket(AF_INET, streamType, 0)
        guard fd >= 0 else { throw Failure.socket(errno) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(requestedPort).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                bind(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            close(fd)
            throw Failure.bind(code)
        }
        guard listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            throw Failure.listen(code)
        }

        // Порт мог выбрать сам код (передали 0) — узнаём номер у сокета.
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                getsockname(fd, socketAddress, &length)
            }
        }
        guard named == 0 else {
            close(fd)
            throw Failure.bind(errno)
        }

        lock.lock()
        if socketFD >= 0 {
            lock.unlock()
            close(fd)
            throw Failure.bind(EADDRINUSE)
        }
        socketFD = fd
        _port = Int(UInt16(bigEndian: actual.sin_port))
        lock.unlock()

        queue.async { [weak self] in self?.acceptLoop(fd) }
    }

    /// Остановить слушатель; запросы в работе дохнут по закрытому дескриптору.
    public func stop() {
        lock.lock()
        let fd = socketFD
        socketFD = -1
        _port = 0
        lock.unlock()
        guard fd >= 0 else { return }
        shutdown(fd, Int32(SHUT_RDWR))
        close(fd)
    }

    deinit { stop() }

    // MARK: - Внутреннее

    private func acceptLoop(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                // Транзиентный обрыв до `accept` (EINTR) не повод гасить
                // слушатель; закрытый чужим `stop()` сокет — повод.
                if errno == EINTR { continue }
                break
            }
            serve(client)
        }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        #if canImport(Darwin)
        var noPipe: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noPipe, socklen_t(MemoryLayout<Int32>.size))
        #endif
        // Висящий клиент не должен держать очередь: у нас одна нить на accept.
        var timeout = timeval()
        timeout.tv_sec = 5
        timeout.tv_usec = 0
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var request = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while request.count < 16 * 1024 {
            let readCount = read(client, &buffer, buffer.count)
            if readCount <= 0 { break }
            request.append(contentsOf: buffer[0..<readCount])
            if request.range(of: Data("\r\n\r\n".utf8)) != nil { break }
        }

        let response = ProfileServing.response(
            requestLine: ProfileServing.requestLine(request),
            profile: profile()
        )
        writeAll(response, to: client)
    }

    private func writeAll(_ data: Data, to fd: Int32) {
        var offset = 0
        let total = data.count
        while offset < total {
            #if canImport(Darwin)
            let flags: Int32 = 0
            #else
            let flags = Int32(MSG_NOSIGNAL)
            #endif
            let written = data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return send(fd, base.advanced(by: offset), total - offset, flags)
            }
            if written <= 0 {
                if errno == EINTR { continue }
                break
            }
            offset += written
        }
    }
}
