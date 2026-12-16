import Foundation

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Управление гостем через `stead-control`/`stead-ctl` (TCP 2376 внутри
/// гостя, порт `dockerPort + 2` на loopback телефона):
/// `ping` — готов ли ранний шлагбаум; `go` — продолжить загрузку дисков и
/// Docker; `quiesce` — штатно остановить контейнеры и синхронизировать диски
/// перед реальным выключением ВМ; `status` — пройден ли шлагбаум.
public enum GuestControl {
    public static var defaultPort: UInt16 { EngineStatus.defaultDockerPort + 2 }

    /// Отправить команду и получить строку ответа (`ok`, `err`, `ready`…).
    /// Возвращает nil, если гость не принял соединение или не ответил.
    public static func send(
        command: String,
        port: UInt16 = GuestControl.defaultPort,
        timeout: TimeInterval = 180
    ) -> String? {
        guard port > 0 else { return nil }
        let descriptor = socket(AF_INET, streamType, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var tv = timeval()
        tv.tv_sec = Int(timeout)
        tv.tv_usec = 0
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                connect(descriptor, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return nil }

        let bytes = Array((command + "\n").utf8)
        var offset = 0
        while offset < bytes.count {
            let sent = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return write(descriptor, base.advanced(by: offset), bytes.count - offset)
            }
            if sent <= 0 { return nil }
            offset += sent
        }
        var buffer = [UInt8](repeating: 0, count: 256)
        let received = read(descriptor, &buffer, buffer.count)
        guard received > 0 else { return nil }
        let line = String(decoding: buffer[0..<received], as: UTF8.self)
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .first.map(String.init) ?? ""
        return line.trimmingCharacters(in: .whitespaces)
    }

    private static var streamType: Int32 {
        #if canImport(Darwin)
        return SOCK_STREAM
        #else
        return Int32(SOCK_STREAM.rawValue)
        #endif
    }
}
