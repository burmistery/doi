// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// «Открыть на другом устройстве»: адрес сервиса, QR-код и честное слово о
/// том, доступен ли телефон с ноутбука.
///
/// Модель живёт в ядре, потому что все её решения — правила: какой адрес
/// показать, что делать без сети и какое предупреждение написать. Само правило
/// адресов одно на всё приложение — ``ServiceEndpoints``.
public struct OpenElsewhere: Equatable, Sendable {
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
    /// Адреса сервиса: локальный и сетевой (или последний известный).
    public let endpoints: ServiceEndpoints
    /// Имя сервиса в сети: «Stead — iPhone vburmistrov».
    public let bonjourName: String
    /// `http://<имя>.local:<порт>`, если имя действительно резолвится.
    public let localHostURL: String?

    public init(
        port: Int,
        presence: DevicePresence,
        deviceName: String,
        localHost: String? = nil,
        lastKnown: [NetworkRoute] = []
    ) {
        self.port = port
        self.bonjourName = BonjourRecord.instanceName(deviceName: deviceName)
        self.endpoints = ServiceEndpoints.make(
            port: port,
            routes: presence.routes,
            lastKnown: lastKnown
        )
        self.localHostURL = localHost.map { "http://\($0):\(port)" }
    }

    /// Адрес для другого устройства; nil — делиться нечем.
    public var qrCode: String? { endpoints.shareURL }

    /// Строка для QR: сетевой адрес, а если сети нет — последний известный.
    /// Loopback здесь не появляется никогда: он есть только у ``localURL``.
    public var address: String { endpoints.shareURL ?? endpoints.localURL }

    /// Адрес телефона **без порта** — то, что показывается в общей инструкции
    /// «как открыть с другого устройства». Порт у каждого контейнера свой, и в
    /// общем тексте он был бы ложью: владелец (14.12): «указан адрес уже с
    /// портом, хотя порт может быть любой».
    public var hostAddress: String? { endpoints.shareHostURL }

    /// `127.0.0.1:8080` — подпись адреса этого iPhone.
    public var localURL: String { endpoints.localURL }

    /// Что сказать рядом с QR: показывать код можно всегда, сработает он
    /// только в общей сети.
    public var warning: LocalizedMessage { endpoints.guidance }

    /// Адрес для другого устройства известен прямо сейчас, а не из памяти.
    public var isLive: Bool { endpoints.isLive }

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

    /// «Как открыть с другого устройства»: три шага, без настроек сервера.
    ///
    /// - Parameter address: адрес телефона **без порта** (`http://<ip>`): порт у
    ///   каждого контейнера свой, и в шагах он не называется.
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
