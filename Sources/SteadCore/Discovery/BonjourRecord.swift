// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Запись Bonjour-сервиса `_stead._tcp`: что приложение говорит о себе сети.
///
/// Публикует её приложение (`NetService`), а собирается запись здесь, чтобы имя
/// экземпляра, TXT-записи и порты проверялись тестами без телефона.
public struct BonjourRecord: Equatable, Sendable, Hashable {
    /// Тип сервиса, который ищут в сети: `avahi-browse -rt _stead._tcp`.
    public static let serviceType = "_stead._tcp"
    /// Домен mDNS: без настройки сервера.
    public static let domain = "local."
    /// Имя экземпляра в DNS-SD не длиннее 63 байт UTF-8.
    public static let maxInstanceBytes = 63

    /// Один опубликованный порт сервиса: имя и номер на телефоне.
    public struct PublishedPort: Equatable, Sendable, Hashable {
        public let name: String
        public let port: Int

        public init(name: String, port: Int) {
            self.name = name
            self.port = port
        }
    }

    /// Имя экземпляра: «Stead — iPhone vburmistrov».
    public let instanceName: String
    /// Порт для SRV-записи. Berётся первый опубликованный; 9 (discard) —
    /// честная заглушка, когда портов нет: SRV с нулём недопустим.
    public let port: Int
    public let version: String
    public let ports: [PublishedPort]

    public init(deviceName: String, version: String, ports: [PublishedPort]) {
        self.instanceName = Self.instanceName(deviceName: deviceName)
        self.ports = ports.sorted { $0.name < $1.name }
        self.version = version
        self.port = self.ports.first?.port ?? 9
    }

    /// TXT-записи сервиса. `version` — версия приложения, `ports` — список
    /// «имя:порт» через запятую, как его читает человек в `avahi-browse`.
    public var txt: [String: String] {
        var txt: [String: String] = [:]
        if !version.isEmpty { txt["version"] = version }
        if !ports.isEmpty {
            txt["ports"] = ports
                .map { "\(Self.portName($0.name)):\($0.port)" }
                .joined(separator: ",")
        }
        return txt
    }

    /// TXT в том виде, в каком его ждёт DNS-SD: длина, затем `ключ=значение`.
    public var txtData: Data {
        var data = Data()
        for key in txt.keys.sorted() {
            guard let entry = "\(key)=\(txt[key] ?? "")".data(using: .utf8),
                  entry.count <= 255 else { continue }
            data.append(UInt8(entry.count))
            data.append(entry)
        }
        return data
    }

    /// Имя экземпляра из имени устройства. Пустое имя — просто «Stead»,
    /// длинное обрезается по границе символа.
    public static func instanceName(deviceName: String) -> String {
        let name = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "Stead" }
        return truncate("Stead — \(name)", toBytes: maxInstanceBytes)
    }

    /// Имя порта для TXT: латиница в нижнем регистре, цифры, `-`, `_`, `.`.
    /// Остальное заменяется дефисом — запятая и двоеточие разделяют записи.
    public static func portName(_ raw: String) -> String {
        var result = ""
        var lastWasDash = false
        for scalar in raw.lowercased().unicodeScalars {
            let isAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789._-")
                .contains(scalar)
            if isAllowed {
                result.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash, !result.isEmpty {
                result.append("-")
                lastWasDash = true
            }
        }
        while result.hasSuffix("-") { result.removeLast() }
        return result.isEmpty ? "service" : result
    }

    /// Обрезает строку до лимита в байтах UTF-8, не разрывая символ.
    static func truncate(_ text: String, toBytes limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var result = ""
        var used = 0
        for character in text {
            let size = String(character).utf8.count
            if used + size > limit { break }
            result.append(character)
            used += size
        }
        return result
    }
}
