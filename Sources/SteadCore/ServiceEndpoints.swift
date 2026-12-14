// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Адреса запущенного сервиса: один — для этого iPhone, другой — для остальных
/// устройств.
///
/// Это единственное место, где решается, какой адрес кому отдавать. Правило
/// короткое: «открыть в браузере» получает loopback (`127.0.0.1`), а
/// «поделиться» и QR — адрес телефона в сети, и он не может быть loopback.
///
/// Раньше каждый экран выбирал адрес сам: приложение отдавало адрес Wi-Fi, а
/// при его отсутствии подставляло `127.0.0.1` — «поделиться» в мобильной сети
/// предлагало ссылку на сам телефон, а QR-код пропадал вовсе
/// (владелец, 14.12). Теперь адрес считается один раз здесь.
public struct ServiceEndpoints: Equatable, Sendable {
    /// Вид адреса телефона. По нему решается, что обещать человеку.
    public enum HostKind: String, Equatable, Sendable, CaseIterable {
        /// Локальная сеть (`en0`): видна и телефону, и другим устройствам.
        case wifi
        /// Точка доступа: телефон сам раздаёт сеть, другие подключаются к нему.
        case hotspot
        /// Проводной интерфейс.
        case wired
        /// Мобильная сеть оператора: другим устройствам обычно недоступна.
        case cellular

        /// Чем меньше номер, тем охотнее отдаём адрес другим устройствам.
        /// Точка доступа стоит выше кабеля: телефон, раздающий сеть, — обычный
        /// случай, а кабеля у iPhone нет вовсе.
        public var order: Int {
            switch self {
            case .wifi: return 0
            case .hotspot: return 1
            case .wired: return 2
            case .cellular: return 3
            }
        }

        /// Адрес виден другому устройству без оговорок.
        public var isLocal: Bool { self != .cellular }

        /// Подпись вида сети для списка адресов: «Wi-Fi», «Точка доступа».
        public var title: LocalizedMessage {
            LocalizedMessage.text("address.kind.\(rawValue)")
        }
    }

    /// Один адрес телефона: интерфейс, по которому он получен, и сам IPv4.
    public struct Host: Equatable, Sendable {
        public let kind: HostKind
        public let interface: String
        public let address: String

        public init(kind: HostKind, interface: String, address: String) {
            self.kind = kind
            self.interface = interface
            self.address = address
        }

        /// `http://<ip>:<порт>` — адрес для другого устройства.
        public func url(port: Int) -> String {
            ServiceAddress.external(port: port, host: address)
        }

        /// `http://<ip>` — адрес телефона без порта.
        ///
        /// Нужен там, где порт назвать нельзя: он свой у каждого контейнера, и
        /// общая инструкция «откройте адрес телефона» с одним чужим портом
        /// отправляла человека не туда (владелец, 14.12).
        public var hostURL: String {
            "http://\(address)"
        }

        /// `192.168.1.7:8080` — то, что человек копирует и диктует.
        public func label(port: Int) -> String {
            "\(address):\(port)"
        }
    }

    /// Откуда взят адрес для других устройств.
    public enum Source: Equatable, Sendable {
        /// Сеть есть прямо сейчас.
        case current
        /// Сети нет: адрес последний известный. QR остаётся на экране, а рядом
        /// сказано, что код сработает только в общей сети.
        case remembered
        /// Адреса нет вовсе: телефон ещё не был ни в одной сети (или был только
        /// в мобильной — её адрес другим устройствам не годится).
        case none
    }

    public let port: Int
    /// Адрес этого iPhone — единственный для «открыть в браузере».
    public let localURL: String
    /// Все адреса телефона, по которым другое устройство действительно может
    /// подключиться: Wi-Fi, точка доступа, кабель — по приоритету. Мобильной
    /// сети здесь нет: её IP другим устройствам не виден, и показывать его
    /// значит обещать несуществующий доступ (владелец, 14.12).
    public let hosts: [Host]
    /// Адрес для других устройств: QR, «поделиться», карточка.
    public let share: Host?
    public let source: Source
    /// Телефон в мобильной сети, а локального адреса нет ни сейчас, ни раньше:
    /// тогда предупреждение объясняет, что подключиться можно только по Wi-Fi
    /// или точке доступа.
    public let cellularOnly: Bool

