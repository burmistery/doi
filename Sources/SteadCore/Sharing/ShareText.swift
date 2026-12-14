// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что можно сказать про «Поделиться» у карточки: готово ли, и если нет — почему.
///
/// Раньше пункт просто исчезал, когда адреса не было (`AppModel.url(for:)`
/// отдаёт `nil` без опубликованного порта), и человек видел пустое место без
/// объяснения. Здесь отказ — такое же состояние, как «готово».
public enum ShareAvailability: Equatable, Sendable {
    /// Адрес есть: `text` — то, что уходит в системный лист, `qrCode` — строка
    /// для QR (тот же адрес).
    case ready(text: ShareText, qrCode: String)
    /// Контейнер не запущен — ссылка не откроется, пока он не заработает.
    case notRunning
    /// У контейнера нет опубликованного порта: делиться нечем.
    case noPublishedPort
    /// В этом режиме сети у сервиса нет адреса для другого устройства.
    case noNetworkAddress

    /// Причина отказа словами. `nil` — отказа нет.
    public var reason: LocalizedMessage? {
        switch self {
        case .ready: return nil
        case .notRunning: return .text("share.reason.not.running")
        case .noPublishedPort: return .text("share.reason.no.port")
        case .noNetworkAddress: return .text("share.reason.no.network")
        }
    }
}

/// Текст «Поделиться»: имя сервиса, ссылка и честная граница — что получивший
/// ссылку сможет подключиться, и что работает это только в своей сети.
///
/// Модель в ядре, потому что её части — правила: предупреждение о доступе есть
/// всегда, а пометка «только в вашей сети» — только когда адрес не loopback.
public struct ShareText: Equatable, Sendable {
    public let serviceName: String
    /// Адрес, по которому подключаются: `http://<ip>:<порт>`.
    public let url: String
    /// Адрес доступен другому устройству (не loopback).
    public let networkOnly: Bool

    public init(serviceName: String, url: String, networkOnly: Bool = true) {
        self.serviceName = serviceName
        self.url = url
        self.networkOnly = networkOnly
    }

    /// Строка для системного листа: имя, ссылка, границы.
    ///
    /// Порядок — от главного к оговоркам: сначала что за сервис и куда идти,
    /// потом что это работает только в своей сети, потом предупреждение о
    /// доступе. Предупреждение не выключается: ссылка открывает сервис тому,
    /// у кого она есть.
    public func text(using catalog: StringsCatalog, language: String) -> String {
        var lines = [
            LocalizedMessage("share.text.line", .text(serviceName), .text(url))
                .text(using: catalog, language: language),
        ]
        if networkOnly {
            lines.append(LocalizedMessage.text("share.text.network")
                .text(using: catalog, language: language))
        }
        lines.append(LocalizedMessage.text("share.text.warning")
            .text(using: catalog, language: language))
        return lines.joined(separator: "\n")
    }
}

public extension ShareAvailability {
    /// Состояние «Поделиться» для карточки.
    ///
    /// - Parameters:
    ///   - serviceName: имя на экране.
    ///   - url: адрес, который открыл бы Safari (`nil` — адреса нет).
    ///   - state: состояние контейнера (`nil` — контейнера ещё нет).
    ///   - publishesPorts: публикует ли режим сети порты на телефоне.
    ///   - reachable: порт уже отвечает.
    static func make(
        serviceName: String,
        url: URL?,
        isRunning: Bool,
        publishesPorts: Bool,
        hasPort: Bool
    ) -> ShareAvailability {
        // Порт не публикуется режимом сети (сеть среды, `host`) — адреса для
        // другого устройства нет вовсе.
        guard publishesPorts else { return .noNetworkAddress }
        // Порт есть, но контейнер стоит: ссылка ничего не откроет.
        guard isRunning else { return .notRunning }
        guard hasPort else { return .noPublishedPort }
        guard let url else { return .noNetworkAddress }
        let absolute = url.absoluteString
        let networkOnly = !ServiceAddress.isLoopback(url.host)
        return .ready(
            text: ShareText(serviceName: serviceName, url: absolute, networkOnly: networkOnly),
            qrCode: absolute
        )
    }
}
