// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Сетевой адрес телефона: имя интерфейса и IPv4.
///
/// Нужен, чтобы отличить Wi-Fi от мобильной сети: по Wi-Fi сервис открывается с
/// ноутбука, по мобильной — нет, и обещать обратное нельзя.
public struct NetworkRoute: Equatable, Sendable, Hashable {
    public enum Kind: String, Equatable, Sendable, Hashable {
        /// Локальная сеть: на iPhone это `en0`.
        case wifi
        /// Точка доступа: телефон раздаёт интернет сам (`bridge100`/`ap1`).
        /// Другие устройства подключены прямо к нему, поэтому адрес годится.
        case hotspot
        /// Мобильная сеть: `pdp_ip0`. Другим устройствам такой адрес недоступен.
        case cellular
        /// Проводной интерфейс — тоже локальная сеть.
        case wired
        /// Всё остальное: туннели, мосты, AirDrop.
        case other
    }

    public let interface: String
    public let address: String

    public init(interface: String, address: String) {
        self.interface = interface
        self.address = address
    }

    /// Вид сети по имени интерфейса: система не отдаёт его иначе, а имена
    /// устойчивы (`en0`, `en1`, `pdp_ip0`, `bridge100`).
    public var kind: Kind {
        if interface.hasPrefix("pdp_ip") { return .cellular }
        // Точка доступа: на iOS это мост `bridge100` (адрес 172.20.10.1), на
        // macOS — `ap1`. Отличать её от Wi-Fi важно: она работает без Wi-Fi.
        if interface.hasPrefix("ap") || interface.hasPrefix("bridge") { return .hotspot }
        if interface.hasPrefix("en") { return .wifi }
        if interface.hasPrefix("eth") { return .wired }
        return .other
    }

    /// Годится ли адрес другому устройству: loopback и link-local (169.254.*)
    /// видны только самому телефону.
    public var isUsable: Bool {
        guard !address.isEmpty else { return false }
        if address.hasPrefix("127.") { return false }
        if address.hasPrefix("169.254.") { return false }
        return true
    }
}

/// Как телефон виден в сети: адреса по интерфейсам и главный вывод — можно ли
/// открыть сервис с другого устройства.
public struct DevicePresence: Equatable, Sendable {
    public let routes: [NetworkRoute]

    public init(routes: [NetworkRoute]) {
        // Туннели, мосты и AirDrop к «сети, из которой видно телефон»
        // отношения не имеют: остаются Wi-Fi, мобильная и проводная.
        self.routes = routes.filter { $0.isUsable && $0.kind != .other }
    }

    public static let none = DevicePresence(routes: [])

    /// Адрес в Wi-Fi — он и есть «адрес телефона» для других устройств.
    public var wifiAddress: String? {
        routes.first { $0.kind == .wifi }?.address
    }

    /// Адрес в мобильной сети. Показываем его честно, но делиться им нельзя:
    /// это адрес оператора, а не локальной сети.
    public var cellularAddress: String? {
        routes.first { $0.kind == .cellular }?.address
    }

    /// Адрес точки доступа: телефон раздаёт сеть сам, и подключённые к нему
    /// устройства видят его именно по этому адресу.
    public var hotspotAddress: String? {
        routes.first { $0.kind == .hotspot }?.address
    }

    /// Адрес, по которому телефон открывается с ноутбука, если он есть.
    ///
    /// Точка доступа — тоже локальная сеть: с телефона, который её раздаёт,
    /// сервис открывается. Мобильная сеть сюда не входит.
    public var shareableAddress: String? {
        routes.first { $0.kind == .wifi || $0.kind == .wired || $0.kind == .hotspot }?.address
    }

    public var hasWiFi: Bool { wifiAddress != nil }

    /// Можно ли открыть сервис с другого устройства.
    public var canBeReached: Bool { shareableAddress != nil }
}