    public init(
        port: Int,
        localURL: String,
        hosts: [Host],
        share: Host?,
        source: Source,
        cellularOnly: Bool = false
    ) {
        self.port = port
        self.localURL = localURL
        self.hosts = hosts
        self.share = share
        self.source = source
        self.cellularOnly = cellularOnly
    }

    /// `http://<ip>:<порт>` для «поделиться», QR и других устройств.
    /// nil — делиться нечем. Loopback здесь не появляется никогда.
    public var shareURL: String? {
        share.map { $0.url(port: port) }
    }

    /// `http://<ip>` — адрес телефона без порта: порт у каждого контейнера свой.
    public var shareHostURL: String? {
        share.map(\.hostURL)
    }

    /// `192.168.1.7:8080` без схемы — для подписи и копирования.
    public var shareLabel: String? {
        share.map { $0.label(port: port) }
    }

    /// `127.0.0.1:8080` — подпись адреса этого iPhone.
    public var localLabel: String {
        "\(ServiceAddress.loopbackHost):\(port)"
    }

    /// Адрес для других устройств известен прямо сейчас (не из памяти).
    public var isLive: Bool { source == .current }

    /// Что сказать рядом с QR-кодом: показывать его можно всегда, а вот
    /// сработает он только у устройства в той же сети.
    public var guidance: LocalizedMessage {
        switch source {
        case .remembered:
            return .text("endpoint.warning.remembered")
        case .none:
            // Мобильный адрес не показываем вовсе, поэтому причина одна и та
            // же: локальной сети нет. Строкой про мобильную сеть говорим, что
            // дело именно в ней, — и что делать.
            return cellularOnly
                ? .text("endpoint.warning.cellular")
                : .text("endpoint.warning.none")
        case .current:
            return .text("endpoint.hint.same.network")
        }
    }

    /// Адреса сервиса по маршрутам телефона.
    ///
    /// - Parameters:
    ///   - port: опубликованный порт на телефоне.
    ///   - routes: адреса интерфейсов сейчас.
    ///   - lastKnown: адреса, запомненные в прошлый раз. Нужны, когда сети нет:
    ///     QR-код остаётся на экране с последним известным адресом.
    public static func make(
        port: Int,
        routes: [NetworkRoute],
        lastKnown: [NetworkRoute] = []
    ) -> ServiceEndpoints {
        let current = hosts(from: routes)
        let local = ServiceAddress.loopback(port: port)
        // Мобильная сеть — единственный признак того, что телефон в сети, но
        // подключиться к нему нельзя: отсюда отдельная строка-объяснение.
        let cellular = routes.contains { $0.kind == .cellular && $0.isUsable }
        if let first = current.first {
            return ServiceEndpoints(
                port: port,
                localURL: local,
                hosts: current,
                share: first,
                source: .current
            )
        }
        let remembered = hosts(from: lastKnown)
        return ServiceEndpoints(
            port: port,
            localURL: local,
            hosts: remembered,
            share: remembered.first,
            source: remembered.isEmpty ? .none : .remembered,
            cellularOnly: remembered.isEmpty && cellular
        )
    }

    /// Маршруты → адреса, по которым другое устройство может подключиться.
    ///
    /// Мобильная сеть отсекается здесь, а не на экране: одно правило на QR,
    /// «поделиться», карточку и настройки. Раньше в подробностях был виден и её
    /// IP, и владелец справедливо спрашивал, почему в адресе телефона два IP.
    public static func hosts(from routes: [NetworkRoute]) -> [Host] {
        var seen = Set<String>()
        var result: [Host] = []
        for route in routes where route.isUsable {
            guard let kind = hostKind(route.kind), kind.isLocal else { continue }
            guard seen.insert(route.address).inserted else { continue }
            result.append(Host(kind: kind, interface: route.interface, address: route.address))
        }
        // `sorted` устойчив в Swift: адреса одного вида сохраняют порядок
        // интерфейсов, поэтому выбор между двумя Wi-Fi стабилен.
        return result.sorted { $0.kind.order < $1.kind.order }
    }

    private static func hostKind(_ kind: NetworkRoute.Kind) -> HostKind? {
        switch kind {
        case .wifi: return .wifi
        case .hotspot: return .hotspot
        case .wired: return .wired
        case .cellular: return .cellular
        case .other: return nil
        }
    }
}
