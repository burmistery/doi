// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что показать в «Открыть на другом устройстве»: адрес, QR-код и честное
/// слово о том, доступен ли телефон с ноутбука.
///
/// Модель живёт в ядре, потому что все её решения — правила: брать только Wi-Fi,
/// не обещать доступ из мобильной сети, собирать имя Bonjour и подсказки.
public struct OpenElsewhere: Equatable, Sendable {
    public enum Access: Equatable, Sendable {
        /// Wi-Fi есть: адрес открывается с ноутбука, `qrCode` — то же, что в QR.
        case network(url: String, qrCode: String, localHostURL: String?)
        /// Wi-Fi нет: открыть можно только на самом телефоне.
        case noWifi
    }

    /// Шаг инструкции «Как открыть с ноутбука».
    public struct Step: Equatable, Sendable {
        public let title: LocalizedMessage
        public let detail: LocalizedMessage

        public init(title: LocalizedMessage, detail: LocalizedMessage) {
            self.title = title
            self.detail = detail
        }
    }

    public let port: Int
    /// Адрес сервиса всегда: по нему открываем и на самом телефоне.
    public let address: String
    public let access: Access
    /// Имя сервиса в сети: «Stead — iPhone vburmistrov».
    public let bonjourName: String

    public init(
        port: Int,
        presence: DevicePresence,
        deviceName: String,
        localHost: String? = nil
    ) {
        self.port = port
        self.bonjourName = BonjourRecord.instanceName(deviceName: deviceName)

        guard let host = presence.shareableAddress else {
            self.address = ServiceAddress.loopback(port: port)
            self.access = .noWifi
            return
        }

        let url = ServiceAddress.external(port: port, host: host)
        self.address = url
        let name = localHost.map { "http://\($0):\(port)" }
        self.access = .network(url: url, qrCode: url, localHostURL: name)
    }

    /// Честный текст для мобильной сети: обещать доступ с ноутбука нельзя.
    public static let noWifiMessage = LocalizedMessage.text("open.elsewhere.no.wifi")

    /// Подсказка про Bonjour: имя, по которому сервис виден в сети.
    public static func hint(deviceName: String) -> LocalizedMessage {
        LocalizedMessage(
            "open.elsewhere.hint",
            .text(BonjourRecord.instanceName(deviceName: deviceName))
        )
    }

    /// Имя, под которым iPhone обычно публикует себя в mDNS:
    /// `iPhone-vburmistrov.local`. Это кандидат — показываем его только когда
    /// имя действительно резолвится.
    public static func localHostName(deviceName: String) -> String? {
        var host = ""
        for scalar in deviceName.unicodeScalars {
            if CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
                .contains(scalar) {
                host.unicodeScalars.append(scalar)
            } else if scalar == " " || scalar == "-" || scalar == "_" {
                if !host.isEmpty, !host.hasSuffix("-") { host.append("-") }
            }
        }
        while host.hasSuffix("-") { host.removeLast() }
        guard !host.isEmpty else { return nil }
        return "\(host).local"
    }

    /// «Как открыть с ноутбука»: три шага, без настроек сервера.
    public static func steps(address: String, deviceName: String) -> [Step] {
        [
            Step(
                title: .text("open.elsewhere.step.network.title"),
                detail: .text("open.elsewhere.step.network.detail")
            ),
            Step(
                title: .text("open.elsewhere.step.address.title"),
                detail: LocalizedMessage("open.elsewhere.step.address.detail", .text(address))
            ),
            Step(
                title: .text("open.elsewhere.step.open.title"),
                detail: LocalizedMessage(
                    "open.elsewhere.step.open.detail",
                    .text(BonjourRecord.instanceName(deviceName: deviceName))
                )
            ),
        ]
    }
}
