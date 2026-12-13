// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Сборка сертификатов X.509 для локального CA и контейнеров.
///
/// Ключи здесь не рождаются: закрытый ключ создаёт приложение в Keychain, а
/// сюда приходит только открытый ключ (X9.63, 65 байт для P-256) и функция
/// подписи. Поэтому ядро остаётся на Foundation и проверяется на Linux, а
/// криптография остаётся там, где ей место, — в Security.framework.
///
/// Алгоритм один — ECDSA P-256 с SHA-256: короче RSA, поддерживается iOS и не
/// требует своих реализаций хеша и больших чисел.
public enum LocalCertificate {
    /// Имена, которые попадут в SAN: DNS-имена и IP-адреса.
    public struct Names: Equatable, Codable, Sendable {
        public let dns: [String]
        public let addresses: [String]

        public init(dns: [String], addresses: [String]) {
            self.dns = Names.normalized(dns, lowercased: true)
            self.addresses = Names.normalized(addresses, lowercased: false)
        }

        /// Все имена одним списком — для показа пользователю.
        public var all: [String] { dns + addresses }

        public var isEmpty: Bool { dns.isEmpty && addresses.isEmpty }

        private static func normalized(_ items: [String], lowercased: Bool) -> [String] {
            var seen = Set<String>()
            var result: [String] = []
            for item in items {
                let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let key = lowercased ? trimmed.lowercased() : trimmed
                guard seen.insert(key).inserted else { continue }
                result.append(key)
            }
            return result.sorted()
        }
    }

    /// Сколько живёт сертификат: год. Меньше — придётся перевыпускать вручную,
    /// больше — незачем: это локальный CA, а не публичный.
    public static let validity: TimeInterval = 365 * 24 * 60 * 60

    /// Сертификат CA: самоподписанный, с `CA:TRUE` и правом подписи.
    ///
    /// - Parameters:
    ///   - publicKey: открытый ключ в X9.63 (первый байт `0x04`).
    ///   - commonName: имя CA, его увидит пользователь в «Профилях».
    ///   - serial: серийный номер (не нулевой).
    ///   - sign: подпись TBS закрытым ключом CA (ECDSA-SHA256).
    public static func authority(
        publicKey: Data,
        commonName: String,
        serial: Data,
        notBefore: Date = Date(),
        notAfter: Date? = nil,
        sign: (Data) throws -> Data
    ) throws -> Data {
        let extensions = [
            extensionDER(oid: "2.5.29.19", critical: true,
                         value: DER.sequence([DER.boolean(true)])),
            extensionDER(oid: "2.5.29.15", critical: true,
                         value: DER.bitString(Data([0x06]), unused: 1)),
        ]
        return try certificate(
            publicKey: publicKey,
            subject: commonName,
            issuer: commonName,
            names: nil,
            extensions: extensions,
            serial: serial,
            notBefore: notBefore,
            notAfter: notAfter ?? notBefore.addingTimeInterval(validity),
            sign: sign
        )
    }

    /// Сертификат контейнера: подписан CA, с SAN и правом TLS-сервера.
    public static func leaf(
        publicKey: Data,
        commonName: String,
        names: Names,
        issuer: String,
        serial: Data,
        notBefore: Date = Date(),
        notAfter: Date? = nil,
        sign: (Data) throws -> Data
    ) throws -> Data {
        var extensions: [Data] = []
        if !names.isEmpty {
            extensions.append(extensionDER(oid: "2.5.29.17", critical: false,
                                           value: generalNames(names)))
        }
        extensions.append(extensionDER(oid: "2.5.29.15", critical: true,
                                       value: DER.bitString(Data([0xA0]), unused: 5)))
        extensions.append(extensionDER(oid: "2.5.29.37", critical: false,
                                       value: DER.sequence([
                                           try DER.oid("1.3.6.1.5.5.7.3.1"),
                                       ])))
        return try certificate(
            publicKey: publicKey,
            subject: commonName,
            issuer: issuer,
            names: names,
            extensions: extensions,
            serial: serial,
            notBefore: notBefore,
            notAfter: notAfter ?? notBefore.addingTimeInterval(validity),
            sign: sign
        )
    }

    /// Подпись ECDSA в DER. `Security` на части систем отдаёт готовую
    /// `ECDSA-Sig-Value`, а на части — сырые `r||s`; приводим к DER сами, чтобы
    /// сертификат был верным независимо от поведения платформы.
    public static func ecdsaSignature(_ raw: Data) -> Data {
        if raw.first == 0x30 { return raw }
        guard raw.count >= 2, raw.count % 2 == 0 else { return raw }
        let half = raw.count / 2
        return DER.sequence([
            DER.integer(raw.prefix(half)),
            DER.integer(raw.suffix(half)),
        ])
    }

    // MARK: - Внутреннее

    /// Общий каркас `Certificate`: TBS, алгоритм подписи, значение подписи.
    private static func certificate(
        publicKey: Data,
        subject: String,
        issuer: String,
        names: Names?,
        extensions: [Data],
        serial: Data,
        notBefore: Date,
        notAfter: Date,
        sign: (Data) throws -> Data
    ) throws -> Data {
        let algorithm = DER.sequence([try DER.oid("1.2.840.10045.4.3.2")])
        let tbs = DER.sequence([
            DER.explicit(0, DER.integer(2)),
            DER.integer(serial),
            algorithm,
            name(issuer),
            DER.sequence([DER.utcTime(notBefore), DER.utcTime(notAfter)]),
            name(subject),
            subjectPublicKeyInfo(publicKey),
            DER.explicit(3, DER.sequence(extensions)),
        ])
        let signature = ecdsaSignature(try sign(tbs))
        return DER.sequence([tbs, algorithm, DER.bitString(signature)])
    }

    /// `Name` из одного атрибута CN — больше в локальном сертификате не нужно.
    private static func name(_ commonName: String) -> Data {
        DER.sequence([
            DER.set([
                DER.sequence([try! DER.oid("2.5.4.3"), DER.utf8String(commonName)]),
            ]),
        ])
    }

    /// `SubjectPublicKeyInfo` для P-256: алгоритм `id-ecPublicKey` + кривая.
    private static func subjectPublicKeyInfo(_ publicKey: Data) -> Data {
        DER.sequence([
            DER.sequence([try! DER.oid("1.2.840.10045.2.1"),
                          try! DER.oid("1.2.840.10045.3.1.7")]),
            DER.bitString(publicKey),
        ])
    }

    private static func extensionDER(oid: String, critical: Bool, value: Data) -> Data {
        var items = [try! DER.oid(oid)]
        if critical { items.append(DER.boolean(true)) }
        items.append(DER.octetString(value))
        return DER.sequence(items)
    }

    /// `GeneralNames`: DNS — `[2] IA5String`, IPv4 — `[7]` четырьмя байтами.
    private static func generalNames(_ names: Names) -> Data {
        var items: [Data] = []
        for host in names.dns {
            items.append(DER.value(tag: 0x82, Data(host.utf8)))
        }
        for address in names.addresses {
            if let bytes = ipv4Bytes(address) {
                items.append(DER.value(tag: 0x87, bytes))
            }
        }
        return DER.sequence(items)
    }

    private static func ipv4Bytes(_ address: String) -> Data? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes = Data()
        for part in parts {
            guard let value = UInt8(part) else { return nil }
            bytes.append(value)
        }
        return bytes
    }
}
