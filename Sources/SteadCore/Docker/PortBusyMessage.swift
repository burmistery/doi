// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Понятный текст для отказа «порт уже занят».
///
/// Docker отвечает на запуск контейнера сырым текстом демона:
/// `Bind for 0.0.0.0:8080 failed: port is already allocated` или
/// `listen tcp 0.0.0.0:8080: bind: address already in use`. Человеку это не
/// говорит ни что случилось, ни что делать, поэтому наружу уходит фраза с
/// причиной и действием, а исходный текст остаётся в «Подробностях».
public enum PortBusyMessage {
    private static let markers = [
        "port is already allocated",
        "address already in use"
    ]

    /// Номер занятого порта из текста отказа, если отказ именно о занятом порте.
    public static func port(in message: String) -> Int? {
        let lower = message.lowercased()
        guard markers.contains(where: { lower.contains($0) }) else { return nil }
        return firstPort(in: message)
    }

    /// Готовая фраза «что случилось + что делать» или `nil`, если отказ не о порте.
    public static func message(for error: Error) -> String? {
        guard let port = port(in: "\(error)") else { return nil }
        return "порт \(port) уже занят — на телефоне его держит другое приложение или контейнер. "
            + "Измените порт в настройках контейнера"
    }

    /// Первое `:число` в строке: в обоих вариантах текста демона порт стоит
    /// после двоеточия (`0.0.0.0:8080`, `[::]:8080`, `0.0.0.0:8080: bind`).
    private static func firstPort(in message: String) -> Int? {
        let chars = Array(message)
        var index = 0
        while index < chars.count {
            guard chars[index] == ":" else {
                index += 1
                continue
            }
            var cursor = index + 1
            var digits = ""
            while cursor < chars.count, chars[cursor].isASCII, chars[cursor].isNumber, digits.count < 5 {
                digits.append(chars[cursor])
                cursor += 1
            }
            let terminated = cursor >= chars.count || !chars[cursor].isASCII || !chars[cursor].isLetter
            if digits.count >= 2, terminated, let port = Int(digits), (1...65535).contains(port) {
                return port
            }
            index = cursor
        }
        return nil
    }
}
