import Foundation

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Проверка готовности Docker на loopback-порту.
///
/// Готовность — это не «порт открылся», а настоящий ответ Docker API:
/// `GET /_ping` → `HTTP/1.x 200`. Так индикатор не загорится раньше времени.
public enum DockerProbe {
    static var socketStreamType: Int32 {
        #if canImport(Darwin)
        return SOCK_STREAM
        #else
        return Int32(SOCK_STREAM.rawValue)
        #endif
    }

    public static func ping(port: UInt16, timeout: TimeInterval = 1.0) -> Bool {
        guard port > 0 else { return false }
        let descriptor = socket(AF_INET, socketStreamType, 0)
        guard descriptor >= 0 else { return false }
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
        guard connected == 0 else { return false }

        let request = "GET /_ping HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n"
        guard sendAll(descriptor, bytes: Array(request.utf8)) else { return false }

        var buffer = [UInt8](repeating: 0, count: 256)
        let received = read(descriptor, &buffer, buffer.count)
        guard received > 0 else { return false }
        let head = String(decoding: buffer[0..<received], as: UTF8.self)
        guard head.hasPrefix("HTTP/1.") else { return false }
        return head.contains(" 200")
    }

    /// Есть ли в Docker образ с указанной ссылкой (по `GET /images/json`).
    public static func hasImage(port: UInt16, reference: String, timeout: TimeInterval = 3.0) -> Bool {
        guard let response = httpGet(port: port, path: "/images/json", timeout: timeout) else {
            return false
        }
        let short = reference.split(separator: "/").last.map(String.init) ?? reference
        return response.contains("\"\(reference)\"") || response.contains("\"\(short)\"")
    }

    private static func httpGet(port: UInt16, path: String, timeout: TimeInterval) -> String? {
        guard port > 0 else { return nil }
        let descriptor = socket(AF_INET, socketStreamType, 0)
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
        let request = "GET \(path) HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n"
        guard sendAll(descriptor, bytes: Array(request.utf8)) else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let received = read(descriptor, &buffer, buffer.count)
            if received <= 0 { break }
            data.append(buffer, count: received)
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func sendAll(_ descriptor: Int32, bytes: [UInt8]) -> Bool {
        var offset = 0
        var sent = 0
        bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            while offset < raw.count {
                let done = write(descriptor, base.advanced(by: offset), raw.count - offset)
                if done <= 0 {
                    sent = -1
                    return
                }
                offset += done
            }
            sent = offset
        }
        return sent == offset
    }
}
