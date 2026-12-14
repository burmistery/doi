// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Раздача профиля `.mobileconfig` по http на loopback.
///
/// Почему http, а не файл: iOS устанавливает профиль только из Safari, а
/// локальный файл из песочницы приложения в Safari не открыть — Safari видит
/// только адреса. Значит приложение поднимает слушатель на `127.0.0.1` и
/// отдаёт этот адрес кнопке «Установить профиль». Ответ собирается здесь (а
/// не в сетевом коде), чтобы его формат проверялся тестами без устройства.
public enum ProfileServing {
    /// Путь, по которому лежит профиль.
    public static let path = "/ca.mobileconfig"

    /// Тип содержимого, по которому iOS понимает «это профиль».
    public static let contentType = "application/x-apple-aspen-config"

    /// Адрес профиля на телефоне для поднятого слушателя.
    public static func url(port: Int) -> URL? {
        URL(string: "http://127.0.0.1:\(port)\(path)")
    }

    /// Первая строка запроса (`GET /ca.mobileconfig HTTP/1.1`) или nil.
    ///
    /// Нужна только эта строка: метод и путь. Заголовки Safari не меняют
    /// ответ — профиль один и тот же.
    public static func requestLine(_ request: Data) -> String? {
        let text = String(decoding: request, as: UTF8.self)
        guard let end = text.range(of: "\r\n") else {
            return text.isEmpty ? nil : text
        }
        let line = String(text[..<end.lowerBound])
        return line.isEmpty ? nil : line
    }

    /// Метод и путь из первой строки запроса.
    public static func route(_ requestLine: String?) -> (method: String, path: String)? {
        guard let line = requestLine else { return nil }
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        // Путь без строки запроса: `?v=1` к профилю отношения не имеет.
        let target = String(parts[1])
        let path = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? target
        return (method, path)
    }

    /// Полный http-ответ на запрос. `profile == nil` — CA ещё не создан,
    /// честно отвечаем 404, а не пустым профилем.
    public static func response(requestLine: String?, profile: Data?) -> Data {
        guard let route = route(requestLine) else {
            return bytes(status: "400 Bad Request", headers: [
                ("Content-Type", "text/plain; charset=utf-8"),
            ], body: Data("bad request\n".utf8))
        }
        guard route.path == path else {
            return bytes(status: "404 Not Found", headers: [
                ("Content-Type", "text/plain; charset=utf-8"),
            ], body: Data("not found\n".utf8))
        }
        guard route.method == "GET" || route.method == "HEAD" else {
            return bytes(status: "405 Method Not Allowed", headers: [
                ("Allow", "GET, HEAD"),
                ("Content-Type", "text/plain; charset=utf-8"),
            ], body: Data("method not allowed\n".utf8))
        }
        guard let profile else {
            return bytes(status: "404 Not Found", headers: [
                ("Content-Type", "text/plain; charset=utf-8"),
            ], body: Data("profile is not created yet\n".utf8))
        }
        let headers = [
            ("Content-Type", contentType),
            ("Content-Disposition", "attachment; filename=\"\(MobileConfig.fileName)\""),
            // Профиль — не веб-страница: кеш Safari здесь вреден после
            // пересоздания CA.
            ("Cache-Control", "no-store"),
        ]
        return bytes(
            status: "200 OK",
            headers: headers,
            body: profile,
            contentLength: profile.count,
            includeBody: route.method == "GET"
        )
    }

    private static func bytes(
        status: String,
        headers: [(String, String)],
        body: Data,
        contentLength: Int? = nil,
        includeBody: Bool = true
    ) -> Data {
        var head = "HTTP/1.1 \(status)\r\n"
        for (name, value) in headers {
            head += "\(name): \(value)\r\n"
        }
        head += "Content-Length: \(contentLength ?? body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var response = Data(head.utf8)
        if includeBody { response.append(body) }
        return response
    }
}
