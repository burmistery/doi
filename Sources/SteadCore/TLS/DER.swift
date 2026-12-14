// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// DER-кодирование — ровно те типы, которые нужны сертификату X.509.
///
/// Своя реализация, а не зависимость: сертификат собирается из ASN.1
/// примитивов, и 60 строк здесь честнее, чем библиотека на мегабайт. Правила
/// короткие: тег, длина (короткая или длинная), содержимое.
public enum DER {
    /// Значение с тегом: `tag` + длина + содержимое.
    public static func value(tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        out.append(length(content.count))
        out.append(content)
        return out
    }

    /// Длина в DER: до 127 — одним байтом, дальше — `0x80|N` и N байт.
    public static func length(_ count: Int) -> Data {
        if count < 0x80 { return Data([UInt8(count)]) }
        var bytes: [UInt8] = []
        var value = count
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    public static func sequence(_ items: [Data]) -> Data {
        value(tag: 0x30, items.reduce(Data(), +))
    }

    public static func set(_ items: [Data]) -> Data {
        value(tag: 0x31, items.reduce(Data(), +))
    }

    /// Положительное целое: ведущие нули сняты, знаковый бит — нулём вперёд.
    public static func integer(_ bytes: Data) -> Data {
        var body = bytes.drop(while: { $0 == 0 })
        if body.isEmpty { body = Data([0]) }
        if let first = body.first, first & 0x80 != 0 {
            body = Data([0]) + body
        }
        return value(tag: 0x02, Data(body))
    }

    public static func integer(_ number: Int) -> Data {
        integer(Data(bigEndianBytes(number)))
    }

    private static func bigEndianBytes(_ number: Int) -> [UInt8] {
        var value = number
        var bytes: [UInt8] = []
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return bytes.isEmpty ? [0] : bytes
    }

    /// OID из точечной записи: первый байт — 40·a + b, дальше по основанию 128.
    public static func oid(_ dotted: String) throws -> Data {
        let parts = dotted.split(separator: ".").compactMap { Int($0) }
        guard parts.count >= 2, parts[0] >= 0, parts[0] <= 2, parts[1] >= 0, parts[1] < 40 else {
            throw EncodingError.badOID(dotted)
        }
        var body = Data([UInt8(parts[0] * 40 + parts[1])])
        for part in parts.dropFirst(2) {
            guard part >= 0 else { throw EncodingError.badOID(dotted) }
            var value = part
            var chunk: [UInt8] = [UInt8(value & 0x7F)]
            value >>= 7
            while value > 0 {
                chunk.insert(UInt8(value & 0x7F) | 0x80, at: 0)
                value >>= 7
            }
            body.append(contentsOf: chunk)
        }
        return value(tag: 0x06, body)
    }

    public static func octetString(_ bytes: Data) -> Data {
        value(tag: 0x04, bytes)
    }

    public static func bitString(_ bytes: Data, unused: UInt8 = 0) -> Data {
        value(tag: 0x03, Data([unused]) + bytes)
    }

    public static func boolean(_ flag: Bool) -> Data {
        value(tag: 0x01, Data([flag ? 0xFF : 0x00]))
    }

    public static func utf8String(_ string: String) -> Data {
        value(tag: 0x0C, Data(string.utf8))
    }

    public static func null() -> Data {
        value(tag: 0x05, Data())
    }

    /// `UTCTime` (YYMMDDHHMMSSZ) — сертификаты до 2050 года кодируются так.
    public static func utcTime(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        return value(tag: 0x17, Data(formatter.string(from: date).utf8))
    }

    /// Контекстный тег `[number]` в составной форме (версия, расширения).
    public static func explicit(_ number: UInt8, _ content: Data) -> Data {
        value(tag: 0xA0 | number, content)
    }

    public enum EncodingError: Error, Equatable {
        case badOID(String)
    }
}
