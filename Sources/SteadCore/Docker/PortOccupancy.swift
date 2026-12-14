// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Кто держит порт на телефоне — не «занят», а с именем держателя.
///
/// Владелец формулирует так: `занят службой X` или `занят контейнером Y`
/// (`t_b2002cb4`). Поэтому занятость — не просто множество номеров, а карта
/// «номер → держатель»: сообщение всегда называет виновника, а не заставляет
/// человека искать его самому.
public enum PortHolder: Equatable, Sendable {
    /// Контейнер, чей порт опубликован в docker: он и держит номер.
    case container(id: String, name: String)
    /// Наш сервис: за ним закреплён номер (`ports.json`) или он объявлен в портах.
    case service(id: String, title: String)
    /// Служба самого приложения на телефоне: Docker API, QMP-монитор движка,
    /// проброс порта в гостя. Контейнера за ней нет, но порт занят.
    case appService(name: LocalizedMessage)
    /// Другой порт той же формы: держатель — добавляемый сервис.
    case formRow

    /// Имя держателя без склонения: `nginx`, `Мой сайт`, `Docker API приложения`.
    public var title: LocalizedMessage {
        switch self {
        case .container(_, let name): return LocalizedMessage("core.text.as.is", .text(name))
        case .service(_, let title): return LocalizedMessage("core.text.as.is", .text(title))
        case .appService(let name): return name
        case .formRow: return .text("port.holder.other.row.title")
        }
    }

    /// «контейнером «nginx»» — подставляется в сообщение как есть.
    public var culprit: LocalizedMessage {
        switch self {
        case .container(_, let name):
            return LocalizedMessage("port.holder.container.culprit", .text(name))
        case .service(_, let title):
            return LocalizedMessage("port.holder.service.culprit", .text(title))
        case .appService(let name):
            return LocalizedMessage("port.holder.app.service.culprit", .message(name))
        case .formRow:
            return .text("port.holder.other.row.culprit")
        }
    }
}

/// Занятые порты устройства с именами держателей.
///
/// Источники — по убыванию «настоящести»:
/// 1. опубликованные порты существующих контейнеров (`docker ps`);
/// 2. службы самого приложения — реально слушающие на телефоне;
/// 3. закреплённые за сервисами номера (определения, `ports.json`);
/// 4. порты из других строк формы.
///
/// Удалённого контейнера здесь быть не может: он приходит снимком, а снимок
/// после удаления его не содержит (`ContainerRemovals`). Это и есть правило
/// «после удаления порт свободен» — считается по актуальному состоянию, а не
/// по памяти о прошлом.
public struct PortOccupancy: Equatable, Sendable {
    /// Закреплённый за сервисом номер: определение, а не публикация.
    public struct Claim: Equatable, Sendable {
        public var serviceID: String
        public var title: String
        public var port: Int

        public init(serviceID: String, title: String, port: Int) {
            self.serviceID = serviceID
            self.title = title
            self.port = port
        }
    }

    /// Локальный слушатель телефона: порт держит не контейнер, а наш процесс.
    public struct Listener: Equatable, Sendable {
        public var port: Int
        /// Имя службы: у своих — из каталога, у проброса — как назвал вызывающий.
        public var name: LocalizedMessage

        public init(port: Int, name: LocalizedMessage) {
            self.port = port
            self.name = name
        }

        /// Слушатель с именем-строкой: так приходит проброс порта из приложения.
        public init(port: Int, name: String) {
            self.init(port: port, name: LocalizedMessage("core.text.as.is", .text(name)))
        }
    }

    /// Порты, которые держит сам процесс приложения. Те же значения, что в
    /// `PortPicker.appReservedPorts`, но с человеческими именами — их и читает
    /// сообщение о занятости.
    public static let appListeners: [Listener] = [
        Listener(port: PortPicker.guestDockerAPI, name: .text("port.listener.docker.api.guest")),
        Listener(port: PortPicker.appDockerAPI, name: .text("port.listener.docker.api.app")),
        Listener(port: PortPicker.qmpMonitor, name: .text("port.listener.qmp")),
    ]

    /// Номер → кто держит.
    public private(set) var holders: [Int: PortHolder]

    public init(
        containers: [ContainerSummary] = [],
        claims: [Claim] = [],
        listeners: [Listener] = PortOccupancy.appListeners,
        ignoring serviceID: String? = nil,
        extra: Set<Int> = []
    ) {
        var holders: [Int: PortHolder] = [:]
        // Порядок важен: первый записавший держателя и выигрывает в сообщении.
        // Контейнер настоящее определения — он держит порт прямо сейчас.
        for container in containers {
            for port in container.publicPorts where holders[port] == nil {
                holders[port] = .container(id: container.id, name: container.displayName)
            }
        }
        for listener in listeners where holders[listener.port] == nil {
            holders[listener.port] = .appService(name: listener.name)
        }
        // Свой номер не считаем занятым: сервис перезапускают на том же номере.
        for claim in claims where claim.serviceID != (serviceID ?? "") {
            if holders[claim.port] == nil {
                holders[claim.port] = .service(id: claim.serviceID, title: claim.title)
            }
        }
        for port in extra where holders[port] == nil {
            holders[port] = .formRow
        }
        self.holders = holders
    }

    public var occupiedPorts: Set<Int> { Set(holders.keys) }

    public func holder(of port: Int) -> PortHolder? { holders[port] }

    public func isFree(_ port: Int) -> Bool { holders[port] == nil }

    /// Сообщение о занятости для подсказки под полем: называет держателя и
    /// показывает, какой номер достанется сервису вместо занятого.
    ///
    /// `nil` — порт свободен, говорить нечего.
    public func busyMessage(port: Int, offered: Int) -> LocalizedMessage? {
        guard let holder = holders[port] else { return nil }
        if offered == port {
            return LocalizedMessage("port.busy", .number(port), .message(holder.culprit))
        }
        return LocalizedMessage(
            "port.busy.offered",
            .number(port),
            .message(holder.culprit),
            .number(offered),
            .number(port)
        )
    }
}
