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
        public let title: String
        public let detail: String

        public init(title: String, detail: String) {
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
    public static let noWifiMessage = """
    Телефон в мобильной сети — Wi-Fi нет. С других устройств сервис не \
    открыть: подключите телефон и ноутбук к одной Wi-Fi-сети.
    """

    /// Подсказка про Bonjour: имя, по которому сервис виден в сети.
    public static func hint(deviceName: String) -> String {
        """
        В этой сети: «\(BonjourRecord.instanceName(deviceName: deviceName))» — \
        найдётся в любом Bonjour-браузере.
        """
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
                title: "Одна сеть",
                detail: "Подключите ноутбук к той же Wi-Fi-сети, что и телефон."
            ),
            Step(
                title: "Адрес",
                detail: "Отсканируйте QR-код камерой ноутбука — или введите адрес \(address) в браузере."
            ),
            Step(
                title: "Открыть",
                detail: "Сервис откроется в браузере ноутбука. В этой сети он виден как «\(BonjourRecord.instanceName(deviceName: deviceName))»."
            ),
        ]
    }
}
