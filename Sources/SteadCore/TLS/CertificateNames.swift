// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Какие имена попадают в сертификат контейнера и когда его перевыпускать.
///
/// Мобильное имя (`<имя>.local`) нестабильно: телефон в новой сети может
/// получить другой IP, а имя пользователь может поменять. Сертификат с чужим
/// SAN браузер отвергнет, поэтому решение «пора перевыпустить» должно быть
/// видно в тестах, а не выясняться на устройстве.
public enum CertificateNames {
    /// Домен локальных имён Bonjour.
    public static let localDomain = "local"

    /// Хост, который работает всегда и без сети.
    public static let loopbackAddress = "127.0.0.1"

    /// Приводит человеческое имя к пригодному для DNS: строчные латинские
    /// буквы, цифры и дефис; пробелы и подчёркивания — дефис.
    public static func sanitize(_ label: String) -> String? {
        var result = ""
        for character in label.lowercased() {
            if character.isASCII, character.isLetter || character.isNumber {
                result.append(character)
            } else if character == "-" || character == "_" || character == " " || character == "." {
                if result.last != "-" { result.append("-") }
            }
        }
        while result.hasPrefix("-") { result.removeFirst() }
        while result.hasSuffix("-") { result.removeLast() }
        guard !result.isEmpty else { return nil }
        return String(result.prefix(40))
    }

    /// Полное локальное имя: `<имя>.local` или nil, если имя не приводится.
    public static func localName(deviceName: String?) -> String? {
        guard let deviceName, let label = sanitize(deviceName) else { return nil }
        return "\(label).\(localDomain)"
    }

    /// SAN для контейнера: loopback есть всегда, IP и `<имя>.local` — когда есть.
    public static func names(deviceName: String?, address: String?) -> LocalCertificate.Names {
        var dns = ["localhost"]
        var addresses = [loopbackAddress]
        if let name = localName(deviceName: deviceName) { dns.append(name) }
        if let address, isIPv4(address) { addresses.append(address) }
        return LocalCertificate.Names(dns: dns, addresses: addresses)
    }

    /// Строгий IPv4: четыре числа 0…255 без ведущих нулей.
    public static func isIPv4(_ address: String) -> Bool {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isNumber),
                  part.count == 1 || part.first != "0",
                  let value = Int(part), value >= 0, value <= 255 else { return false }
        }
        return true
    }

    /// Нужно ли перевыпускать: сохранённые имена должны покрывать нужные.
    ///
    /// Достаточно покрытия, а не равенства: когда телефон выходит из сети,
    /// IP из SAN пропадает, но старый сертификат с ним продолжает работать —
    /// перевыпускать ради этого незачем.
    public static func needsReissue(stored: LocalCertificate.Names?, required: LocalCertificate.Names) -> Bool {
        guard let stored else { return true }
        let storedAll = Set(stored.all)
        return !required.all.allSatisfy { storedAll.contains($0) }
    }
}
