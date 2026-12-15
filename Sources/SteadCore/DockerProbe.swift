import Foundation

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Строка `docker image list`, полученная из живого Docker API (`/images/json`).
public struct DockerImage: Equatable, Sendable {
    public let references: [String]
    public let id: String
    public let sizeBytes: Int64
    public let created: Int64

    public init(references: [String], id: String, sizeBytes: Int64, created: Int64 = 0) {
        self.references = references
        self.id = id
        self.sizeBytes = sizeBytes
        self.created = created
    }

    public var displayName: String {
        if let first = references.first { return first }
        return "<none> ( \(String(id.prefix(12))) )"
    }
}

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
        guard let images = imageList(port: port, timeout: timeout) else { return false }
        let short = reference.split(separator: "/").last.map(String.init) ?? reference
        return images.contains { image in
            image.references.contains { tag in
                tag == reference || tag == short || tag.hasSuffix("/" + short)
            }
        }
    }

    /// Живой `docker image list`: `GET /images/json`.
    /// Возвращает nil, если Docker API не ответил или ответ не разобрался;
    /// пустой массив — Docker ответил, но образов нет.
    public static func imageList(port: UInt16, timeout: TimeInterval = 5.0) -> [DockerImage]? {
        guard let raw = httpGet(port: port, path: "/images/json", timeout: timeout) else { return nil }
        guard let separator = raw.range(of: "\r\n\r\n") else { return nil }
        let head = raw[..<separator.lowerBound]
        guard head.hasPrefix("HTTP/1."), head.contains(" 200") else { return nil }
        let body = String(raw[separator.upperBound...])
        return parseImages(body)
    }

    /// Разбор тела ответа Docker API `/images/json`.
    public static func parseImages(_ body: String) -> [DockerImage]? {
        guard let data = body.data(using: .utf8) else { return nil }
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        return array.map { item in
            let tags = item["RepoTags"] as? [String] ?? []
            let id = item["Id"] as? String ?? ""
            let size = (item["Size"] as? NSNumber)?.int64Value ?? 0
            let created = (item["Created"] as? NSNumber)?.int64Value ?? 0
            return DockerImage(references: tags, id: id, sizeBytes: size, created: created)
        }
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
