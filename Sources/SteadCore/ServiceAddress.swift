// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Адреса, по которым открывается запущенный сервис.
///
/// Внутри приложения нужен loopback: он не зависит от Wi-Fi, не требует
/// разрешения на локальную сеть и работает, когда телефон в мобильной сети.
/// Для «Поделиться» и системного браузера нужен адрес, доступный другому
/// устройству, — IP телефона; если сети нет, честно откатываемся на loopback.
public enum ServiceAddress {
    public static let loopbackHost = "127.0.0.1"

    /// Адрес для окна просмотра внутри приложения.
    public static func loopback(port: Int) -> String {
        "http://\(loopbackHost):\(port)"
    }

    /// Адрес для другого устройства: `host` — IP телефона или nil, если сети нет.
    public static func external(port: Int, host: String?) -> String {
        guard let host, !host.isEmpty else { return loopback(port: port) }
        return "http://\(host):\(port)"
    }

    /// Есть ли адрес, пригодный для другого устройства.
    public static func hasExternalHost(_ host: String?) -> Bool {
        guard let host else { return false }
        return !host.isEmpty
    }

    /// Может ли системный браузер внутри приложения открыть этот адрес.
    ///
    /// `SFSafariViewController` принимает только `http` и `https` — на другой
    /// схеме он падает в рантайме, а не показывает ошибку. Поэтому адрес
    /// проверяется до показа контроллера.
    public static func canOpenInSystemBrowser(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        return !(url.host ?? "").isEmpty
    }

    /// Считать ли host «своим», то есть тем, чью страницу показываем внутри
    /// окна просмотра. Остальные адреса уходят в системный браузер.
    public static func isLoopback(_ host: String?) -> Bool {
        guard var host = host?.trimmingCharacters(in: .whitespaces).lowercased(),
              !host.isEmpty else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        return host == loopbackHost || host == "localhost" || host == "::1"
    }
}
