// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Линейный клиент гостевого control-канала (порт 2376 внутри гостя,
/// проброшен QEMU на loopback: `dockerPort + 2`).
///
/// Протокол простой: одна строка команды (`snapshots`, `freeze`, `thaw`,
/// `sync`) на соединение, ответ — строки до закрытия сокета (`ok`, `err <код>`).
/// Канал обслуживает `socat` + `stead-control-handler`: соединение закрывается
/// после ответа.
struct GuestControlClient: Sendable {
    let port: Int
    /// Сколько ждать ответа: `snapshots` и `freeze` на TCG-госте идут десятками
    /// секунд, поэтому верхняя граница — минуты, а не секунды.
    let timeout: TimeInterval

    init(port: Int, timeout: TimeInterval = 600) {
        self.port = port
        self.timeout = timeout
    }

    func send(_ command: String) throws -> String {
        let fd = try connectSocket()
        defer { close(fd) }

        let payload = Array((command + "\n").utf8)
        var written = 0
        while written < payload.count {
            let result = payload.withUnsafeBytes { raw in
                write(fd, raw.baseAddress!.advanced(by: written), payload.count - written)
            }
            if result < 0 {
                if errno == EINTR { continue }
                throw GuestControlError.writeFailed(String(cString: strerror(errno)))
            }
            written += result
        }

        let deadline = Date().addingTimeInterval(timeout)
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                throw GuestControlError.timeout(seconds: timeout)
            }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(min(remaining, 1) * 1000) + 1)
            if ready < 0 {
                if errno == EINTR { continue }
                throw GuestControlError.readFailed(String(cString: strerror(errno)))
            }
            if ready == 0 { continue }
            let got = read(fd, &buffer, buffer.count)
            if got < 0 {
                if errno == EINTR { continue }
                throw GuestControlError.readFailed(String(cString: strerror(errno)))
            }
            if got == 0 {
                break
            }
            response.append(contentsOf: buffer[0..<got])
            // Ответ обработчика всегда одна короткая строка (`ok` / `err N`):
            // дождались перевода строки — не держим соединение до таймаута.
            if response.contains(0x0A) {
                break
            }
        }
        guard let text = String(data: response, encoding: .utf8) else {
            throw GuestControlError.badReply("ответ не в UTF-8")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func connectSocket() throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0 {
            throw GuestControlError.socketFailed(String(cString: strerror(errno)))
        }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif

        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            let reason = String(cString: strerror(errno))
            close(fd)
            throw GuestControlError.connectFailed(port: port, reason: reason)
        }
        return fd
    }
}

enum GuestControlError: Error, CustomStringConvertible {
    case socketFailed(String)
    case connectFailed(port: Int, reason: String)
    case writeFailed(String)
    case readFailed(String)
    case timeout(seconds: TimeInterval)
    case badReply(String)

    var description: String {
        switch self {
        case .socketFailed(let reason):
            return "сокет control-канала: \(reason)"
        case .connectFailed(let port, let reason):
            return "control-канал 127.0.0.1:\(port) недоступен: \(reason)"
        case .writeFailed(let reason):
            return "control-канал: запись не удалась: \(reason)"
        case .readFailed(let reason):
            return "control-канал: чтение не удалось: \(reason)"
        case .timeout(let seconds):
            return "control-канал не ответил за \(Int(seconds)) с"
        case .badReply(let reason):
            return "control-канал: непонятный ответ: \(reason)"
        }
    }
}
