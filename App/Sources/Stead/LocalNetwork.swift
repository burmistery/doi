// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import SteadCore

#if canImport(Darwin)
import Darwin
#endif

/// Адрес телефона в локальной сети.
///
/// Нужен, чтобы проверить сервис с ноутбука: приложение показывает его в
/// настройках, а порты публикуются на все интерфейсы, не только в loopback.
/// Wi-Fi и мобильная сеть различаются: по мобильной другой устройство до
/// телефона не дотянется, и делать вид, что дотянется, нельзя.
enum LocalNetwork {
    /// Все IPv4-адреса телефона с именами интерфейсов.
    static func routes() -> [NetworkRoute] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var routes: [NetworkRoute] = []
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
            let name = String(cString: interface.pointee.ifa_name)
            routes.append(NetworkRoute(interface: name, address: String(cString: host)))
        }
        return routes
    }

    /// Как телефон виден в сети: Wi-Fi, мобильная сеть или ничего.
    static func presence() -> DevicePresence {
        DevicePresence(routes: routes())
    }

    /// IPv4-адрес, по которому телефон виден другому устройству: Wi-Fi, точка
    /// доступа или кабель.
    ///
    /// Мобильная сеть сюда не входит: её адрес другим устройствам недоступен, и
    /// называть его «сетевым адресом» значит обещать несуществующий доступ
    /// (владелец, 14.12: «Мы можем только по Wi-Fi/точке доступа подключиться»).
    static func address() -> String? {
        presence().shareableAddress
    }

    /// Адреса сервиса: одно правило (`ServiceEndpoints`) на все три кнопки —
    /// «открыть в браузере», «поделиться» и QR.
    ///
    /// Последний известный адрес помним между запусками: QR-код должен
    /// показываться и тогда, когда сети нет вовсе (владелец, 14.12).
    static func endpoints(port: Int) -> ServiceEndpoints {
        let endpoints = ServiceEndpoints.make(
            port: port,
            routes: routes(),
            lastKnown: lastKnownRoutes()
        )
        if endpoints.isLive, !endpoints.hosts.isEmpty { remember(endpoints.hosts) }
        return endpoints
    }

    /// Ключ `UserDefaults` со списком «интерфейс, адрес».
    private static let lastKnownKey = "stead.network.lastKnownAddresses"

    /// Запомненные адреса телефона: пусто — телефон ещё не был ни в одной сети.
    static func lastKnownRoutes() -> [NetworkRoute] {
        let stored = UserDefaults.standard.array(forKey: lastKnownKey) as? [[String]] ?? []
        return stored.compactMap { pair in
            guard pair.count == 2, !pair[1].isEmpty else { return nil }
            return NetworkRoute(interface: pair[0], address: pair[1])
        }
    }

    private static func remember(_ hosts: [ServiceEndpoints.Host]) {
        UserDefaults.standard.set(hosts.map { [$0.interface, $0.address] }, forKey: lastKnownKey)
    }
}
