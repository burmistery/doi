// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

#if canImport(Darwin)
import Darwin
#endif

/// Адрес телефона в локальной сети.
///
/// Нужен, чтобы проверить сервис с ноутбука: приложение показывает его в
/// настройках, а порты публикуются на все интерфейсы, не только в loopback.
enum LocalNetwork {
    /// IPv4-адрес Wi-Fi (`en0`), иначе первый не-loopback адрес.
    static func address() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }

        var fallback: String?
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let interface = cursor {
            defer { cursor = interface.pointee.ifa_next }
            guard let sockaddr = interface.pointee.ifa_addr else { continue }
            guard sockaddr.pointee.sa_family == UInt8(AF_INET) else { continue }

            let flags = Int32(interface.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                sockaddr,
                socklen_t(sockaddr.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let address = String(cString: host)

            let name = String(cString: interface.pointee.ifa_name)
            if name == "en0" { return address }
            if fallback == nil { fallback = address }
        }
        return fallback
    }

    /// Ссылка на сервис с другого устройства.
    static func serviceURL(port: Int) -> String? {
        guard let address = address() else { return nil }
        return "http://\(address):\(port)"
    }
}
